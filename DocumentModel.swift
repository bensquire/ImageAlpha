import AppKit
import IOSurface
import ImageIO
import Observation
import os

enum QuantizationMode: String, CaseIterable {
    /// User picks a fixed palette size.
    case colors
    /// User picks a quality target; the smallest palette that reaches it wins.
    case quality
}

/// What the last completed quantization actually produced.
struct QuantizationStats: Equatable {
    var paletteCount: Int
    /// libimagequant's 0–100 quality estimate; nil when it doesn't compute one.
    var quality: Int?
}

@MainActor
@Observable
class DocumentModel {
    var sourceImage: NSImage?
    var sourceCGImage: CGImage?
    // The quantization parameters. Changing one marks the document edited and
    // quantizes again, after a 50 ms pause so scrubbing a slider runs once.
    // Setting the value it already has does neither.
    var numberOfColors: Int = 256 { didSet { if numberOfColors != oldValue { parametersChanged() } } }
    var quantizationMode: QuantizationMode = .colors {
        didSet { if quantizationMode != oldValue { parametersChanged() } }
    }
    var targetQuality: Int = 80 { didSet { if targetQuality != oldValue { parametersChanged() } } }
    var dithering: Bool = Preferences.dithering {
        didSet { if dithering != oldValue { parametersChanged() } }
    }
    var speed: Int = Preferences.speed { didSet { if speed != oldValue { parametersChanged() } } }
    var showOriginal: Bool = false { didSet { if showOriginal { compareMode = false } } }
    /// The result, as the contents of a layer: the source itself in 24-bit.
    private(set) var quantizedPicture: AnyObject?
    var quantizedPNGData: Data?
    /// Roughly what the parameters will give, to show until `quantizedPicture` is
    /// theirs. Only for showing: saves, copies and drags wait for the result.
    private(set) var preview: IOSurface?
    var isShowingResult: Bool { preview == nil }
    /// What the canvas shows
    var picture: AnyObject? { preview ?? quantizedPicture }
    /// The result for other apps, made when it's asked for
    var quantizedImage: NSImage? {
        guard completedOptions != nil else { return sourceImage }
        return quantizedPNGData.flatMap(Quantizer.makeImage(fromPNG:)).map {
            NSImage(cgImage: $0, size: .zero)
        }
    }
    var compareMode: Bool = false { didSet { if compareMode { showOriginal = false } } }
    /// A quantization is running, or a save is waiting for its data.
    var isBusy: Bool { quantizationTask != nil || isPreparingSave }
    private var isPreparingSave = false
    var statusMessage: String = DocumentModel.gettingStarted
    var selectedBackground: BackgroundStyle = .checkerboard
    /// The file the image was read from: the open one, or a temporary copy of a
    /// promised one.
    var sourceURL: URL?
    var sourceColorCount: Int?
    /// Stats for the current result; nil until quantization completes or in
    /// 24-bit passthrough.
    var resultStats: QuantizationStats?

    /// Called when the user changes a quantization parameter while an image
    /// is loaded, so the owning document can mark itself edited.
    @ObservationIgnored var didChangeParameters: (() -> Void)?

    private static let logger = Logger(subsystem: "net.pornel.ImageAlpha", category: "DocumentModel")
    nonisolated static let gettingStarted = "To get started, drop a PNG image onto the area on the right."

    private let quantizer = Quantizer()
    private let previewRenderer = PreviewRenderer()
    /// Tests put their own in its place, to decide when it finishes.
    @ObservationIgnored lazy var drawPreview: (CGImage, QuantizationOptions) async -> IOSurface? = {
        [previewRenderer] in await previewRenderer.render($0, options: $1)
    }
    // Each is nil once its work is done. One that isn't cancelled is the
    // current one, since whatever replaces it cancels it. The first is the
    // 50 ms pause, readable so that tests can wait for it.
    @ObservationIgnored private(set) var parameterTask: Task<Void, Never>?
    private var quantizationTask: Task<Void, Never>?
    /// Draws one preview after another until it has caught up.
    @ObservationIgnored private(set) var previewTask: Task<Void, Never>?
    /// Why the current parameters have no result; nil when they have one.
    @ObservationIgnored private var failure: Error?
    /// Debounced background maximum-effort re-encode of the current result.
    /// Only for the size in the status line: saving calls finalPNGData() directly.
    @ObservationIgnored private var refinementTask: Task<Void, Never>?
    /// The file as it was opened. Kept through a save over it, so that 24-bit
    /// still gives back the original.
    @ObservationIgnored private var sourceFileData: Data?
    @ObservationIgnored private var sourceDensity: IndexedPNGEncoder.PixelDensity?
    /// Options that produced the current quantized output, so repeat requests
    /// with identical parameters are skipped.
    @ObservationIgnored private var completedOptions: QuantizationOptions?
    /// Most recent results keyed by their options, capped at two entries, so
    /// toggling between modes restores either side without re-quantizing.
    @ObservationIgnored private var recentResults: [RecentResult] = []
    /// Incremented on every load; async work captures the current value and
    /// discards its result if another image was loaded in the meantime.
    @ObservationIgnored private var loadGeneration = 0

    private struct RecentResult {
        var options: QuantizationOptions
        var result: QuantizationResult
        /// Under way, for a save to join rather than repeat.
        var maximumEncode: Task<Data?, Never>?
    }

    /// Whether a change is an edit is decided when it happens, not when the
    /// debounce ends, by which time a file being opened may have loaded its image.
    private func parametersChanged() {
        let isEdit = sourceImage != nil
        requestPreview()
        parameterTask?.cancel()
        parameterTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.parameterTask = nil
            if isEdit {
                self.didChangeParameters?()
            }
            self.requestQuantization()
        }
    }

    /// Throws, leaving the current image in place, when the file can't be
    /// read or isn't an image.
    func loadImage(from url: URL) throws {
        let data = try Data(contentsOf: url)
        // A nil rect means the image's own size (NSImage.h).
        guard let image = NSImage(data: data),
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }

        loadGeneration += 1
        sourceURL = url
        sourceImage = image
        sourceFileData = data
        sourceCGImage = cgImage
        sourceDensity = Self.pixelDensity(of: data)

        sourceColorCount = nil
        resultStats = nil
        completedOptions = nil
        recentResults.removeAll()
        endPreview()
        let generation = loadGeneration
        Task.detached { [weak self] in
            let count = Self.countUniqueColors(in: cgImage)
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.sourceColorCount = count
                self.updateStatus()
            }
        }

        requestPreview()
        requestQuantization()
    }

    /// How the current parameters translate into quantizer options; nil means
    /// 24-bit passthrough (no quantization). Owns all mode interpretation.
    var effectiveOptions: QuantizationOptions? {
        if quantizationMode == .colors && numberOfColors > 256 { return nil }
        return QuantizationOptions(
            numberOfColors: quantizationMode == .quality ? 256 : numberOfColors,
            dithering: dithering,
            speed: speed,
            qualityTarget: quantizationMode == .quality ? targetQuality : nil
        )
    }

    func requestQuantization() {
        guard let cgImage = sourceCGImage else { return }
        quantizationTask?.cancel()
        quantizationTask = nil
        failure = nil

        guard let options = effectiveOptions else {
            // 24-bit passthrough: show the original file as-is
            refinementTask?.cancel()
            quantizedPNGData = sourceFileData
            quantizedPicture = sourceCGImage
            resultStats = nil
            completedOptions = nil
            endPreview()
            updateStatus()
            return
        }

        // The current output already came from identical options — nothing to
        // do, and any in-flight refinement of it stays valid.
        if options == completedOptions && quantizedPNGData != nil {
            updateStatus()
            return
        }

        // Toggling modes revisits recently used options; restore that result.
        if let cached = recentResults.first(where: { $0.options == options }) {
            apply(cached)
            return
        }

        refinementTask?.cancel()
        quantizationTask = Task {
            do {
                let result = try await quantizer.quantize(
                    cgImage: cgImage, options: options, density: sourceDensity)

                guard !Task.isCancelled else { return }

                self.quantizationTask = nil
                self.apply(RecentResult(options: options, result: result))
            } catch {
                guard !Task.isCancelled else { return }
                self.quantizationTask = nil
                Self.logger.error(
                    "requestQuantization failed: \(error.localizedDescription, privacy: .public)")
                self.failure = error
                self.endPreview()
                self.updateStatus()
            }
        }
    }

    /// Shows the parameters as they change, without the pause the result waits
    /// for. Previews don't queue: when one is done, the next is of whatever the
    /// parameters have become.
    private func requestPreview() {
        if effectiveOptions == completedOptions { endPreview() }
        guard previewTask == nil else { return }
        previewTask = Task {
            var drawn: QuantizationOptions?
            while isWaitingForResult, let cgImage = sourceCGImage, let options = effectiveOptions,
                options != drawn, !recentResults.contains(where: { $0.options == options })
            {
                let surface = await drawPreview(cgImage, options)
                drawn = cgImage === sourceCGImage ? options : nil
                // The result may have got here first, or another image.
                guard let surface, drawn != nil, isWaitingForResult else { continue }
                preview = surface
                updateStatus()
            }
            previewTask = nil
            if !isWaitingForResult { endPreview() }
        }
    }

    /// The parameters ask for a palette that there's no result for yet.
    private var isWaitingForResult: Bool {
        effectiveOptions != nil && effectiveOptions != completedOptions && failure == nil
    }

    private func endPreview() {
        preview = nil
        Task { await previewRenderer.releasePixels() }
    }

    func updateDithering() {
        self.dithering = Preferences.dithering
    }

    func updateSpeed() {
        self.speed = Preferences.speed
    }

    /// Publishes a quantization result and records it for reuse. Results that
    /// still carry their bitmap get a debounced maximum-effort re-encode.
    private func apply(_ recent: RecentResult) {
        let result = recent.result
        quantizedPicture = result.picture
        quantizedPNGData = result.pngData
        resultStats = QuantizationStats(paletteCount: result.paletteCount, quality: result.quality)
        completedOptions = recent.options
        recentResults.removeAll { $0.options == recent.options }
        recentResults.insert(recent, at: 0)
        if recentResults.count > 2 {
            recentResults.removeLast()
        }
        // A result the user has moved on from leaves the newer preview up.
        if !isWaitingForResult { endPreview() }
        updateStatus()
        if result.bitmap != nil {
            refinementTask?.cancel()
            refinementTask = Task { [weak self] in
                // Let slider scrubbing settle before spending up to 0.7 s on deflate.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await self?.refineCurrentResult()
            }
        }
    }

    /// The current result, until its maximum-effort encode is in.
    private var unrefinedIndex: Int? {
        recentResults.firstIndex { $0.options == completedOptions && $0.result.bitmap != nil }
    }

    /// Re-encodes the current result with maximum-effort deflate off the main
    /// actor and publishes the smaller file; no-op once refined. The fast
    /// encode is an upper bound, so the shown size only ever improves.
    private func refineCurrentResult() async {
        guard let current = unrefinedIndex, let bitmap = recentResults[current].result.bitmap else { return }
        let encode =
            recentResults[current].maximumEncode
            ?? Task.detached(priority: .utility) { IndexedPNGEncoder.encode(bitmap, effort: .maximum) }
        recentResults[current].maximumEncode = encode
        let data = await encode.value

        // Found by its encode, not its options: after a Revert the same options
        // have another image's result.
        guard let index = recentResults.firstIndex(where: { $0.maximumEncode == encode }) else { return }
        recentResults[index].maximumEncode = nil
        recentResults[index].result.bitmap = nil
        // Maximum effort should never lose, but keep the smaller file if it does.
        guard let data, data.count < recentResults[index].result.pngData.count else { return }
        recentResults[index].result.pngData = data
        // The parameters may have moved on while encoding.
        if recentResults[index].options == completedOptions {
            quantizedPNGData = data
            updateStatus()
        }
    }

    /// The best encode of what the parameters now ask for. Saves call this, so
    /// the file never depends on background-task timing: it waits for a change
    /// still being quantized, skips the refinement debounce, and goes round
    /// again if the user changes something meanwhile. Throws when the
    /// parameters have no result, rather than hand over the previous one.
    func finalPNGData() async throws -> Data {
        isPreparingSave = true
        defer { isPreparingSave = false }
        var data = try await currentPNGData()
        while unrefinedIndex != nil {
            await refineCurrentResult()
            data = try await currentPNGData()
        }
        return data
    }

    /// The PNG for the parameters as they stand, once it's in. Not always the
    /// smallest encode, as `finalPNGData` is, but it doesn't wait for one.
    func currentPNGData() async throws -> Data {
        while parameterTask != nil || quantizationTask != nil {
            await parameterTask?.value
            await quantizationTask?.value
        }
        if let failure { throw failure }
        guard let quantizedPNGData else { throw CocoaError(.fileWriteUnknown) }
        return quantizedPNGData
    }

    private func updateStatus() {
        if let failure {
            statusMessage = "Error: \(failure.localizedDescription)"
            return
        }
        guard let quantizedPNGData else {
            statusMessage = sourceImage != nil ? "Processing…" : Self.gettingStarted
            return
        }

        statusMessage = Self.formatStatus(
            // Not known until the result is in; the last one's wouldn't be true
            // of what's on the screen.
            quantizedSize: isShowingResult ? quantizedPNGData.count : nil,
            sourceSize: sourceFileData?.count,
            sourceColorCount: sourceColorCount,
            // What the result has, which can be fewer than were asked for.
            colorsDisplay: resultStats.map { "\($0.paletteCount)" } ?? "24-bit",
            quality: resultStats?.quality
        )
    }

    /// Numbers follow `locale`, the user's own by default, rather than a
    /// fixed "," separator.
    nonisolated static func formatStatus(
        quantizedSize: Int?,
        sourceSize: Int?,
        sourceColorCount: Int?,
        colorsDisplay: String,
        quality: Int? = nil,
        locale: Locale = .current
    ) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }

        var originalParts: [String] = []
        if let count = sourceColorCount {
            let countString = number(count)
            originalParts.append("\(countString) colors")
        }
        if let sourceSize, sourceSize > 0 {
            let sizeString = number(sourceSize)
            originalParts.append("\(sizeString) bytes")
        }

        guard let quantizedSize, sourceColorCount != nil || originalParts.isEmpty else {
            return "Original: \(originalParts.joined(separator: ", ")). Quantized: …"
        }
        let quantizedSizeStr = number(quantizedSize)
        var quantizedParts: [String] = []
        if sourceColorCount != nil {
            quantizedParts.append("\(colorsDisplay) colors")
        }
        var bytesStr = "\(quantizedSizeStr) bytes"
        if let sourceSize, sourceSize > 0 {
            let pct = abs(quantizedSize - sourceSize) * 100 / sourceSize
            let label = quantizedSize <= sourceSize ? "smaller" : "bigger"
            bytesStr += " (\(pct)% \(label))"
        }
        quantizedParts.append(bytesStr)
        if let quality {
            quantizedParts.append("quality: \(quality)%")
        }

        let quantized = "Quantized: \(quantizedParts.joined(separator: ", "))."
        return originalParts.isEmpty
            ? quantized : "Original: \(originalParts.joined(separator: ", ")). \(quantized)"
    }

    /// The PNG's pHYs chunk; nil when it has none.
    private static func pixelDensity(of data: Data) -> IndexedPNGEncoder.PixelDensity? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
            let x = png[kCGImagePropertyPNGXPixelsPerMeter] as? UInt32,
            let y = png[kCGImagePropertyPNGYPixelsPerMeter] as? UInt32
        else { return nil }
        return IndexedPNGEncoder.PixelDensity(pixelsPerMeterX: x, pixelsPerMeterY: y)
    }

    /// Counts the pixels as the quantizer reads them. Premultiplied, as a
    /// CGContext would have them, 256 colours at alpha 8 came to 9.
    private nonisolated static func countUniqueColors(in cgImage: CGImage) -> Int? {
        let pixelCount = cgImage.width * cgImage.height
        let pixels = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: pixelCount)
        defer { pixels.deallocate() }
        guard let base = pixels.baseAddress, Quantizer.readStraightRGBA(cgImage, into: base) else {
            return nil
        }

        var unique = Set<UInt32>(minimumCapacity: min(pixelCount, 1 << 18))
        for pixel in pixels {
            // Fully transparent pixels look the same whatever colour they hide.
            let alpha = UInt32(bigEndian: pixel) & 0xFF
            unique.insert(alpha == 0 ? 0 : pixel)
        }
        return unique.count
    }

    // Number of colors ↔ bit depth slider (log2 scale)
    var bitDepthSliderValue: Double {
        get {
            if numberOfColors > 256 { return 9 }
            if numberOfColors <= 2 { return 1 }
            return log2(Double(numberOfColors))
        }
        set {
            let roundedValue = Int(newValue.rounded())
            if roundedValue > 8 {
                numberOfColors = 257
            } else if roundedValue <= 1 {
                numberOfColors = 2
            } else {
                numberOfColors = Int(pow(2.0, Double(roundedValue)).rounded())
            }
        }
    }

    var colorsDisplayString: String {
        if quantizationMode == .quality {
            if isShowingResult, let count = resultStats?.paletteCount { return "\(count)" }
            return "…"
        }
        if numberOfColors > 256 { return "24-bit" }
        return "\(numberOfColors)"
    }
}
