import AppKit
import IOSurface
import Testing

@testable import ImageAlpha

/// Stands in for whoever asked for a save (the close sheet, quit review),
/// recording what NSDocument's didSave callback reports.
final class SaveRecorder: NSObject {
    struct Result {
        let document: NSDocument
        let didSave: Bool
        let contextInfo: UnsafeMutableRawPointer?
    }

    private(set) var results: [Result] = []

    @objc func document(_ document: NSDocument, didSave: Bool, contextInfo: UnsafeMutableRawPointer?) {
        results.append(Result(document: document, didSave: didSave, contextInfo: contextInfo))
    }
}

@MainActor
struct ImageAlphaDocumentTests {

    // MARK: - Overwrite confirmation

    @Test func cancellingTheOverwriteTellsTheCallerNothingWasSaved() throws {
        // Arrange: a close or quit waits on this answer before going ahead
        let url = try writeTestPNG(named: "image.png")
        let original = try Data(contentsOf: url)
        let document = try ImageAlphaDocument(contentsOf: url, ofType: "public.png")
        let recorder = SaveRecorder()
        let context = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
        defer { context.deallocate() }

        // Act
        document.continueSave(
            after: .alertThirdButtonReturn, delegate: recorder,
            didSave: #selector(SaveRecorder.document(_:didSave:contextInfo:)), contextInfo: context
        )

        // Assert
        let result = try #require(recorder.results.first)
        #expect(recorder.results.count == 1)
        #expect(result.document === document)
        #expect(!result.didSave)
        #expect(result.contextInfo == context)
        #expect(try Data(contentsOf: url) == original)
    }

    // MARK: - Saving

    private func open(_ url: URL) throws -> ImageAlphaDocument {
        let document = try ImageAlphaDocument(contentsOf: url, ofType: "public.png")
        document.optimize = { _ in false }
        return document
    }

    @Test func savingStraightAfterAChangeWritesWhatWasAskedFor() async throws {
        // Arrange: a first result with far more than 4 colours
        let url = try writeGradientPNG(named: "gradient.png")
        let document = try open(url)
        _ = try await document.model.finalPNGData()

        // Act
        document.model.numberOfColors = 4
        try await document.save(to: url, ofType: "public.png", for: .saveOperation)

        // Assert: the file used to hold the first result, and the document
        // counted as saved
        let saved = try #require(DecodedImage(pngData: Data(contentsOf: url)))
        #expect(uniqueColors(in: saved.rgba).count <= 4)
    }

    @Test func savingBeforeTheFirstResultWaitsForIt() async throws {
        // Arrange
        let url = try writeGradientPNG(named: "gradient.png")
        let document = try open(url)

        // Act
        try await document.save(to: url, ofType: "public.png", for: .saveOperation)

        // Assert: IHDR byte 25 is the color type; 3 means indexed
        #expect(try Data(contentsOf: url)[25] == 3)
    }

    @Test func twentyFourBitAfterAnOverwriteGivesBackTheOriginal() async throws {
        // Arrange: overwritten at 4 colours
        let url = try writeGradientPNG(named: "gradient.png")
        let original = try Data(contentsOf: url)
        let document = try open(url)
        document.model.numberOfColors = 4
        try await document.save(to: url, ofType: "public.png", for: .saveOperation)

        // Act
        document.model.numberOfColors = 257
        try await document.save(to: url, ofType: "public.png", for: .saveOperation)

        // Assert: the canvas shows the original, so that's what is written
        #expect(try Data(contentsOf: url) == original)
    }

    /// An open document whose file another app has since written.
    private func openThenChangeFile() throws -> (document: ImageAlphaDocument, changed: Date) {
        let url = try writeGradientPNG(named: "gradient.png")
        let document = try open(url)
        let changed = Date(timeIntervalSinceReferenceDate: 900_000_000)
        try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: url.path)
        return (document, changed)
    }

    @Test func overwritingWhatImageOptimWroteNeedsNoSecondQuestion() throws {
        // Arrange
        let (document, changed) = try openThenChangeFile()
        document.isWithImageOptim = true

        // Act
        document.acceptImageOptimsChange()

        // Assert: NSDocument asks when this isn't the file's date
        #expect(document.fileModificationDate == changed)
    }

    @Test func overwritingWhatAnotherAppWroteStillAsks() throws {
        // Arrange: never handed to ImageOptim
        let (document, changed) = try openThenChangeFile()

        // Act
        document.acceptImageOptimsChange()

        // Assert
        #expect(document.fileModificationDate != changed)
    }

    @Test func aSaveImageOptimDoesNotGetEndsTheException() async throws {
        // Arrange: open(_:) has nothing to hand the file to
        let url = try writeGradientPNG(named: "gradient.png")
        let document = try open(url)
        document.isWithImageOptim = true

        // Act
        try await document.save(to: url, ofType: "public.png", for: .saveOperation)

        // Assert
        #expect(!document.isWithImageOptim)
    }

    @Test func readingTheFileAgainEndsTheException() throws {
        // Arrange
        let url = try writeGradientPNG(named: "gradient.png")
        let document = try open(url)
        document.isWithImageOptim = true

        // Act: as Revert does
        try document.read(from: url, ofType: "public.png")

        // Assert
        #expect(!document.isWithImageOptim)
    }

    @Test func aDragOutIsNamedAfterTheFileSavedAs() async throws {
        // Arrange
        let document = try open(writeGradientPNG(named: "before.png"))
        let url = try makeTemporaryDirectory().appendingPathComponent("after.png")

        // Act
        try await document.save(to: url, ofType: "public.png", for: .saveAsOperation)

        // Assert
        #expect(document.promisedPNG?.fileName == "after-quantized.png")
    }

    @Test func aDragOutDuringAPreviewCarriesTheResultToCome() async throws {
        // Arrange: a preview is up, and its result isn't in
        let document = try open(writeGradientPNG(named: "gradient.png"))
        let surface = try makeSurface()
        _ = try await document.model.currentPNGData()
        document.model.drawPreview = { _, _ in surface }
        document.model.numberOfColors = 4
        await document.model.previewTask?.value

        // Act
        let promised = try #require(document.promisedPNG)
        let data = try await promised.data.value

        // Assert: the finished one, from before the change, has over 100
        #expect(uniqueColors(in: try #require(DecodedImage(pngData: data)).rgba).count <= 4)
    }

    @Test(.timeLimit(.minutes(1))) func aDragOutDoesNotKeepAClosedDocumentInMemory() async throws {
        // Arrange: the pasteboard keeps what was dragged until the next drag
        var document: ImageAlphaDocument? = try open(writeGradientPNG(named: "gradient.png"))
        weak let model = document?.model
        _ = try await model?.finalPNGData()
        let promised = try #require(document?.promisedPNG)

        // Act
        document = nil
        // A preview still being drawn holds it until it's done: seconds on CI,
        // where the first one has the shader to compile.
        while model != nil && !Task.isCancelled { await Task.yield() }

        // Assert
        #expect(model == nil)
        #expect(try await !promised.data.value.isEmpty)
    }

    // MARK: - Dropping

    @Test func aWindowWithNothingInItIsBlank() {
        // Act / Assert
        #expect(ImageAlphaDocument().isBlank)
    }

    @Test func aPromisedImageKeepsItsName() throws {
        // Arrange
        let url = try writeTestPNG(named: "promised beach.png")

        // Act
        ImageAlphaDocument.openDropped([url], areCopies: true, onto: nil)

        // Assert: AppKit called it "promised beach copy". Closed before the
        // window can be drawn.
        let document = try #require(
            NSDocumentController.shared.documents.first { $0.displayName.contains("promised beach") })
        let title = document.windowControllers.first?.window?.title
        document.close()
        #expect(document.displayName == "promised beach")
        #expect(title?.contains("copy") == false)
    }

    @Test func aPromisedImageIsNotBlankThoughItHasNoFile() throws {
        // Arrange: as duplicateDocument(withContentsOf:…) opens a promised file
        let url = try writeTestPNG(named: "promised.png")
        let document = try ImageAlphaDocument(for: nil, withContentsOf: url, ofType: "public.png")

        // Assert: it used to be closed, unsaved, by the next drop
        #expect(document.fileURL == nil)
        #expect(!document.isBlank)
    }

    // MARK: - Reading

    @Test func readingLoadsTheImage() throws {
        // Arrange
        let url = try writeTestPNG(named: "image.png")
        let document = ImageAlphaDocument()

        // Act
        try document.read(from: url, ofType: "public.png")

        // Assert
        #expect(document.model.sourceImage != nil)
    }

    @Test func readingAFileThatIsNotAnImageThrows() throws {
        // Arrange: the error must reach NSDocument, which shows it, rather
        // than leave an empty window behind
        let url = try writeTemporaryFile(named: "broken.png", contents: Data("not a png".utf8))
        let document = ImageAlphaDocument()

        // Act / Assert
        #expect(throws: (any Error).self) { try document.read(from: url, ofType: "public.png") }
    }
}
