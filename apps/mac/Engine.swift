import CoreGraphics
import Foundation
import ImageIO

/// A decoded protocol message. Its contents are never changed after parsing, so it may cross threads.
struct Message: @unchecked Sendable {
    let fields: [String: Any]
    subscript(_ key: String) -> Any? { fields[key] }
    func string(_ key: String) -> String? { fields[key] as? String }
    func int(_ key: String) -> Int? { (fields[key] as? NSNumber)?.intValue }
    func bool(_ key: String) -> Bool { (fields[key] as? NSNumber)?.boolValue ?? false }
    func object(_ key: String) -> Message { Message(fields: fields[key] as? [String: Any] ?? [:]) }
    func list(_ key: String) -> [Message] { (fields[key] as? [[String: Any]] ?? []).map(Message.init) }
}

struct EngineError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The bundled `blood-browser` program, controlled over a private pipe with the DevTools protocol (docs/CDP.md).
/// It opens no network port.
@MainActor
final class Engine {
    typealias Handler = @MainActor (_ method: String, _ parameters: Message, _ picture: CGImage?) -> Void

    private(set) var isRunning = false
    /// Events that belong to no page.
    var onEvent: Handler?
    var onExit: (@MainActor () -> Void)?

    private var process: pid_t = 0
    private var input: Int32 = -1
    private let writer = DispatchQueue(label: "engine.write")
    private var lastID = 0
    private var waiting: [Int: CheckedContinuation<Message, any Error>] = [:]
    private var sessions: [String: Handler] = [:]

    func start(program: URL, profile: URL) throws {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        signal(SIGPIPE, SIG_IGN)
        var toEngine: [Int32] = [0, 0], fromEngine: [Int32] = [0, 0]
        guard pipe(&toEngine) == 0, pipe(&fromEngine) == 0 else { throw EngineError("Can't make a pipe.") }
        // Out of the way of 3 and 4, where the program expects its ends.
        let ends = (toEngine + fromEngine).map { end in
            defer { close(end) }
            return fcntl(end, F_DUPFD_CLOEXEC, 10)
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[0], 3)
        posix_spawn_file_actions_adddup2(&actions, ends[3], 4)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments = [program.path, "--remote-debugging-pipe", "--no-startup-window", "--user-data-dir=\(profile.path)"]
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let result = posix_spawn(&process, program.path, &actions, &attributes, &argv, environ)
        close(ends[0])
        close(ends[3])
        guard result == 0 else {
            close(ends[1])
            close(ends[2])
            throw EngineError("Can't start the browser engine: \(String(cString: strerror(result)))")
        }
        input = ends[1]
        isRunning = true
        let output = ends[2]
        Thread.detachNewThread { [weak self] in
            Self.read(output) { message, picture in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(message, picture) } }
            }
            close(output)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended() } }
        }
    }

    /// Asks the engine to save its cookies and quit, and makes it quit if it doesn't.
    func stop() async {
        guard isRunning else { return }
        fire("Browser.close")
        for _ in 0..<40 where isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if isRunning { kill(process, SIGKILL) }
    }

    func listen(_ session: String, _ handler: Handler?) { sessions[session] = handler }

    @discardableResult
    func send(_ method: String, _ parameters: [String: Any] = [:], session: String? = nil) async throws -> Message {
        guard isRunning else { throw EngineError("The browser engine isn't running.") }
        return try await withCheckedThrowingContinuation { continuation in
            let id = write(method, parameters, session)
            waiting[id] = continuation
        }
    }

    /// Sends without waiting for the answer. Commands arrive in the order they were sent.
    func fire(_ method: String, _ parameters: [String: Any] = [:], session: String? = nil) {
        if isRunning { _ = write(method, parameters, session) }
    }

    private func write(_ method: String, _ parameters: [String: Any], _ session: String?) -> Int {
        lastID += 1
        var message: [String: Any] = ["id": lastID, "method": method, "params": parameters]
        message["sessionId"] = session
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return lastID }
        data.append(0)
        let bytes = data, file = input
        writer.async {
            bytes.withUnsafeBytes { buffer in
                var sent = 0
                while sent < buffer.count {
                    let n = Darwin.write(file, buffer.baseAddress! + sent, buffer.count - sent)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    sent += n
                }
            }
        }
        return lastID
    }

    private func receive(_ message: Message, _ picture: CGImage?) {
        if let id = message.int("id") {
            guard let continuation = waiting.removeValue(forKey: id) else { return }
            if message["error"] != nil {
                continuation.resume(throwing: EngineError(message.object("error").string("message") ?? "Unknown error"))
            } else {
                continuation.resume(returning: message.object("result"))
            }
        } else if let method = message.string("method") {
            let handler = message.string("sessionId").map { sessions[$0] } ?? onEvent
            handler?(method, message.object("params"), picture)
        }
    }

    private func ended() {
        guard isRunning else { return }
        isRunning = false
        var status: Int32 = 0
        waitpid(process, &status, 0)
        let file = input
        writer.async { close(file) }
        let unanswered = waiting.values
        waiting = [:]
        sessions = [:]
        for continuation in unanswered { continuation.resume(throwing: EngineError("The browser engine stopped.")) }
        onExit?()
    }

    /// Messages end with a zero byte. Pictures are decoded here, away from the main thread.
    private nonisolated static func read(_ file: Int32, _ deliver: (Message, CGImage?) -> Void) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 18)
        while true {
            let n = Darwin.read(file, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            pending.append(contentsOf: chunk[0..<n])
            // Only the new bytes can hold a new end.
            var searchFrom = pending.endIndex - n
            while let end = pending[searchFrom...].firstIndex(of: 0) {
                autoreleasepool {
                    let text = pending[pending.startIndex..<end]
                    if let fields = try? JSONSerialization.jsonObject(with: Data(text)) as? [String: Any] {
                        let message = Message(fields: fields)
                        let isPicture = message.string("method") == "Page.screencastFrame"
                        deliver(message, isPicture ? picture(message.object("params")) : nil)
                    }
                }
                pending = Data(pending[(end + 1)...])
                searchFrom = pending.startIndex
            }
        }
    }

    private nonisolated static func picture(_ parameters: Message) -> CGImage? {
        guard let data = parameters.string("data").flatMap({ Data(base64Encoded: $0) }),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
