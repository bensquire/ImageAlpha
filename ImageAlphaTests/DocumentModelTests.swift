import AppKit
import Testing

@testable import ImageAlpha

struct DocumentModelTests {

    // MARK: - Loading

    @MainActor @Test func failedLoadKeepsThePreviousImage() throws {
        // Arrange
        let good = try writeTestPNG(named: "good.png")
        let broken = try writeTemporaryFile(named: "broken.png", contents: Data("not a png".utf8))
        let model = DocumentModel()
        try model.loadImage(from: good)

        // Act
        #expect(throws: (any Error).self) { try model.loadImage(from: broken) }

        // Assert
        #expect(model.sourceURL == good)
        #expect(model.sourceImage != nil)
    }

    @MainActor @Test func openingAnImageLeavesTheDocumentUnedited() async throws {
        // Arrange
        let model = DocumentModel()
        var edits = 0

        // Act: as ImageAlphaDocument does: read, then make its window controllers
        try model.loadImage(from: writeTestPNG(named: "image.png"))
        model.didChangeParameters = { edits += 1 }
        try await Task.sleep(for: .milliseconds(200))

        // Assert
        #expect(edits == 0)
    }

    @MainActor @Test func aBurstOfParameterChangesMarksTheDocumentEditedOnce() async throws {
        // Arrange
        let model = DocumentModel()
        try model.loadImage(from: writeTestPNG(named: "image.png"))
        var edits = 0
        model.didChangeParameters = { edits += 1 }

        // Act: as a slider being scrubbed
        model.numberOfColors = 128
        model.numberOfColors = 64
        model.numberOfColors = 32
        try await Task.sleep(for: .milliseconds(200))

        // Assert
        #expect(edits == 1)
    }

    @MainActor @Test func settingAParameterToTheValueItHasIsNotAnEdit() async throws {
        // Arrange
        let model = DocumentModel()
        try model.loadImage(from: writeTestPNG(named: "image.png"))
        var edits = 0
        model.didChangeParameters = { edits += 1 }

        // Act: as picking the ticked item in the Tools menu does to every document
        let (dithering, speed) = (model.dithering, model.speed)
        model.dithering = dithering
        model.speed = speed
        model.bitDepthSliderValue = 8
        try await Task.sleep(for: .milliseconds(200))

        // Assert
        #expect(edits == 0)
    }

    // MARK: - Results

    @MainActor @Test func finalDataIsForTheParametersAsTheyStand() async throws {
        // Arrange: the first result is in, with far more than 4 colours
        let model = DocumentModel()
        try model.loadImage(from: writeGradientPNG(named: "gradient.png"))
        let first = try await model.finalPNGData()

        // Act: ask in the same breath as the change
        model.numberOfColors = 4
        let data = try await model.finalPNGData()

        // Assert: it used to be the first result again
        #expect(uniqueColors(in: try #require(DecodedImage(pngData: first)).rgba).count > 100)
        #expect(uniqueColors(in: try #require(DecodedImage(pngData: data)).rgba).count <= 4)
    }

    /// An image vImage can't convert: a mask.
    private func makeUnreadableImage() throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(count: 16) as CFData))
        return try #require(
            CGImage(
                maskWidth: 4, height: 4, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 4,
                provider: provider, decode: nil, shouldInterpolate: false))
    }

    @MainActor @Test func finalDataFailsWhenTheParametersHaveNoResult() async throws {
        // Arrange: a result is in, then the next quantization fails
        let model = DocumentModel()
        try model.loadImage(from: writeGradientPNG(named: "gradient.png"))
        _ = try await model.finalPNGData()
        model.sourceCGImage = try makeUnreadableImage()

        // Act
        model.numberOfColors = 4

        // Assert: rather than hand a save the result of the old parameters
        await #expect(throws: QuantizationError.self) { try await model.finalPNGData() }
    }

    /// Rings in four greys, 2000 pixels square: 63 ms to encode at level 9, so
    /// there is time to overtake a save, and 68 KB when done.
    private func makeRingsImage() throws -> CGImage {
        let side = 2000
        let rgba: [UInt8] = (0..<(side * side)).flatMap { i -> [UInt8] in
            let x = i % side
            let y = i / side
            let ring = (x * x + y * y) >> 16
            let value = UInt8(ring & 3) * 60
            return [value, value, value, 255]
        }
        return try makeTestCGImage(width: side, height: side, rgba: rgba)
    }

    /// Past the parameters' debounce, and any quantizing it set off.
    @MainActor private func settle(_ model: DocumentModel) async throws {
        try await Task.sleep(for: .milliseconds(200))
        while model.isBusy { await Task.yield() }
    }

    @MainActor @Test func aSaveOvertakenByRevertWritesTheNewImage() async throws {
        // Arrange: the rings, then a little noise, whose result is in long
        // before the rings are encoded and is larger
        let before = try writePNG(makeRingsImage(), named: "rings.png")
        let after = try writePNG(makeNoiseImage(width: 280, height: 280), named: "noise.png")
        let model = DocumentModel()
        model.speed = 10
        try model.loadImage(from: before)
        try await settle(model)

        // Act: the save starts encoding, and the file is read again meanwhile
        let save = Task { try await model.finalPNGData() }
        await Task.yield()
        try model.loadImage(from: after)
        let data = try await save.value

        // Assert: the rings used to land on the new image, being the smaller file
        let saved = try #require(DecodedImage(pngData: data))
        #expect(saved.width == 280)
        #expect(model.quantizedPNGData == data)
    }

    @MainActor @Test func aSaveOvertakenByAChangeWritesWhatWasChangedTo() async throws {
        // Arrange: 2 colours done and kept, then 4 colours, not yet encoded for saving
        let model = DocumentModel()
        model.speed = 10
        model.numberOfColors = 2
        try model.loadImage(from: writePNG(makeRingsImage(), named: "rings.png"))
        try await settle(model)
        let twoColors = try await model.finalPNGData()
        model.numberOfColors = 4
        try await settle(model)

        // Act: the save starts encoding 4 colours, and meanwhile it's 2 again
        let save = Task { try await model.finalPNGData() }
        await Task.yield()
        model.numberOfColors = 2
        model.requestQuantization()
        let data = try await save.value

        // Assert: not the 4 colours whose encode finished in between
        #expect(data == twoColors)
        #expect(model.quantizedPNGData == twoColors)
    }

    @MainActor @Test func anErrorStaysInTheStatusOnceTheColorsAreCounted() async throws {
        // Arrange: big enough that the error comes first, then the count
        let image = try makeGradientImage(width: 1000, height: 1000)
        let model = DocumentModel()
        try model.loadImage(from: writePNG(image, named: "big.png"))
        model.sourceCGImage = try makeUnreadableImage()

        // Act
        model.requestQuantization()
        while model.isBusy || model.sourceColorCount == nil { await Task.yield() }

        // Assert: the count used to put "Processing…" in its place, for good
        #expect(model.statusMessage.hasPrefix("Error:"), "status: \(model.statusMessage)")
    }

    @MainActor @Test func statusShowsTheColorsTheResultHas() async throws {
        // Arrange: one colour, quantized to at most 256
        let model = DocumentModel()
        try model.loadImage(from: writeTestPNG(named: "white.png"))

        // Act
        _ = try await model.finalPNGData()
        while model.sourceColorCount == nil { await Task.yield() }

        // Assert
        #expect(model.statusMessage.contains("Quantized: 1 colors"), "status: \(model.statusMessage)")
    }

    @MainActor @Test func countsColorsThatPremultiplyingWouldMerge() async throws {
        // Arrange: 256 reds, all at alpha 8, which premultiplied make 9
        let rgba: [UInt8] = (0..<256).flatMap { [UInt8($0), 100, 50, 8] as [UInt8] }
        let image = try makeTestCGImage(width: 16, height: 16, rgba: rgba)
        let model = DocumentModel()

        // Act
        try model.loadImage(from: writePNG(image, named: "faint.png"))
        while model.sourceColorCount == nil { await Task.yield() }

        // Assert
        #expect(model.sourceColorCount == 256)
    }

    @MainActor @Test func resultOpensAtTheSourcesSize() async throws {
        // Arrange: 32 pixels at 144 dpi, so 16 points
        let representation = NSBitmapImageRep(cgImage: try makeGradientImage(width: 32, height: 32))
        representation.size = NSSize(width: 16, height: 16)
        let source = try #require(representation.representation(using: .png, properties: [:]))
        let model = DocumentModel()
        try model.loadImage(from: writeTemporaryFile(named: "retina.png", contents: source))

        // Act
        let data = try await model.finalPNGData()

        // Assert
        let size = try #require(NSImage(data: data)).size
        #expect(abs(size.width - 16) < 0.01, "opens \(size.width) points wide")
    }

    // MARK: - bitDepthSliderValue

    @Test(arguments: [(256, 8.0), (128, 7.0), (257, 9.0), (2, 1.0), (1, 1.0)])
    func sliderShowsTheBitDepthOfTheColorCount(colors: Int, sliderValue: Double) async {
        // Arrange
        let model = await DocumentModel()
        await MainActor.run { model.numberOfColors = colors }

        // Act
        let value = await model.bitDepthSliderValue

        // Assert
        #expect(value == sliderValue)
    }

    @Test(arguments: [(8.0, 256), (5.0, 32), (9.0, 257), (1.0, 2), (0.0, 2)])
    func movingTheSliderPicksAColorCount(sliderValue: Double, colors: Int) async {
        // Arrange
        let model = await DocumentModel()

        // Act
        await MainActor.run { model.bitDepthSliderValue = sliderValue }

        // Assert
        let count = await model.numberOfColors
        #expect(count == colors)
    }

    @Test(arguments: 1...9)
    func sliderReadsBackEveryBitDepthItIsSetTo(bitDepth: Int) async {
        // Arrange
        let model = await DocumentModel()

        // Act
        await MainActor.run { model.bitDepthSliderValue = Double(bitDepth) }

        // Assert
        let value = await model.bitDepthSliderValue
        #expect(value == Double(bitDepth))
    }

    // MARK: - colorsDisplayString

    @Test(arguments: [256, 2])
    func colorsDisplayStringShowsTheColorCount(colors: Int) async {
        // Arrange
        let model = await DocumentModel()
        await MainActor.run { model.numberOfColors = colors }

        // Act
        let display = await model.colorsDisplayString

        // Assert
        #expect(display == "\(colors)")
    }

    @Test func colorsAbove256DisplayAs24Bit() async {
        // Arrange
        let model = await DocumentModel()
        await MainActor.run { model.numberOfColors = 257 }

        // Act
        let display = await model.colorsDisplayString

        // Assert
        #expect(display == "24-bit")
    }

    // MARK: - formatStatus

    @Test func formatStatusWithAllFields() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: 10000,
            sourceColorCount: 50000,
            colorsDisplay: "256",
            locale: Locale(identifier: "en_US")
        )

        // Assert
        #expect(result.contains("Original:"))
        #expect(result.contains("50,000 colors"))
        #expect(result.contains("10,000 bytes"))
        #expect(result.contains("Quantized:"))
        #expect(result.contains("256 colors"))
        #expect(result.contains("5,000 bytes"))
        #expect(result.contains("50% smaller"))
    }

    @Test func formatStatusGroupsDigitsTheLocalesWay() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: 10000,
            sourceColorCount: 50000,
            colorsDisplay: "256",
            locale: Locale(identifier: "de_DE")
        )

        // Assert
        #expect(result.contains("50.000 colors"))
        #expect(result.contains("5.000 bytes"))
    }

    @Test func formatStatusShowsBiggerWhenQuantizedIsLarger() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 15000,
            sourceSize: 10000,
            sourceColorCount: 100,
            colorsDisplay: "256"
        )

        // Assert
        #expect(result.contains("50% bigger"))
    }

    @Test func formatStatusWithoutSourceColorCount() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: 10000,
            sourceColorCount: nil,
            colorsDisplay: "256"
        )

        // Assert
        #expect(result.contains("Original:"))
        #expect(result.contains("10,000 bytes"))
        #expect(result.contains("Quantized: …"))
    }

    @Test func formatStatusWithoutSourceSize() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: nil,
            sourceColorCount: nil,
            colorsDisplay: "256"
        )

        // Assert
        #expect(result.starts(with: "Quantized:"))
        #expect(result.contains("5,000 bytes"))
        #expect(!result.contains("smaller"))
        #expect(!result.contains("bigger"))
    }

    @Test func formatStatusIncludesQualityWhenAvailable() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: 10000,
            sourceColorCount: 100,
            colorsDisplay: "256",
            quality: 93
        )

        // Assert
        #expect(result.contains("quality: 93%"))
    }

    @Test func formatStatusOmitsQualityWhenNil() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 5000,
            sourceSize: 10000,
            sourceColorCount: 100,
            colorsDisplay: "256",
            quality: nil
        )

        // Assert
        #expect(!result.contains("quality"))
    }

    // MARK: - Quality mode display

    @Test func colorsDisplayStringInQualityModeShowsResultPaletteCount() async {
        // Arrange
        let model = await DocumentModel()
        await MainActor.run {
            model.quantizationMode = .quality
            model.resultStats = QuantizationStats(paletteCount: 152, quality: nil)
        }

        // Act
        let display = await model.colorsDisplayString

        // Assert
        #expect(display == "152")
    }

    @Test func colorsDisplayStringInQualityModeWithoutResultIsPlaceholder() async {
        // Arrange
        let model = await DocumentModel()
        await MainActor.run { model.quantizationMode = .quality }

        // Act
        let display = await model.colorsDisplayString

        // Assert
        #expect(display == "…")
    }

    @Test func formatStatusWith24BitColors() {
        // Act
        let result = DocumentModel.formatStatus(
            quantizedSize: 8000,
            sourceSize: 10000,
            sourceColorCount: 1000,
            colorsDisplay: "24-bit"
        )

        // Assert
        #expect(result.contains("24-bit colors"))
    }
}
