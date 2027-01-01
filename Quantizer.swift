import Accelerate
import AppKit
import CoreGraphics

struct QuantizationOptions: Equatable {
    /// libimagequant's speed, 1 (slowest, best) to 10; Preferences falls back to this.
    static let defaultSpeed = 3

    var numberOfColors: Int = 256
    var dithering: Bool = false
    var speed: Int = Self.defaultSpeed
    /// 0–100 target; when set, libimagequant uses the fewest colors (up to
    /// `numberOfColors`) that still reach this quality.
    var qualityTarget: Int?
}

struct QuantizationResult {
    var image: NSImage
    var pngData: Data
    /// Input for re-encoding pngData without quantizing again; cleared (to
    /// free the pixel buffer) once the maximum-effort encode has run.
    var bitmap: IndexedBitmap?
    var paletteCount: Int
    /// libimagequant's 0–100 estimate of how well the palette matches the
    /// source; nil when the library doesn't compute it (high speed settings).
    var quality: Int?
}

enum QuantizationError: Error, LocalizedError {
    case failedToCreateAttr
    case failedToCreateImage
    case failedToQuantize(liq_error)
    case failedToRemap(liq_error)
    case failedToGetPixelData
    case failedToCreatePNG

    var errorDescription: String? {
        switch self {
        case .failedToCreateAttr: return "Failed to create quantization attributes"
        case .failedToCreateImage: return "Failed to create quantization image"
        case .failedToQuantize(let e): return "Quantization failed (\(e.rawValue))"
        case .failedToRemap(let e): return "Remapping failed (\(e.rawValue))"
        case .failedToGetPixelData: return "Failed to get pixel data from image"
        case .failedToCreatePNG: return "Failed to create PNG data"
        }
    }
}

/// An image in the form libimagequant reads. The library keeps what it has worked out about one,
/// like how many pixels have each colour, for the next palette.
private final class LibraryImage {
    /// Also keeps the image alive, so that no other can turn up at its address
    let source: CGImage
    let handle: OpaquePointer
    private let pixels: UnsafeMutableRawPointer

    init(_ source: CGImage, attributes: OpaquePointer) throws {
        // Owned here, not by a context, because libimagequant keeps pointing at these bytes.
        let pixels = UnsafeMutableRawPointer.allocate(
            byteCount: source.width * source.height * 4, alignment: 16)
        guard Quantizer.readStraightRGBA(source, into: pixels) else {
            pixels.deallocate()
            throw QuantizationError.failedToGetPixelData
        }
        guard
            let handle = liq_image_create_rgba(
                attributes, pixels, Int32(source.width), Int32(source.height), 0)
        else {
            pixels.deallocate()
            throw QuantizationError.failedToCreateImage
        }
        self.source = source
        self.handle = handle
        self.pixels = pixels
    }

    deinit {
        liq_image_destroy(handle)
        pixels.deallocate()
    }
}

actor Quantizer {

    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)

    /// The last image quantized, for when only the options change
    private var image: LibraryImage?
    private let timeToKeepImage: Duration
    /// Readable so that tests can wait for it
    private(set) var imageRelease: Task<Void, Never>?
    var isKeepingImage: Bool { image != nil }

    init(timeToKeepImage: Duration = .seconds(10)) {
        self.timeToKeepImage = timeToKeepImage
    }

    /// `density` passes through to the PNG, since a CGImage doesn't carry it.
    func quantize(
        cgImage: CGImage, options: QuantizationOptions, density: IndexedPNGEncoder.PixelDensity? = nil
    ) throws -> QuantizationResult {
        // Slider scrubbing queues multiple requests on this actor; skip any
        // whose task was already cancelled by a newer request.
        try Task.checkCancellation()

        let width = cgImage.width
        let height = cgImage.height
        let pixelCount = width * height

        let attr = try Self.makeAttributes(for: options)
        defer { liq_attr_destroy(attr) }

        let liqImage = try libraryImage(for: cgImage, attributes: attr).handle
        defer { releaseImageWhenIdle() }

        let result = try Self.choosePalette(for: liqImage, attributes: attr)
        defer { liq_result_destroy(result) }

        liq_set_dithering_level(result, options.dithering ? 1.0 : 0.0)
        liq_result_set_progress_callback(result, Self.continueUnlessCancelled, nil)

        let remapped = UnsafeMutablePointer<UInt8>.allocate(capacity: pixelCount)
        defer { remapped.deallocate() }

        let remapErr = liq_write_remapped_image(result, liqImage, remapped, pixelCount)
        if remapErr == LIQ_ABORTED { throw CancellationError() }
        guard remapErr == LIQ_OK else {
            throw QuantizationError.failedToRemap(remapErr)
        }

        let paletteEntries = try Self.paletteEntries(of: result)
        let indices = [UInt8](UnsafeBufferPointer(start: remapped, count: pixelCount))
        let bitmap = IndexedBitmap(
            width: width, height: height, palette: paletteEntries, pixels: indices, density: density)

        try Task.checkCancellation()
        // Encode a real indexed PNG (PLTE + tRNS) by hand; see IndexedPNGEncoder
        // for why ImageIO isn't used.
        guard let pngData = IndexedPNGEncoder.encode(bitmap) else {
            throw QuantizationError.failedToCreatePNG
        }

        guard
            let nsImage = Self.makeDisplayImage(
                palette: paletteEntries, indices: indices, width: width, height: height
            )
        else {
            throw QuantizationError.failedToCreatePNG
        }

        let measuredQuality = liq_get_quantization_quality(result)
        return QuantizationResult(
            image: nsImage,
            pngData: pngData,
            bitmap: bitmap,
            paletteCount: paletteEntries.count,
            quality: measuredQuality >= 0 ? Int(measuredQuality) : nil
        )
    }

    private func libraryImage(for source: CGImage, attributes: OpaquePointer) throws -> LibraryImage {
        if let image, image.source === source { return image }
        image = nil
        let new = try LibraryImage(source, attributes: attributes)
        image = new
        return new
    }

    /// Changes come one after another while someone tries settings out, and then not for a while.
    private func releaseImageWhenIdle() {
        imageRelease?.cancel()
        imageRelease = Task { [weak self, timeToKeepImage] in
            try? await Task.sleep(for: timeToKeepImage)
            guard !Task.isCancelled else { return }
            await self?.releaseImage()
        }
    }

    private func releaseImage() {
        image = nil
    }

    /// The palette alone, for pixels in the layout `readStraightRGBA` gives.
    static func makePalette(
        for sample: [UInt32], options: QuantizationOptions
    ) throws -> [IndexedPNGEncoder.PaletteEntry] {
        let attr = try makeAttributes(for: options)
        defer { liq_attr_destroy(attr) }
        return try sample.withUnsafeBufferPointer { pixels in
            guard let base = pixels.baseAddress,
                let image = liq_image_create_rgba(attr, base, Int32(pixels.count), 1, 0)
            else { throw QuantizationError.failedToCreateImage }
            defer { liq_image_destroy(image) }
            let result = try choosePalette(for: image, attributes: attr)
            defer { liq_result_destroy(result) }
            return try paletteEntries(of: result)
        }
    }

    /// For the caller to destroy, like what `choosePalette` returns.
    private static func makeAttributes(for options: QuantizationOptions) throws -> OpaquePointer {
        guard let attr = liq_attr_create() else {
            throw QuantizationError.failedToCreateAttr
        }
        liq_attr_set_progress_callback(attr, continueUnlessCancelled, nil)
        liq_set_max_colors(attr, Int32(min(options.numberOfColors, 256)))
        liq_set_speed(attr, Int32(options.speed))
        if let target = options.qualityTarget {
            // Min 0 so quantization never fails outright; max is the target.
            liq_set_quality(attr, 0, Int32(max(0, min(target, 100))))
        }
        return attr
    }

    private static func choosePalette(
        for image: OpaquePointer, attributes: OpaquePointer
    ) throws -> OpaquePointer {
        var result: OpaquePointer?
        let error = liq_image_quantize(image, attributes, &result)
        if error == LIQ_ABORTED { throw CancellationError() }
        guard error == LIQ_OK, let result else {
            throw QuantizationError.failedToQuantize(error)
        }
        return result
    }

    private static func paletteEntries(of result: OpaquePointer) throws -> [IndexedPNGEncoder.PaletteEntry] {
        guard let palettePtr = liq_get_palette(result) else {
            throw QuantizationError.failedToQuantize(LIQ_OK)
        }
        let palette = palettePtr.pointee
        return withUnsafePointer(to: palette.entries) { entriesPtr in
            entriesPtr.withMemoryRebound(to: liq_color.self, capacity: 256) { colors in
                (0..<Int(palette.count)).map { i in
                    IndexedPNGEncoder.PaletteEntry(
                        red: colors[i].r, green: colors[i].g, blue: colors[i].b, alpha: colors[i].a)
                }
            }
        }
    }

    /// Writes the image into `destination` as straight-alpha sRGB RGBA, rows
    /// packed at width × 4 bytes, the layout libimagequant reads. vImage
    /// converts directly; a CGBitmapContext premultiplies, and undoing that
    /// loses the colour of nearly transparent pixels.
    /// /documentation/accelerate/vimagebuffer_initwithcgimage(_:_:_:_:_:)
    /// sRGB, not device RGB, which is "not recommended when color preservation
    /// is important". /documentation/coregraphics/cgcolorspacecreatedevicergb()
    static func readStraightRGBA(_ cgImage: CGImage, into destination: UnsafeMutableRawPointer)
        -> Bool
    {
        guard let srgb,
            var format = vImage_CGImageFormat(
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                colorSpace: srgb,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            )
        else {
            return false
        }
        var buffer = vImage_Buffer(
            data: destination,
            height: vImagePixelCount(cgImage.height),
            width: vImagePixelCount(cgImage.width),
            rowBytes: cgImage.width * 4
        )
        // kvImageNoAllocate: fill the caller's packed buffer rather than one
        // vImage sizes, whose rows may be padded. /documentation/accelerate/kvimagenoallocate
        return vImageBuffer_InitWithCGImage(&buffer, &format, nil, cgImage, vImage_Flags(kvImageNoAllocate))
            == kvImageNoError
    }

    /// libimagequant asks this as it works, and stops at 0. Without it a
    /// superseded run at speed 1 kept the next one waiting 1.5 s on a 12 MP image.
    private static let continueUnlessCancelled: @convention(c) (Float, UnsafeMutableRawPointer?) -> Int32 = {
        _, _ in Task.isCancelled ? 0 : 1
    }

    /// Expands palette + indices into an RGBA CGImage for on-screen display.
    private static func makeDisplayImage(
        palette: [IndexedPNGEncoder.PaletteEntry],
        indices: [UInt8],
        width: Int,
        height: Int
    ) -> NSImage? {
        // Each colour as the four bytes of a pixel. vImage looks up floats, and "It is okay to use
        // this to convert Planar8 data to other 32 bit types as well" (vImage's Transform.h).
        var colors = [Float](repeating: 0, count: 256)
        for (index, color) in palette.enumerated() {
            colors[index] = withUnsafeBytes(of: (color.red, color.green, color.blue, color.alpha)) {
                $0.loadUnaligned(as: Float.self)
            }
        }
        var outputPixels = Data(count: indices.count * 4)
        let error = indices.withUnsafeBytes { (indices: UnsafeRawBufferPointer) in
            outputPixels.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
                let (height, columns) = (vImagePixelCount(height), vImagePixelCount(width))
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: indices.baseAddress),
                    height: height, width: columns, rowBytes: width)
                var destination = vImage_Buffer(
                    data: pixels.baseAddress, height: height, width: columns, rowBytes: width * 4)
                return vImageLookupTable_Planar8toPlanarF(
                    &source, &destination, colors, vImage_Flags(kvImageNoFlags))
            }
        }

        // sRGB, like the palette it shows, so the screen matches the saved file.
        guard error == kvImageNoError, let srgb,
            let dataProvider = CGDataProvider(data: outputPixels as CFData),
            let outputCGImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: dataProvider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            return nil
        }

        return NSImage(cgImage: outputCGImage, size: NSSize(width: width, height: height))
    }
}
