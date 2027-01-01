import AppKit
import SwiftUI

class ImageAlphaDocument: NSDocument {

    let model = DocumentModel()
    private var optimizeWithImageOptimCheckbox: NSButton?
    /// What the save under way writes, settled before NSDocument asks for it.
    private var dataToSave: Data?
    /// Hands a saved file on, giving whether there was an app to take it; tests
    /// put their own in its place.
    var optimize: (URL) -> Bool = ImageAlphaDocument.openInImageOptim
    /// Whether ImageOptim has been handed the file since it was last read or saved.
    var isWithImageOptim = false
    private static let imageOptimBundleID = "net.pornel.ImageOptim"
    private static let frameName = "ImageAlphaDocument"

    /// Saves that haven't finished, each giving whether it succeeded, for
    /// quitting to wait on.
    private(set) static var savesInProgress: Set<Task<Bool, Never>> = []

    override class var autosavesInPlace: Bool { false }

    /// Decodes here, so a file that isn't an image fails the open with an
    /// error NSDocument shows, instead of leaving an empty window. Reads run on
    /// the main thread while canConcurrentlyReadDocuments(ofType:) keeps its
    /// default of false. /documentation/appkit/nsdocument/canconcurrentlyreaddocuments(oftype:)
    override func read(from url: URL, ofType typeName: String) throws {
        try MainActor.assumeIsolated {
            try model.loadImage(from: url)
            isWithImageOptim = false
        }
    }

    override func makeWindowControllers() {
        model.didChangeParameters = { [weak self] in
            self?.updateChangeCount(.changeDone)
        }

        // Not a method of the document: the blank window closes once the first
        // of several promised files opens, and the rest arrive after that.
        let contentView = DocumentContentView(
            model: model,
            onDrop: { [weak self] urls, areCopies in
                Self.openDropped(urls, areCopies: areCopies, onto: self)
            },
            dragOutProvider: { [weak self] in self?.promisedPNG })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSHostingView(rootView: contentView)
        window.minSize = NSSize(width: 500, height: 400)
        place(window)

        // No title here: addWindowController(_:) has the document fill it in,
        // proxy icon and all. /documentation/appkit/nsdocument/addwindowcontroller(_:)
        let controller = NSWindowController(window: window)
        addWindowController(controller)
    }

    /// Where the last window was left. Only one open window can have the
    /// autosave name (/documentation/appkit/nswindow/setframeautosavename(_:)),
    /// so any more read the frame for themselves, then step down and right of
    /// the last one; without that they opened exactly over each other.
    private func place(_ window: NSWindow) {
        window.center()
        if window.setFrameAutosaveName(Self.frameName) { return }
        window.setFrameUsingName(Self.frameName)
        let others = NSDocumentController.shared.documents.filter { $0 !== self }
        if let last = others.compactMap({ $0.windowControllers.first?.window }).last(where: \.isVisible) {
            let corner = NSPoint(x: last.frame.minX, y: last.frame.maxY)
            window.cascadeTopLeft(from: last.cascadeTopLeft(from: corner))
        }
    }

    override func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] {
        return ["public.png"]
    }

    override func data(ofType typeName: String) throws -> Data {
        guard let data = dataToSave ?? model.quantizedPNGData else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.imageOptimBundleID) != nil
        else {
            return true
        }

        let checkbox = NSButton(checkboxWithTitle: "Optimize with ImageOptim", target: nil, action: nil)
        checkbox.state = Preferences.optimizeWithImageOptim ? .on : .off
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 32))
        checkbox.frame = NSRect(x: 8, y: 4, width: 234, height: 24)
        accessory.addSubview(checkbox)
        savePanel.accessoryView = accessory
        optimizeWithImageOptimCheckbox = checkbox
        return true
    }

    /// Saving overwrites the original with the quantized image, so confirm
    /// first. Every save to the file comes through here: File → Save "merely
    /// invokes" this method, and so does Save in the close and quit sheets
    /// (NSDocument.h, saveDocument: and canCloseDocumentWithDelegate:).
    override func save(
        withDelegate delegate: Any?, didSave didSaveSelector: Selector?, contextInfo: UnsafeMutableRawPointer?
    ) {
        // Left by a Save panel that was cancelled; a new panel makes its own.
        optimizeWithImageOptimCheckbox = nil

        guard let url = fileURL else {
            // Untitled: NSDocument runs the Save panel, so nothing is overwritten.
            // /documentation/appkit/nsdocument/save(withdelegate:didsave:contextinfo:)
            super.save(withDelegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
            return
        }

        let alert = NSAlert()
        alert.messageText = "Overwrite original file?"
        alert.informativeText =
            "This will replace \"\(url.lastPathComponent)\" with the quantized image. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: "Cancel")

        let finish = { (response: NSApplication.ModalResponse) in
            self.continueSave(
                after: response, delegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
        }
        // "may be nil, in which case the sender should present an app-modal
        // panel." /documentation/appkit/nsdocument/windowforsheet
        if let window = windowForSheet {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    /// Carries out the choice made in the overwrite alert. Whoever asked for
    /// the save hears the outcome either way, so a close or quit can go ahead
    /// or stop.
    func continueSave(
        after response: NSApplication.ModalResponse,
        delegate: Any?, didSave didSaveSelector: Selector?, contextInfo: UnsafeMutableRawPointer?
    ) {
        switch response {
        case .alertFirstButtonReturn:
            // NSDocument's own save also checks whether another app has changed
            // the file. /documentation/appkit/nsdocument/save(withdelegate:didsave:contextinfo:)
            acceptImageOptimsChange()
            super.save(withDelegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
        case .alertSecondButtonReturn:
            runModalSavePanel(
                for: .saveAsOperation, delegate: delegate, didSave: didSaveSelector, contextInfo: contextInfo)
        default:
            reportSave(false, to: delegate, selector: didSaveSelector, contextInfo: contextInfo)
        }
    }

    /// ImageOptim rewrites the file it's handed, so every save after the first
    /// was followed by a second question, about "another application".
    /// NSDocument asks it when the file's date isn't this one.
    /// /documentation/appkit/nsdocument/filemodificationdate
    func acceptImageOptimsChange() {
        guard isWithImageOptim, let path = fileURL?.path,
            let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let date = attributes[.modificationDate] as? Date
        else { return }
        fileModificationDate = date
    }

    /// Sends the didSave callback NSDocument's save methods take, whose
    /// signature is document:didSave:contextInfo:.
    /// /documentation/appkit/nsdocument/runmodalsavepanel(for:delegate:didsave:contextinfo:)
    private func reportSave(
        _ didSave: Bool, to delegate: Any?, selector: Selector?, contextInfo: UnsafeMutableRawPointer?
    ) {
        guard let delegate = delegate as? NSObject, let selector, delegate.responds(to: selector) else {
            return
        }
        typealias DidSave =
            @convention(c) (NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
        let callback = unsafeBitCast(delegate.method(for: selector), to: DidSave.self)
        callback(delegate, selector, self, didSave, contextInfo)
    }

    override func save(
        to url: URL, ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // Capture checkbox state before the panel closes
        let shouldOptimize = shouldOptimizeWithImageOptim()
        if let checkbox = optimizeWithImageOptimCheckbox {
            Preferences.optimizeWithImageOptim = checkbox.state == .on
            optimizeWithImageOptimCheckbox = nil
        }

        let save = Task { @MainActor in
            // Saved files always get the maximum-effort encode, computed on
            // demand; the status line may briefly show the fast encode's larger size.
            var failure: Error?
            do {
                dataToSave = try await model.finalPNGData()
                try await super.save(to: url, ofType: typeName, for: saveOperation)
            } catch {
                failure = error
            }
            dataToSave = nil
            completionHandler(failure)
            if failure == nil {
                isWithImageOptim = shouldOptimize && optimize(url)
            }
            return failure == nil
        }
        Self.savesInProgress.insert(save)
        Task { @MainActor in
            _ = await save.value
            Self.savesInProgress.remove(save)
        }
    }

    /// Dropped files open as documents of their own, as from the Finder, so
    /// each gets its real type and file coordination; fileURL is "only for
    /// recording the document's location during its initial opening or saving".
    /// /documentation/appkit/nsdocument/fileurl
    /// A promised file, received into a temporary folder, opens untitled
    /// instead, so Save asks where to put it rather than offering to overwrite
    /// a copy nobody can see. NSDocument deletes that copy when the document
    /// closes (checked in the running app).
    /// /documentation/appkit/nsdocumentcontroller/duplicatedocument(withcontentsof:copying:displayname:)
    static func openDropped(_ urls: [URL], areCopies: Bool, onto target: ImageAlphaDocument?) {
        let controller = NSDocumentController.shared
        let opened = { (document: NSDocument?, wasAlreadyOpen: Bool, error: Error?) in
            if let error {
                controller.presentError(error)
            } else if let target, let document = document as? ImageAlphaDocument {
                document.replace(blankDocument: target, takingItsPlace: !wasAlreadyOpen)
            }
        }
        for url in urls {
            if areCopies {
                do {
                    let name = url.deletingPathExtension().lastPathComponent
                    let document = try controller.duplicateDocument(
                        withContentsOf: url, copying: false, displayName: name)
                    // It only derives a name from the one it's given, "dice
                    // copy" from "dice" (NSDocumentController.h).
                    document.displayName = name
                    document.windowControllers.forEach { $0.synchronizeWindowTitleWithDocumentName() }
                    opened(document, false, nil)
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    opened(nil, false, error)
                }
            } else {
                controller.openDocument(withContentsOf: url, display: true, completionHandler: opened)
            }
        }
    }

    /// Whether closing it loses nothing. No file isn't enough: a promised image
    /// has none either, and closing that one lost the work.
    var isBlank: Bool { fileURL == nil && model.sourceImage == nil }

    /// The blank window that received a drop gives way to the first image to
    /// open, which appears where it was.
    private func replace(blankDocument target: ImageAlphaDocument, takingItsPlace: Bool) {
        guard target.isBlank, NSDocumentController.shared.documents.contains(target) else { return }
        let frame = target.windowControllers.first?.window?.frame
        target.windowControllers.first?.window?.setFrameAutosaveName("")
        target.close()
        guard takingItsPlace, let frame, let window = windowControllers.first?.window else { return }
        window.setFrame(frame, display: true)
        window.setFrameAutosaveName(Self.frameName)
    }

    /// Named after the file as it is now, after a Save As or a rename too.
    var promisedPNG: PromisedPNG? {
        guard let data = model.quantizedPNGData else { return nil }
        let name = (fileURL ?? model.sourceURL)?.lastPathComponent
        return PromisedPNG(
            data: model.isShowingResult
                ? Task { data } : Task { [model] in try await model.currentPNGData() },
            fileName: ImageCanvasNSView.dragOutFileName(for: name))
    }

    /// Straight after a change the screen shows a preview, so this waits for the
    /// result rather than copy the one before it.
    @objc func copy(_ sender: Any?) {
        Task { @MainActor in
            guard let data = try? await model.currentPNGData(), let image = model.quantizedImage else {
                NSSound.beep()
                return
            }
            copy(data, showing: image)
        }
    }

    private func copy(_ data: Data, showing image: NSImage) {
        // A single pasteboard item carrying both representations; separate
        // items would let paste targets pick up the unquantized TIFF render.
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    private func shouldOptimizeWithImageOptim() -> Bool {
        if let checkbox = optimizeWithImageOptimCheckbox {
            return checkbox.state == .on
        }
        return Preferences.optimizeWithImageOptim
    }

    private static func openInImageOptim(url: URL) -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: imageOptimBundleID)
        else { return false }
        NSWorkspace.shared.open(
            [url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let action = menuItem.action
        if action == #selector(ImageAlphaDocument.copy(_:)) {
            return model.quantizedPNGData != nil
        }
        if model.sourceImage == nil {
            if action == #selector(NSDocument.save(_:)) || action == #selector(NSDocument.saveAs(_:)) {
                return false
            }
        }
        return super.validateMenuItem(menuItem)
    }
}
