import CoreGraphics
import Foundation

/// One web page: a target in the engine and what the window shows about it.
@MainActor
final class Page {
    let engine: Engine
    private(set) var target: String?
    private var session: String?

    private(set) var address = ""
    private(set) var title = ""
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var picture: CGImage?
    /// Shown in place of the page when it can't be.
    private(set) var problem: String?
    private var hasCrashed = false

    var onChange: (@MainActor () -> Void)?
    var onPicture: (@MainActor () -> Void)?
    var onDialog: (@MainActor (Message) async -> (accept: Bool, text: String?))?
    var onChooseFiles: (@MainActor (_ several: Bool) async -> [String])?
    var onClosed: (@MainActor () -> Void)?

    private var size = CGSize(width: 1000, height: 700)
    private var scale = 2.0
    private var isDark = false

    /// What went wrong lately, for a debug report. Kept in memory only.
    private(set) var log: [String] = []
    private var requests: [String: String] = [:]

    init(engine: Engine) { self.engine = engine }

    private func note(_ text: String) {
        if log.count >= 500 { log.removeFirst(100) }
        log.append("\(Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))) \(text.prefix(1500))")
    }

    /// Without the query, which can hold private things.
    private static func short(_ address: String?) -> String {
        guard let address else { return "?" }
        return address.hasPrefix("data:") ? "data:…" : String(address.prefix { $0 != "?" && $0 != "#" })
    }

    // MARK: Lifetime

    /// Opens a new target, or takes over one that a page opened.
    func open(existing: String? = nil) async throws {
        let target: String
        if let existing { target = existing } else {
            guard let made = try await engine.send("Target.createTarget", ["url": "about:blank"]).string("targetId") else {
                throw EngineError("The engine didn't open a page.")
            }
            target = made
        }
        self.target = target
        let attached = try await engine.send("Target.attachToTarget", ["targetId": target, "flatten": true])
        guard let session = attached.string("sessionId") else { throw EngineError("The engine didn't open a page.") }
        self.session = session
        engine.listen(session) { [weak self] in self?.handle($0, $1, $2) }
        fire("Page.enable")
        fire("Runtime.enable")
        fire("Log.enable")
        fire("Network.enable")
        // The engine's own default is UTC.
        fire("Emulation.setTimezoneOverride", ["timezoneId": TimeZone.current.identifier])
        fire("Page.setInterceptFileChooserDialog", ["enabled": true])
        sendSize()
        sendAppearance()
        fire("Page.startScreencast", ["format": "jpeg", "quality": 92, "maxFramesInFlight": 3])
        if existing != nil { await refresh() }
    }

    func close() {
        if let session { engine.listen(session, nil) }
        if let target { engine.fire("Target.closeTarget", ["targetId": target]) }
        session = nil
        target = nil
    }

    private func fire(_ method: String, _ parameters: [String: Any] = [:]) {
        if let session { engine.fire(method, parameters, session: session) }
    }

    // MARK: Navigation

    func go(to address: String) async {
        self.address = address
        problem = nil
        isLoading = true
        onChange?()
        do {
            if hasCrashed || session == nil {
                close()
                try await open()
                hasCrashed = false
            }
            let answer = try await engine.send("Page.navigate", ["url": address], session: session)
            if answer.bool("isDownload") {
                fail("This link is a download. Blood Browser can't download files yet.")
            } else if let error = answer.string("errorText"), !error.isEmpty, error != "net::ERR_ABORTED" {
                fail("Can't open this page.\n\(error)")
            }
        } catch { fail(error.localizedDescription) }
    }

    private func fail(_ message: String) {
        note("problem: \(message)")
        problem = message
        isLoading = false
        onChange?()
        onPicture?()
    }

    func reload() {
        if problem != nil || hasCrashed { let address = address; Task { await go(to: address) } } else { fire("Page.reload") }
    }

    func stop() {
        fire("Page.stopLoading")
        isLoading = false
        onChange?()
    }

    func move(by step: Int) async {
        guard let session, let history = try? await engine.send("Page.getNavigationHistory", session: session) else { return }
        let entries = history.list("entries"), index = (history.int("currentIndex") ?? 0) + step
        guard entries.indices.contains(index), let id = entries[index].int("id") else { return }
        problem = nil
        _ = try? await engine.send("Page.navigateToHistoryEntry", ["entryId": id], session: session)
        await refresh()
    }

    /// Address, title and history as the engine has them.
    private func refresh() async {
        guard let session, let history = try? await engine.send("Page.getNavigationHistory", session: session) else { return }
        let entries = history.list("entries"), index = history.int("currentIndex") ?? 0
        // The empty page every target starts with isn't somewhere to go back to.
        let first = entries.count > 1 && entries[0].string("url") == "about:blank" ? 1 : 0
        canGoBack = index > first
        canGoForward = index < entries.count - 1
        if problem == nil, entries.indices.contains(index) {
            let url = entries[index].string("url") ?? ""
            address = url == "about:blank" ? "" : url
            title = entries[index].string("title") ?? ""
        }
        onChange?()
    }

    // MARK: Events

    private func handle(_ method: String, _ parameters: Message, _ picture: CGImage?) {
        switch method {
        case "Page.screencastFrame":
            fire("Page.screencastFrameAck", ["sessionId": parameters.int("sessionId") ?? 0])
            if let picture { self.picture = picture; onPicture?() }
        case "Page.frameStartedLoading" where parameters.string("frameId") == target:
            isLoading = true
            onChange?()
        case "Page.frameStoppedLoading" where parameters.string("frameId") == target:
            isLoading = false
            Task { await refresh() }
        case "Page.frameNavigated" where parameters.object("frame").string("parentId") == nil:
            note("--- \(Self.short(parameters.object("frame").string("url")))")
            requests = [:]
            Task { await refresh() }
        case "Page.navigatedWithinDocument", "Page.domContentEventFired":
            Task { await refresh() }
        case "Page.javascriptDialogOpening":
            Task {
                let answer = await onDialog?(parameters) ?? (accept: false, text: nil)
                var reply: [String: Any] = ["accept": answer.accept]
                reply["promptText"] = answer.text
                fire("Page.handleJavaScriptDialog", reply)
            }
        case "Page.fileChooserOpened":
            guard let node = parameters.int("backendNodeId") else { return }
            Task {
                let files = await onChooseFiles?(parameters.string("mode") == "selectMultiple") ?? []
                if !files.isEmpty { fire("DOM.setFileInputFiles", ["files": files, "backendNodeId": node]) }
            }
        case "Runtime.exceptionThrown":
            let details = parameters.object("exceptionDetails")
            note("exception: \(details.object("exception").string("description") ?? details.string("text") ?? "?") at \(Self.short(details.string("url"))):\(details.int("lineNumber") ?? 0)")
        case "Runtime.consoleAPICalled":
            guard let type = parameters.string("type"), ["error", "warning", "assert"].contains(type) else { return }
            note("console \(type): " + parameters.list("args").map { $0["value"].map { "\($0)" } ?? $0.string("description") ?? "?" }.joined(separator: " "))
        case "Log.entryAdded":
            let entry = parameters.object("entry")
            note("log \(entry.string("level") ?? ""): \(entry.string("text") ?? "") \(Self.short(entry.string("url")))")
        case "Network.requestWillBeSent":
            if requests.count > 2000 { requests = [:] }
            requests[parameters.string("requestId") ?? ""] = "\(parameters.string("type") ?? "") \(Self.short(parameters.object("request").string("url")))"
        case "Network.loadingFinished":
            requests[parameters.string("requestId") ?? ""] = nil
        case "Network.loadingFailed":
            let request = requests.removeValue(forKey: parameters.string("requestId") ?? "") ?? "?"
            note("request failed: \(parameters.string("errorText") ?? "?") \(parameters.string("blockedReason") ?? "") \(request)")
        case "Inspector.targetCrashed":
            hasCrashed = true
            fail("This page stopped working. Reload to try again.")
        case "Inspector.detached":
            if !hasCrashed { onClosed?() }
        default: break
        }
    }

    /// The engine says the title apart from the page's own events.
    func targetChanged(_ info: Message) {
        guard let title = info.string("title"), !title.isEmpty, problem == nil else { return }
        self.title = title
        onChange?()
    }

    func report() async -> String {
        let facts = await ask("""
            () => JSON.stringify({ size: [innerWidth, innerHeight], scale: devicePixelRatio, height: document.documentElement.scrollHeight, scroll: scrollY,
                state: document.readyState, zone: Intl.DateTimeFormat().resolvedOptions().timeZone, dark: matchMedia('(prefers-color-scheme: dark)').matches,
                canvases: document.querySelectorAll('canvas').length, media: document.querySelectorAll('video,audio').length,
                frames: document.querySelectorAll('iframe').length, agent: navigator.userAgent })
            """) as? String ?? "The page didn't answer."
        return """
            Page: \(Self.short(address))
            Title: \(title)
            Loading: \(isLoading)  Problem: \(problem ?? "none")
            Facts: \(facts)
            Requests not finished: \(requests.isEmpty ? "none" : "\n  " + requests.values.sorted().joined(separator: "\n  "))

            Errors and warnings, oldest first:
            \(log.isEmpty ? "none" : log.joined(separator: "\n"))

            """
    }

    // MARK: Appearance

    /// `size` is in the page's own pixels, `scale` is how many of the screen's go into each.
    func resize(_ size: CGSize, scale: Double) {
        guard size.width >= 1, size.height >= 1, size != self.size || scale != self.scale else { return }
        self.size = size
        self.scale = scale
        sendSize()
    }

    func setDark(_ dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
        sendAppearance()
    }

    private func sendSize() {
        fire("Emulation.setDeviceMetricsOverride",
             ["width": Int(size.width), "height": Int(size.height), "deviceScaleFactor": scale, "mobile": false])
    }

    private func sendAppearance() {
        fire("Emulation.setEmulatedMedia",
             ["features": [["name": "prefers-color-scheme", "value": isDark ? "dark" : "light"]]])
    }

    // MARK: Input

    private var wheel = CGSize.zero
    private var isWheeling = false
    private var nextMove: [String: Any]?
    private var isMoving = false

    func mouse(_ type: String, at point: CGPoint, button: String = "none", buttons: Int = 0, clicks: Int = 0, modifiers: Int = 0) {
        let event: [String: Any] = ["type": type, "x": point.x, "y": point.y, "button": button, "buttons": buttons,
                                    "clickCount": clicks, "modifiers": modifiers]
        guard type == "mouseMoved" else {
            // A move still waiting must not arrive after the click it led to.
            if let move = nextMove { nextMove = nil; fire("Input.dispatchMouseEvent", move) }
            fire("Input.dispatchMouseEvent", event)
            return
        }
        // One at a time, always the newest: a slow page must not fall behind the pointer.
        nextMove = event
        guard !isMoving, let session else { return }
        isMoving = true
        Task {
            while let move = nextMove {
                nextMove = nil
                _ = try? await engine.send("Input.dispatchMouseEvent", move, session: session)
            }
            isMoving = false
        }
    }

    func scroll(by delta: CGSize, at point: CGPoint, modifiers: Int = 0) {
        wheel.width += delta.width
        wheel.height += delta.height
        guard !isWheeling, let session else { return }
        isWheeling = true
        Task {
            while wheel != .zero {
                let sum = wheel
                wheel = .zero
                _ = try? await engine.send("Input.dispatchMouseEvent", [
                    "type": "mouseWheel", "x": point.x, "y": point.y, "deltaX": sum.width, "deltaY": sum.height,
                    "modifiers": modifiers,
                ], session: session)
            }
            isWheeling = false
        }
    }

    func key(_ type: String, key: String, code: String, number: Int, text: String = "", modifiers: Int = 0, repeats: Bool = false) {
        fire("Input.dispatchKeyEvent", ["type": type, "key": key, "code": code, "windowsVirtualKeyCode": number, "text": text,
                                        "modifiers": modifiers, "autoRepeat": repeats])
    }

    func insert(_ text: String) { fire("Input.insertText", ["text": text]) }

    // MARK: Questions about the page

    /// Runs a function in the page with JSON arguments and returns its JSON result.
    @discardableResult
    func ask(_ function: String, _ arguments: Any...) async -> Any? {
        guard let session, let data = try? JSONSerialization.data(withJSONObject: arguments) else { return nil }
        let expression = "(\(function))(...\(String(decoding: data, as: UTF8.self)))"
        let answer = try? await engine.send("Runtime.evaluate", ["expression": expression, "returnByValue": true, "userGesture": true],
                                            session: session)
        return answer?.object("result")["value"]
    }

    /// The innermost element at a point, looking into frames of the same site. For use inside `ask`.
    static let elementAt = """
        let e = document.elementFromPoint(x, y);
        while (e && e.tagName === 'IFRAME') {
            let d; try { d = e.contentDocument } catch {}
            if (!d) break;
            const r = e.getBoundingClientRect(); x -= r.left + e.clientLeft; y -= r.top + e.clientTop;
            const i = d.elementFromPoint(x, y); if (!i) break; e = i;
        }
        """

    func link(at point: CGPoint) async -> String? {
        await ask("(x, y) => { \(Self.elementAt) return e?.closest?.('a[href]')?.href || null }", point.x, point.y) as? String
    }

    func cursor(at point: CGPoint) async -> String? {
        await ask("""
            (x, y) => { \(Self.elementAt) if (!e) return 'default';
                const c = getComputedStyle(e).cursor; if (c !== 'auto') return c;
                if (e.closest('a[href]')) return 'pointer';
                if (e.matches('textarea,input:not([type=button],[type=submit],[type=reset],[type=checkbox],[type=radio],[type=file],[type=image],[type=range],[type=color])') || e.isContentEditable) return 'text';
                return [...e.childNodes].some(n => n.nodeType === 3 && n.data.trim()) && !e.closest('button,select') ? 'text' : 'default' }
            """, point.x, point.y) as? String
    }

    struct Choices { var titles: [String]; var enabled: [Bool]; var selected: Int; var origin: CGPoint }

    /// The options of a pop-up menu at a point. The engine draws the control, the window shows its menu.
    func choices(at point: CGPoint) async -> Choices? {
        guard let found = await ask("""
            (x, y) => { const x0 = x, y0 = y; \(Self.elementAt) e = e?.closest?.('select');
                if (!e || e.disabled || e.multiple || e.size > 1) return null;
                window.__bloodSelect = e; const r = e.getBoundingClientRect();
                return { titles: [...e.options].map(o => o.label), enabled: [...e.options].map(o => !o.disabled),
                         selected: e.selectedIndex, x: r.left + x0 - x, y: r.bottom + y0 - y } }
            """, point.x, point.y) as? [String: Any] else { return nil }
        let answer = Message(fields: found)
        return Choices(titles: found["titles"] as? [String] ?? [], enabled: found["enabled"] as? [Bool] ?? [],
                       selected: answer.int("selected") ?? -1,
                       origin: CGPoint(x: answer.int("x") ?? 0, y: answer.int("y") ?? 0))
    }

    func choose(_ index: Int) async {
        await ask("""
            i => { const e = window.__bloodSelect; delete window.__bloodSelect;
                if (!e || i < 0 || e.selectedIndex === i) return; e.selectedIndex = i;
                e.dispatchEvent(new Event('input', { bubbles: true })); e.dispatchEvent(new Event('change', { bubbles: true })) }
            """, index)
    }

    func selectedText() async -> String {
        await ask("""
            () => { let d = document; while (d.activeElement?.tagName === 'IFRAME') { try { if (!d.activeElement.contentDocument) break; d = d.activeElement.contentDocument } catch { break } }
                const e = d.activeElement;
                if (e && e.type !== 'password' && typeof e.selectionStart === 'number' && e.selectionEnd > e.selectionStart) return e.value.slice(e.selectionStart, e.selectionEnd);
                return e?.type === 'password' ? '' : String(d.getSelection() ?? '') }
            """) as? String ?? ""
    }

    func selectAll() async {
        await ask("() => { const e = document.activeElement; if (e && typeof e.select === 'function') e.select(); else document.getSelection().selectAllChildren(e?.isContentEditable ? e : document.body) }")
    }
}

/// What typing in the address field means.
enum Address {
    static func url(for text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if ["http://", "https://", "file://", "data:", "about:"].contains(where: lower.hasPrefix) { return text }
        let host = text.prefix { !"/?#".contains($0) }
        let name = host.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let isLocal = name == "localhost" || name.hasSuffix(".localhost")
            || (name.split(separator: ".").count == 4 && name.allSatisfy { $0.isNumber || $0 == "." })
        let port = host.dropFirst(name.count)
        let hasPort = port.isEmpty || (port.first == ":" && port.count > 1 && port.dropFirst().allSatisfy(\.isNumber))
        let looksLikeHost = hasPort && !name.hasPrefix(".") && !name.hasSuffix(".") && name.contains(".")
            && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
        if isLocal && hasPort { return "http://\(text)" }
        if looksLikeHost && !text.contains(where: \.isWhitespace) { return "https://\(text)" }
        var search = URLComponents(string: "https://html.duckduckgo.com/html/")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        // URLComponents leaves "+" alone, which a server reads as a space.
        search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return search.string
    }
}
