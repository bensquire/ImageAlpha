import AppKit

@main
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {

    static func main() {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Preferences.registerDefaults()

        // Build menu bar early so it's ready before any windows
        NSApp.mainMenu = buildMainMenu()
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// Waits for saves in progress. NSDocument asks about edited documents, but
    /// an unedited one can be saving too, and quitting 0.5 s into overwriting a
    /// 12 MP image left the file as it was. A save that fails keeps the app
    /// open, with NSDocument's error on screen.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let saves = ImageAlphaDocument.savesInProgress
        guard !saves.isEmpty else { return .terminateNow }
        Task { @MainActor in
            var allSaved = true
            for save in saves where await !save.value {
                allSaved = false
            }
            sender.reply(toApplicationShouldTerminate: allSaved)
        }
        return .terminateLater
    }

    // MARK: - Menu Construction

    private func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "ImageAlpha")
        appMenuItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "About ImageAlpha", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide ImageAlpha", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit ImageAlpha", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // File menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(
            withTitle: "New", action: #selector(NSDocumentController.newDocument(_:)), keyEquivalent: "n")
        fileMenu.addItem(
            withTitle: "Open…", action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "o")
        // No Open Recent here: AppKit inserts its own after Open…, and a
        // hand-built one showed up as a second copy (checked in the running app).
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(withTitle: "Save…", action: #selector(NSDocument.save(_:)), keyEquivalent: "s")
        let saveAs = fileMenu.addItem(
            withTitle: "Save As…", action: #selector(NSDocument.saveAs(_:)), keyEquivalent: "S")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(
            withTitle: "Revert to Saved", action: #selector(NSDocument.revertToSaved(_:)), keyEquivalent: "")

        // Edit menu
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // View menu
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu
        viewMenu.addItem(withTitle: "Zoom In", action: #selector(zoomInAction(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Zoom Out", action: #selector(zoomOutAction(_:)), keyEquivalent: "-")

        // Tools menu
        let toolsMenuItem = NSMenuItem()
        mainMenu.addItem(toolsMenuItem)
        toolsMenuItem.submenu = buildToolsMenu()

        // Window menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: "")
        // AppKit adds the window list here, and Enter Full Screen and the tab
        // items to the View menu, by itself (checked in the running app).
        NSApp.windowsMenu = windowMenu

        // Help menu
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        helpMenu.addItem(
            withTitle: "ImageAlpha Help", action: #selector(openHelpPage(_:)), keyEquivalent: "?")
        NSApp.helpMenu = helpMenu

        return mainMenu
    }

    /// Each submenu opens with the preference in use ticked.
    func buildToolsMenu() -> NSMenu {
        let toolsMenu = NSMenu(title: "Tools")
        let ditherSubmenu = NSMenu(title: "Dithering")
        let ditherItem = NSMenuItem(title: "Dithering", action: nil, keyEquivalent: "")
        ditherItem.submenu = ditherSubmenu
        toolsMenu.addItem(ditherItem)

        for (title, isDithered) in [("Dithered", true), ("No Dithering", false)] {
            let item = ditherSubmenu.addItem(
                withTitle: title, action: #selector(setDithering(_:)), keyEquivalent: "")
            item.tag = isDithered ? 1 : 0
            item.state = isDithered == Preferences.dithering ? .on : .off
        }

        // Speed submenu
        let speedSubmenu = NSMenu(title: "Quality")
        let speedItem = NSMenuItem(title: "Quality", action: nil, keyEquivalent: "")
        speedItem.submenu = speedSubmenu
        toolsMenu.addItem(speedItem)

        let speedEntries: [(String, Int)] = [
            ("Best (slowest)", 1),
            ("High", 2),
            ("Default", 3),
            ("Fast", 6),
            ("Fastest (lowest quality)", 10),
        ]
        for (title, speed) in speedEntries {
            let item = speedSubmenu.addItem(
                withTitle: title, action: #selector(setSpeed(_:)), keyEquivalent: "")
            item.tag = speed
            item.state = speed == Preferences.speed ? .on : .off
        }
        return toolsMenu
    }

    // MARK: - Help

    /// There's no help book for showHelp(_:) to open (it needs
    /// CFBundleHelpBookName; /documentation/appkit/nsapplication/showhelp(_:)),
    /// so Help opens the project's page, whose README explains the app.
    // A well-formed literal; URL(string:) returns nil only for malformed text.
    // swift-format-ignore: NeverForceUnwrap
    private static let helpURL = URL(string: "https://github.com/bensquire/ImageAlpha")!

    @objc func openHelpPage(_ sender: Any?) {
        NSWorkspace.shared.open(Self.helpURL)
    }

    // MARK: - View Actions

    @objc func zoomInAction(_ sender: Any?) {
        currentCanvas()?.zoomIn(sender)
    }

    @objc func zoomOutAction(_ sender: Any?) {
        currentCanvas()?.zoomOut(sender)
    }

    /// The canvas in the current document's window, if there is one.
    private func currentCanvas() -> ImageCanvasNSView? {
        guard let doc = NSDocumentController.shared.currentDocument as? ImageAlphaDocument,
            let hostingView = doc.windowControllers.first?.window?.contentView
        else { return nil }
        return findCanvasNSView(in: hostingView)
    }

    private func findCanvasNSView(in view: NSView) -> ImageCanvasNSView? {
        if let canvas = view as? ImageCanvasNSView { return canvas }
        for sub in view.subviews {
            if let found = findCanvasNSView(in: sub) { return found }
        }
        return nil
    }

    // MARK: - Helpers

    private func selectMenuItem(_ sender: NSMenuItem) {
        guard let menu = sender.menu else { return }
        for item in menu.items {
            item.state = item == sender ? .on : .off
        }
    }

    private func forEachDocument(_ body: (ImageAlphaDocument) -> Void) {
        for doc in NSDocumentController.shared.documents {
            if let alphaDoc = doc as? ImageAlphaDocument {
                body(alphaDoc)
            }
        }
    }

    // MARK: - Dithering Menu

    @objc func setDithering(_ sender: NSMenuItem) {
        Preferences.dithering = sender.tag == 1
        selectMenuItem(sender)
        forEachDocument { $0.model.updateDithering() }
    }

    // MARK: - Speed Menu

    @objc func setSpeed(_ sender: NSMenuItem) {
        Preferences.speed = sender.tag
        selectMenuItem(sender)
        forEachDocument { $0.model.updateSpeed() }
    }
}
