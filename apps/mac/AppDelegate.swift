import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine = Engine()
    private(set) var windows: [BrowserWindowController] = []
    private var isQuitting = false
    private var waitingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A held key repeats, as in other browsers' games and lists, instead of offering accents.
        UserDefaults.standard.register(defaults: ["ApplePressAndHoldEnabled": false])
        NSApp.mainMenu = Self.menu()
        let program = Bundle.main.bundleURL.appending(path: "Contents/Helpers/blood-browser")
        let profile = URL.applicationSupportDirectory.appending(path: "Blood Browser", directoryHint: .isDirectory)
        startEngine(program: program, profile: profile)
        if waitingURLs.isEmpty { newTab(nil, beside: nil) }
        for url in waitingURLs { newTab(url.absoluteString, beside: nil) }
        waitingURLs = []
    }

    func startEngine(program: URL, profile: URL) {
        engine.onEvent = { [weak self] method, parameters, _ in self?.engineSaid(method, parameters) }
        engine.onExit = { [weak self] in self?.engineStopped() }
        do {
            try engine.start(program: program, profile: profile)
            engine.fire("Target.setDiscoverTargets", ["discover": true])
            engine.fire("Browser.setDownloadBehavior", ["behavior": "deny"])
        } catch { fatal(error.localizedDescription) }
    }

    private func engineSaid(_ method: String, _ parameters: Message) {
        let info = parameters.object("targetInfo")
        switch method {
        case "Target.targetCreated":
            // A page opened a window of its own.
            guard info.string("type") == "page", let opener = info.string("openerId"), let target = info.string("targetId"),
                  !windows.contains(where: { $0.page.target == target }) else { return }
            show(existing: target, beside: windows.first { $0.page.target == opener }?.window)
        case "Target.targetInfoChanged":
            windows.first { $0.page.target == info.string("targetId") }?.page.targetChanged(info)
        case "Target.targetDestroyed":
            windows.first { $0.page.target == parameters.string("targetId") }?.close()
        default: break
        }
    }

    private func engineStopped() {
        if !isQuitting { fatal("The browser engine stopped. Open Blood Browser again.") }
    }

    private func fatal(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Blood Browser has to quit"
        alert.informativeText = message
        alert.runModal()
        isQuitting = true
        NSApp.terminate(nil)
    }

    // MARK: Windows

    func newTab(_ address: String?, beside window: NSWindow?) { show(address: address, beside: window) }

    private func show(address: String? = nil, existing: String? = nil, beside other: NSWindow?) {
        let controller = BrowserWindowController(page: Page(engine: engine))
        controller.openTab = { [weak self] in self?.newTab($0, beside: $1) }
        controller.onClose = { [weak self] closed in self?.windows.removeAll { $0 === closed } }
        windows.append(controller)
        guard let window = controller.window else { return }
        if let other { other.addTabbedWindow(window, ordered: .above) } else {
            window.center()
            window.tabbingMode = .disallowed
        }
        window.makeKeyAndOrderFront(nil)
        window.tabbingMode = .preferred
        if address == nil && existing == nil { controller.openLocation() } else { window.makeFirstResponder(controller.pageView) }
        Task {
            do {
                try await controller.page.open(existing: existing)
                if let address { await controller.page.go(to: address) }
            } catch { if engine.isRunning { fatal(error.localizedDescription) } }
        }
    }

    @objc func newWindow() { newTab(nil, beside: nil) }
    @objc func newTabCommand() { newTab(nil, beside: NSApp.keyWindow ?? windows.last?.window) }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard engine.isRunning else { waitingURLs += urls; return }
        for url in urls { newTab(url.absoluteString, beside: windows.last?.window) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows && windows.isEmpty { newWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard engine.isRunning else { return .terminateNow }
        isQuitting = true
        Task {
            await engine.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Menus

    private static func menu() -> NSMenu {
        typealias Item = (String, Selector?, String)
        let main = NSMenu()
        func add(_ title: String, _ items: [Item?]) -> NSMenu {
            let menu = NSMenu(title: title)
            for item in items {
                guard let (name, action, key) = item else { menu.addItem(.separator()); continue }
                menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            }
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = add("Blood Browser", [
            ("About Blood Browser", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""), ("Licenses", #selector(showLicenses), ""), nil,
            ("Hide Blood Browser", #selector(NSApplication.hide(_:)), "h"), ("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h"),
            ("Show All", #selector(NSApplication.unhideAllApplications(_:)), ""), nil,
            ("Quit Blood Browser", #selector(NSApplication.terminate(_:)), "q"),
        ])
        app.item(withTitle: "Hide Others")?.keyEquivalentModifierMask = [.command, .option]
        _ = add("File", [
            ("New Window", #selector(newWindow), "n"), ("New Tab", #selector(newTabCommand), "t"),
            ("Open Location…", #selector(BrowserWindowController.openLocation), "l"), nil,
            ("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        _ = add("Edit", [
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        _ = add("View", [
            ("Reload Page", #selector(BrowserWindowController.reloadPage), "r"), nil,
            ("Actual Size", #selector(BrowserWindowController.actualSize), "0"), ("Zoom In", #selector(BrowserWindowController.zoomIn), "+"),
            ("Zoom Out", #selector(BrowserWindowController.zoomOut), "-"),
        ])
        _ = add("History", [
            ("Back", #selector(BrowserWindowController.goBack), "["), ("Forward", #selector(BrowserWindowController.goForward), "]"),
        ])
        NSApp.windowsMenu = add("Window", [
            ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), ("Zoom", #selector(NSWindow.performZoom(_:)), ""),
        ])
        NSApp.helpMenu = add("Help", [("Save Debug Report…", #selector(BrowserWindowController.saveDebugReport), "")])
        return main
    }

    @objc func showLicenses() {
        if let notices = Bundle.main.url(forResource: "NOTICES", withExtension: "txt") { NSWorkspace.shared.open(notices) }
    }
}
