// Drives the real window with real mouse and key events on local pages: apps/mac/test/test.sh PROGRAM [SNAPSHOT_DIR]
import AppKit

let arguments = CommandLine.arguments
let folder = FileManager.default.temporaryDirectory.appending(path: "blood-mac-test-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
func write(_ name: String, _ html: String) throws -> String {
    let file = folder.appending(path: name)
    try Data("<!doctype html><meta charset=utf-8><style>body{margin:0;font:16px sans-serif}a,input,select,button{position:absolute;left:20px;width:200px;height:30px}</style>\(html)".utf8).write(to: file)
    return file.absoluteString
}
let second = try write("second.html", "<title>Second</title><h1>Second page</h1>")
let first = try write("first.html", """
    <title>First</title><a id=a style="top:20px;background:#fdd" href="second.html">Go to second</a>
    <input id=i style="top:70px"><select id=s style="top:120px"><option>One<option>Two</select>
    <button id=b style="top:170px" onclick="this.textContent=prompt('Name?','x')">Ask</button>
    <a style="top:220px" target=_blank href="second.html">New tab</a>
    <script>s.onchange=()=>document.title='chose '+s.value</script><div style="height:3000px"></div>
    """)

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let browser = AppDelegate()
var failures = 0
@MainActor func check(_ name: String, _ passed: Bool) {
    print(passed ? "ok   \(name)" : "FAIL \(name)")
    if !passed { failures += 1 }
}
@MainActor func until(_ condition: @MainActor () async -> Bool) async -> Bool {
    for _ in 0..<100 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return false
}
@MainActor func click(_ c: BrowserWindowController, _ x: Double, _ y: Double) {
    let at = c.pageView.convert(NSPoint(x: x, y: y), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: 0, windowNumber: c.window!.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDown { c.pageView.mouseDown(with: event) } else { c.pageView.mouseUp(with: event) }
    }
}
@MainActor func press(_ c: BrowserWindowController, _ text: String, _ code: UInt16) {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
        let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: c.window!.windowNumber,
                                     context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        if type == .keyDown { c.pageView.keyDown(with: event) } else { c.pageView.keyUp(with: event) }
    }
}
@MainActor func snapshot(_ c: BrowserWindowController, _ name: String) {
    guard arguments.count > 2, let view = c.window?.contentView?.superview,
          let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: image)
    try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: arguments[2]).appending(path: "\(name).png"))
}

@MainActor func run() async {
    check("an address without a scheme", Address.url(for: " example.com/a?b ") == "https://example.com/a?b")
    check("a local server", Address.url(for: "localhost:3000") == "http://localhost:3000")
    check("words are a search", Address.url(for: "c++ notes") == "https://html.duckduckgo.com/html/?q=c%2B%2B%20notes")
    check("a script isn't an address", Address.url(for: "javascript:alert(1)")?.hasPrefix("https://html.duckduckgo.com") == true)

    browser.startEngine(program: URL(filePath: arguments[1]), profile: folder.appending(path: "profile"))
    browser.newTab(nil, beside: nil)
    let c = browser.windows[0], page = c.page
    _ = await until { page.target != nil }

    c.window?.contentView?.layoutSubtreeIfNeeded()
    check("the address field and buttons are visible", c.addressField.visibleRect.width > 700
          && [c.backButton, c.forwardButton, c.reloadButton].allSatisfy { $0.window != nil && $0.visibleRect.width >= 30 })
    check("the page fills the rest", c.pageView.bounds.width == 1160 && c.pageView.bounds.height > 740)
    c.addressField.stringValue = first
    c.goToAddress()
    check("opens an address", await until { page.title == "First" && page.picture != nil && !page.isLoading })
    snapshot(c, "local")

    click(c, 60, 85)
    press(c, "h", 4); press(c, "i", 34); press(c, "x", 7); press(c, "\u{7f}", 51)
    check("types and deletes in a field", await until { await page.ask("() => i.value") as? String == "hi" })
    await page.selectAll()
    check("reads the selection to copy", await page.selectedText() == "hi")
    c.pageView.insertText("é", replacementRange: NSRange(location: NSNotFound, length: 0))
    check("takes composed text", await until { await page.ask("() => i.value") as? String == "é" })

    let choices = await page.choices(at: CGPoint(x: 60, y: 135))
    check("finds a menu's choices", choices?.titles == ["One", "Two"] && choices?.selected == 0)
    await page.choose(1)
    check("chooses from a menu", await until { page.title == "chose Two" })

    page.onDialog = { _ in (accept: true, text: "Blood") }
    click(c, 60, 185)
    check("answers a prompt", await until { await page.ask("() => b.textContent") as? String == "Blood" })

    check("the pointer over a link", await page.cursor(at: CGPoint(x: 60, y: 35)) == "pointer")
    page.scroll(by: CGSize(width: 0, height: 500), at: CGPoint(x: 400, y: 300))
    check("scrolls", await until { (await page.ask("() => scrollY") as? NSNumber)?.doubleValue == 500 })
    page.scroll(by: CGSize(width: 0, height: -500), at: CGPoint(x: 400, y: 300))
    _ = await until { (await page.ask("() => scrollY") as? NSNumber)?.doubleValue == 0 }

    click(c, 60, 35)
    check("a clicked link is followed", await until { page.title == "Second" && page.address == second })
    check("can go back", await until { page.canGoBack && !page.canGoForward })
    c.goBack()
    check("goes back", await until { page.address == first && page.canGoForward })
    c.goForward()
    check("goes forward", await until { page.address == second })
    c.goBack()
    _ = await until { page.address == first && !page.isLoading }

    c.window?.setContentSize(NSSize(width: 700, height: 500))
    check("a resized window resizes the page", await until { (await page.ask("() => innerWidth") as? NSNumber)?.intValue == Int(c.pageView.bounds.width) })
    c.zoomIn()
    check("zooms", await until { (await page.ask("() => innerWidth") as? NSNumber)?.intValue ?? 999 < 620 })
    c.actualSize()
    _ = await until { (await page.ask("() => innerWidth") as? NSNumber)?.intValue == Int(c.pageView.bounds.width) }

    click(c, 60, 235)
    check("a link opens a new tab", await until { browser.windows.count == 2 && browser.windows[1].page.title == "Second" })
    if browser.windows.count == 2 {
        browser.windows[1].close()
        check("closes a tab, keeps the other", await until { browser.windows.count == 1 } && page.title != "")
    }

    check("the page has this Mac's time zone",
          (await page.ask("() => new Date(2027, 0, 12).getTimezoneOffset()") as? NSNumber)?.intValue
              == -TimeZone.current.secondsFromGMT(for: DateComponents(calendar: .current, year: 2027, month: 1, day: 12).date!) / 60)
    await page.ask("() => { setTimeout(() => { throw new Error('test failure') }); console.error('test message') }")
    _ = await until { page.log.contains { $0.contains("test failure") } }
    let saved = folder.appending(path: "report")
    try? await c.writeReport(to: saved)
    let report = (try? String(contentsOf: saved.appending(path: "report.txt"), encoding: .utf8)) ?? ""
    check("a debug report has the page's errors and picture", report.contains("test failure") && report.contains("test message")
          && report.contains("first.html") && FileManager.default.fileExists(atPath: saved.appending(path: "page.png").path))

    c.addressField.stringValue = "http://localhost:9/"
    c.goToAddress()
    check("says when a page can't be opened", await until { page.problem != nil })
    await page.go(to: first)
    check("recovers afterwards", await until { page.problem == nil && page.title == "First" })

    // Real sites, only to look at: they change, so nothing is checked.
    if arguments.count > 2 {
        c.window?.setContentSize(NSSize(width: 1160, height: 800))
        for (name, url) in [("wikipedia", "https://en.wikipedia.org/wiki/Web_browser"), ("hackernews", "https://news.ycombinator.com"),
                            ("search", Address.url(for: "blood programming language")!), ("apple", "https://www.apple.com")] {
            await page.go(to: url)
            _ = await until { !page.isLoading }
            try? await Task.sleep(for: .seconds(2))
            snapshot(c, name)
        }
    }
    let stopped = ContinuousClock.now
    browser.engine.onExit = nil
    await browser.engine.stop()
    check("the engine quits when asked", ContinuousClock.now - stopped < .seconds(1.9))
    try? FileManager.default.removeItem(at: folder)
    print(failures == 0 ? "All passed." : "\(failures) failed.")
    exit(failures == 0 ? 0 : 1)
}
Task { await run() }
app.run()
