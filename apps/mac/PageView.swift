import AppKit

/// Draws a page's latest picture and sends it the mouse, scrolling and keys.
final class PageView: NSView, @preconcurrency NSTextInputClient {
    let page: Page
    var openInNewTab: ((String) -> Void)?
    private(set) var zoom = 1.0
    private let message = NSTextField(wrappingLabelWithString: "")
    private var typing: NSEvent?
    private var typed = false
    private var marked = ""
    private var isAskingCursor = false
    private var hovered: CGPoint?

    init(page: Page) {
        self.page = page
        super.init(frame: .zero)
        message.alignment = .center
        message.font = .systemFont(ofSize: 15)
        message.textColor = .secondaryLabelColor
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -80),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Web page")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: Picture

    func pictureChanged() {
        message.stringValue = page.problem ?? ""
        message.isHidden = page.problem == nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let picture = page.problem == nil && !page.address.isEmpty ? page.picture : nil
        (picture == nil ? NSColor.windowBackgroundColor : .white).setFill()
        bounds.fill()
        guard let picture, let context = NSGraphicsContext.current?.cgContext else { return }
        // At its own size, so a page isn't stretched while the window is being resized.
        let scale = window?.backingScaleFactor ?? 2
        let size = CGSize(width: Double(picture.width) / scale, height: Double(picture.height) / scale)
        context.saveGState()
        context.interpolationQuality = .none
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(picture, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        updateSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSize()
        viewDidChangeEffectiveAppearance()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSize()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        page.setDark(effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        needsDisplay = true
    }

    private func updateSize() {
        guard let window else { return }
        page.resize(CGSize(width: (bounds.width / zoom).rounded(), height: (bounds.height / zoom).rounded()),
                    scale: window.backingScaleFactor * zoom)
    }

    func setZoom(_ value: Double) {
        zoom = min(max(value, 0.5), 3)
        updateSize()
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x / zoom, y: p.y / zoom)
    }

    private func modifiers(_ event: NSEvent) -> Int {
        let flags = event.modifierFlags
        return (flags.contains(.option) ? 1 : 0) | (flags.contains(.control) ? 2 : 0)
            | (flags.contains(.command) ? 4 : 0) | (flags.contains(.shift) ? 8 : 0)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
        if event.modifierFlags.contains(.command) { return }
        page.mouse("mousePressed", at: point(event), button: "left", buttons: 1, clicks: event.clickCount, modifiers: modifiers(event))
    }

    override func mouseUp(with event: NSEvent) {
        let at = point(event)
        if event.modifierFlags.contains(.control) { return }
        if event.modifierFlags.contains(.command) {
            Task { if let link = await page.link(at: at) { openInNewTab?(link) } }
            return
        }
        page.mouse("mouseReleased", at: at, button: "left", clicks: event.clickCount, modifiers: modifiers(event))
        if event.clickCount == 1 { Task { await showChoices(at: at) } }
    }

    override func mouseDragged(with event: NSEvent) {
        page.mouse("mouseMoved", at: point(event), button: "left", buttons: 1, modifiers: modifiers(event))
    }

    override func mouseMoved(with event: NSEvent) {
        let at = point(event)
        page.mouse("mouseMoved", at: at, modifiers: modifiers(event))
        hovered = at
        guard !isAskingCursor else { return }
        isAskingCursor = true
        Task {
            while let at = hovered {
                hovered = nil
                Self.cursor(await page.cursor(at: at)).set()
                try? await Task.sleep(for: .milliseconds(60))
            }
            isAskingCursor = false
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        page.mouse("mouseMoved", at: CGPoint(x: -1, y: -1))
        NSCursor.arrow.set()
    }

    static func cursor(_ name: String?) -> NSCursor {
        switch name {
        case "pointer": .pointingHand
        case "text": .iBeam
        case "vertical-text": .iBeamCursorForVerticalLayout
        case "crosshair": .crosshair
        case "grab": .openHand
        case "grabbing", "move": .closedHand
        case "not-allowed", "no-drop": .operationNotAllowed
        case "col-resize", "ew-resize": .resizeLeftRight
        case "row-resize", "ns-resize": .resizeUpDown
        default: .arrow
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let step = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        page.scroll(by: CGSize(width: -event.scrollingDeltaX * step / zoom, height: -event.scrollingDeltaY * step / zoom),
                    at: point(event), modifiers: modifiers(event))
    }

    private func showChoices(at point: CGPoint) async {
        guard let choices = await page.choices(at: point), !choices.titles.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, title) in choices.titles.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(chose), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.isEnabled = choices.enabled.indices.contains(index) ? choices.enabled[index] : true
            item.state = index == choices.selected ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CGPoint(x: choices.origin.x * zoom, y: choices.origin.y * zoom), in: self)
    }

    @objc private func chose(_ item: NSMenuItem) { Task { await page.choose(item.tag) } }

    override func rightMouseDown(with event: NSEvent) {
        let at = point(event)
        Task {
            let link = await page.link(at: at)
            let hasSelection = await !page.selectedText().isEmpty
            let menu = NSMenu()
            if let link {
                for (title, action) in [("Open Link in New Tab", #selector(openLink)), ("Copy Link", #selector(copyLink))] {
                    let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                    item.target = self
                    item.representedObject = link
                }
                menu.addItem(.separator())
            }
            if hasSelection { menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "") }
            menu.addItem(withTitle: "Back", action: #selector(BrowserWindowController.goBack), keyEquivalent: "")
            menu.addItem(withTitle: "Forward", action: #selector(BrowserWindowController.goForward), keyEquivalent: "")
            menu.addItem(withTitle: "Reload", action: #selector(BrowserWindowController.reloadPage), keyEquivalent: "")
            menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
        }
    }

    @objc private func openLink(_ item: NSMenuItem) { (item.representedObject as? String).map { openInNewTab?($0) } }
    @objc private func copyLink(_ item: NSMenuItem) { (item.representedObject as? String).map(Self.setClipboard) }

    // MARK: Editing

    static func setClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func copy(_ sender: Any?) {
        Task { let text = await page.selectedText(); if !text.isEmpty { Self.setClipboard(text) } }
    }

    @objc func cut(_ sender: Any?) {
        Task {
            let text = await page.selectedText()
            guard !text.isEmpty else { return }
            Self.setClipboard(text)
            press("Backspace", "Backspace", 8)
        }
    }

    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { page.insert(text) }
    }

    override func selectAll(_ sender: Any?) { Task { await page.selectAll() } }

    // MARK: Keys

    /// Mac key codes of the keys that type nothing: their name, and the number web pages expect.
    private static let named: [UInt16: (String, Int)] = [
        36: ("Enter", 13), 76: ("Enter", 13), 48: ("Tab", 9), 51: ("Backspace", 8), 117: ("Delete", 46), 53: ("Escape", 27),
        123: ("ArrowLeft", 37), 126: ("ArrowUp", 38), 124: ("ArrowRight", 39), 125: ("ArrowDown", 40),
        115: ("Home", 36), 119: ("End", 35), 116: ("PageUp", 33), 121: ("PageDown", 34),
        122: ("F1", 112), 120: ("F2", 113), 99: ("F3", 114), 118: ("F4", 115), 96: ("F5", 116), 97: ("F6", 117),
    ]
    /// Where each key is on the keyboard, for pages that care (`KeyboardEvent.code`).
    private static let codes: [UInt16: String] = {
        let letters: [(UInt16, String)] = [(0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"), (34, "I"),
            (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"), (35, "P"), (12, "Q"), (15, "R"), (1, "S"), (17, "T"),
            (32, "U"), (9, "V"), (13, "W"), (7, "X"), (16, "Y"), (6, "Z")]
        let digits: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        var all: [UInt16: String] = [49: "Space", 27: "Minus", 24: "Equal", 33: "BracketLeft", 30: "BracketRight", 42: "Backslash",
                                     41: "Semicolon", 39: "Quote", 50: "Backquote", 43: "Comma", 47: "Period", 44: "Slash", 76: "NumpadEnter"]
        for (code, letter) in letters { all[code] = "Key\(letter)" }
        for (digit, code) in digits.enumerated() { all[code] = "Digit\(digit)" }
        return all
    }()

    private func describe(_ event: NSEvent) -> (key: String, code: String, number: Int) {
        if let (name, number) = Self.named[event.keyCode] { return (name, Self.codes[event.keyCode] ?? name, number) }
        let code = Self.codes[event.keyCode] ?? ""
        let key = event.characters.flatMap { $0.isEmpty ? nil : $0 } ?? event.charactersIgnoringModifiers ?? ""
        let number = code.hasPrefix("Key") || code.hasPrefix("Digit") ? Int(code.unicodeScalars.last!.value) : code == "Space" ? 32 : 0
        return (key, code, number)
    }

    private func press(_ key: String, _ code: String, _ number: Int, modifiers: Int = 0) {
        page.key("rawKeyDown", key: key, code: code, number: number, modifiers: modifiers)
        page.key("keyUp", key: key, code: code, number: number, modifiers: modifiers)
    }

    private func sendKey(_ event: NSEvent, text: String) {
        typed = true
        let (key, code, number) = describe(event)
        page.key(text.isEmpty ? "rawKeyDown" : "keyDown", key: key, code: code, number: number, text: text,
                 modifiers: modifiers(event), repeats: event.isARepeat)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            // What the Mac calls start and end of the line.
            switch event.keyCode {
            case 123, 126: press("Home", "Home", 36, modifiers: event.modifierFlags.contains(.shift) ? 8 : 0)
            case 124, 125: press("End", "End", 35, modifiers: event.modifierFlags.contains(.shift) ? 8 : 0)
            default: super.keyDown(with: event)
            }
            return
        }
        typing = event
        typed = false
        let wasComposing = hasMarkedText()
        if event.modifierFlags.contains(.control) { sendKey(event, text: "") } else { interpretKeyEvents([event]) }
        // Nothing took it, and it isn't half of a composed character.
        if !typed && !wasComposing && !hasMarkedText() { sendKey(event, text: "") }
        typing = nil
    }

    override func keyUp(with event: NSEvent) {
        let (key, code, number) = describe(event)
        page.key("keyUp", key: key, code: code, number: number, modifiers: modifiers(event))
    }

    override func doCommand(by selector: Selector) {
        guard let typing else { return }
        sendKey(typing, text: selector == #selector(insertNewline(_:)) ? "\r" : "")
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let wasComposing = hasMarkedText()
        marked = ""
        if let typing, !wasComposing, typing.characters == text { sendKey(typing, text: text) } else {
            typed = true
            page.insert(text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString)?.string ?? string as? String ?? ""
    }

    func unmarkText() { if !marked.isEmpty { page.insert(marked) }; marked = "" }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.utf16.count) }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        NSRect(origin: NSEvent.mouseLocation, size: CGSize(width: 1, height: 20))
    }
}
