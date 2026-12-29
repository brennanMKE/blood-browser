import AppKit

/// A window, or a tab in one, with one page.
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSMenuItemValidation {
    let page: Page
    let pageView: PageView
    let addressField = NSTextField()
    private let spinner = NSProgressIndicator()
    let backButton = NSButton(), forwardButton = NSButton(), reloadButton = NSButton()
    private var isEditing = false
    var onClose: ((BrowserWindowController) -> Void)?
    var openTab: ((_ address: String?, _ beside: NSWindow?) -> Void)?

    init(page: Page) {
        self.page = page
        pageView = PageView(page: page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "New Tab"
        window.contentView = makeContent()
        window.minSize = NSSize(width: 480, height: 320)
        window.tabbingIdentifier = "browser"
        window.tabbingMode = .preferred
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        addressField.placeholderString = "Search or enter an address"
        addressField.bezelStyle = .roundedBezel
        addressField.controlSize = .large
        addressField.font = .systemFont(ofSize: 13)
        addressField.usesSingleLineMode = true
        addressField.lineBreakMode = .byTruncatingTail
        addressField.cell?.sendsActionOnEndEditing = false
        addressField.delegate = self
        addressField.target = self
        addressField.action = #selector(goToAddress)
        addressField.setAccessibilityLabel("Address")
        pageView.openInNewTab = { [weak self] in self?.openTab?($0, self?.window) }
        page.onChange = { [weak self] in self?.pageChanged() }
        page.onPicture = { [weak self] in self?.pageView.pictureChanged() }
        page.onDialog = { [weak self] in await self?.showDialog($0) ?? (false, nil) }
        page.onChooseFiles = { [weak self] in await self?.chooseFiles($0) ?? [] }
        page.onClosed = { [weak self] in self?.close() }
        pageChanged()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func makeContent() -> NSView {
        for (button, title, symbol, action) in [(backButton, "Back", "chevron.left", #selector(goBack)),
                                                (forwardButton, "Forward", "chevron.right", #selector(goForward)),
                                                (reloadButton, "Reload", "arrow.clockwise", #selector(reloadOrStop))] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.imagePosition = .imageOnly
            button.bezelStyle = .toolbar
            button.toolTip = title
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: 32).isActive = true
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addressField.setContentHuggingPriority(.init(1), for: .horizontal)
        addressField.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        // Invisible, the spinner still takes its place, so the address field doesn't jump.
        let bar = NSStackView(views: [backButton, forwardButton, reloadButton, addressField, spinner])
        bar.detachesHiddenViews = false
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        let line = NSBox()
        line.boxType = .separator
        let content = NSView()
        for view in [bar, line, pageView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor), bar.heightAnchor.constraint(equalToConstant: 42),
            line.topAnchor.constraint(equalTo: bar.bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            pageView.topAnchor.constraint(equalTo: line.bottomAnchor), pageView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        return content
    }

    private func pageChanged() {
        window?.title = page.title.isEmpty ? (page.address.isEmpty ? "New Tab" : page.address) : page.title
        if !isEditing { addressField.stringValue = page.address }
        backButton.isEnabled = page.canGoBack
        forwardButton.isEnabled = page.canGoForward
        let title = page.isLoading ? "Stop" : "Reload"
        reloadButton.image = NSImage(systemSymbolName: page.isLoading ? "xmark" : "arrow.clockwise", accessibilityDescription: title)
        reloadButton.toolTip = title
        reloadButton.isEnabled = !page.address.isEmpty
        if page.isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        pageView.pictureChanged()
    }

    // MARK: Actions

    @objc func goToAddress() {
        guard let url = Address.url(for: addressField.stringValue) else { return }
        isEditing = false
        window?.makeFirstResponder(pageView)
        Task { await page.go(to: url) }
    }

    @objc func goBack() { Task { await page.move(by: -1) } }
    @objc func goForward() { Task { await page.move(by: 1) } }
    @objc func reloadPage() { page.reload() }
    @objc func reloadOrStop() { if page.isLoading { page.stop() } else { page.reload() } }
    @objc func openLocation() { window?.makeFirstResponder(addressField) }
    @objc func zoomIn() { pageView.setZoom(pageView.zoom * 1.15) }
    @objc func zoomOut() { pageView.setZoom(pageView.zoom / 1.15) }
    @objc func actualSize() { pageView.setZoom(1) }
    /// The + button of the tab bar.
    override func newWindowForTab(_ sender: Any?) { openTab?(nil, window) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack): page.canGoBack
        case #selector(goForward): page.canGoForward
        case #selector(reloadPage): !page.address.isEmpty
        default: true
        }
    }

    func controlTextDidBeginEditing(_ notification: Notification) { isEditing = true }
    func controlTextDidEndEditing(_ notification: Notification) { isEditing = false }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)) else { return false }
        isEditing = false
        addressField.stringValue = page.address
        window?.makeFirstResponder(pageView)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        page.onClosed = nil
        page.close()
        onClose?(self)
    }

    // MARK: What a page asks

    private func showDialog(_ dialog: Message) async -> (accept: Bool, text: String?) {
        guard let window else { return (false, nil) }
        let kind = dialog.string("type") ?? "alert"
        let alert = NSAlert()
        let host = URL(string: page.address)?.host() ?? "This page"
        alert.messageText = kind == "beforeunload" ? "Leave this page?" : "\(host) says:"
        alert.informativeText = kind == "beforeunload" ? "Changes you made may not be saved." : dialog.string("message") ?? ""
        alert.addButton(withTitle: kind == "beforeunload" ? "Leave" : "OK")
        if kind != "alert" { alert.addButton(withTitle: "Cancel") }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        if kind == "prompt" {
            field.stringValue = dialog.string("defaultPrompt") ?? ""
            alert.accessoryView = field
        }
        let accepted = await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
        return (accepted, accepted && kind == "prompt" ? field.stringValue : nil)
    }

    // MARK: Debug report

    @objc func saveDebugReport() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Blood Browser Report \(Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)))"
        panel.message = "Saves a folder with a picture of this page, its address and its errors. Look through it before you share it."
        Task {
            guard await panel.beginSheetModal(for: window) == .OK, let folder = panel.url else { return }
            do { try await writeReport(to: folder) } catch { _ = await NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    func writeReport(to folder: URL) async throws {
        var model = [CChar](repeating: 0, count: 64), size = 64
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let system = "Blood Browser \(version), macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))"
        let text = await "\(system)\nWindow: \(pageView.bounds.size), zoom \(pageView.zoom)\n\n\(page.report())"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(path: "report.txt"))
        if let picture = page.picture {
            try NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:])?.write(to: folder.appending(path: "page.png"))
        }
    }

    private func chooseFiles(_ several: Bool) async -> [String] {
        guard let window else { return [] }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = several
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls.map(\.path) : []
    }
}
