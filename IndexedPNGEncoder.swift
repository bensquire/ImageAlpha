import Foundation

/// Palette + per-pixel indices: everything IndexedPNGEncoder needs to produce
/// a PNG, independent of how the quantization was done.
struct IndexedBitmap {
    var width: Int
    var height: Int
    var palette: [IndexedPNGEncoder.PaletteEntry]
    var pixels: [UInt8]
    var density: IndexedPNGEncoder.PixelDensity?
}

/// Encodes palette-quantized pixels as a color-type-3 (indexed) PNG, including
/// PLTE/tRNS chunks and minimal 1/2/4/8 bit depth. Apple documents no way to
/// have ImageIO write a palette: its PNG properties have no palette or bit-depth
/// key (/documentation/imageio/png-image-properties), and an indexed
/// CGColorSpace's table has no alpha for tRNS. A truecolor file would discard
/// the size benefit of quantization.
enum IndexedPNGEncoder {

    struct PaletteEntry: Equatable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8
        var alpha: UInt8
    }

    /// The pHYs chunk: how large the image is meant to appear. Without it a
    /// 144 dpi screenshot opens at twice its size.
    struct PixelDensity: Equatable {
        var pixelsPerMeterX: UInt32
        var pixelsPerMeterY: UInt32
    }

    /// The raw value is zlib's level.
    enum CompressionEffort: Int32 {
        /// Used for interactive previews.
        case fast = 5
        /// A few percent smaller and up to ten times slower. Used for the
        /// file that actually gets saved.
        case maximum = 9
    }

    /// Convenience for callers that carry the encoder's input as one value.
    static func encode(_ bitmap: IndexedBitmap, effort: CompressionEffort = .fast) -> Data? {
        encode(
            width: bitmap.width, height: bitmap.height,
            palette: bitmap.palette, pixels: bitmap.pixels,
            density: bitmap.density, effort: effort
        )
    }

    /// Smallest PNG-legal bit depth (1, 2, 4 or 8) that can index the palette.
    static func bitDepth(forPaletteCount count: Int) -> Int {
        switch count {
        case ...2: return 1
        case ...4: return 2
        case ...16: return 4
        default: return 8
        }
    }

    /// `pixels` are palette indices, one byte per pixel, row-major.
    /// Returns nil for structurally invalid input or if compression fails.
    static func encode(
        width: Int, height: Int, palette: [PaletteEntry], pixels: [UInt8],
        density: PixelDensity? = nil, effort: CompressionEffort = .fast
    ) -> Data? {
        guard width > 0, height > 0,
            (1...256).contains(palette.count),
            pixels.count == width * height,
            !pixels.contains(where: { Int($0) >= palette.count })
        else {
            return nil
        }

        let depth = bitDepth(forPaletteCount: palette.count)
        let scanlines = packScanlines(pixels: pixels, width: width, height: height, bitDepth: depth)
        guard let idat = zlibCompress(scanlines, effort: effort) else { return nil }

        var ihdr = Data()
        ihdr.appendBigEndian(UInt32(width))
        ihdr.appendBigEndian(UInt32(height))
        ihdr.append(UInt8(depth))
        ihdr.append(3)  // color type: indexed
        ihdr.append(0)  // compression
        ihdr.append(0)  // filter
        ihdr.append(0)  // interlace

        var plte = Data(capacity: palette.count * 3)
        for entry in palette {
            plte.append(entry.red)
            plte.append(entry.green)
            plte.append(entry.blue)
        }

        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.append(chunk("IHDR", ihdr))
        if let density {
            var phys = Data()
            phys.appendBigEndian(density.pixelsPerMeterX)
            phys.appendBigEndian(density.pixelsPerMeterY)
            phys.append(1)  // unit: the metre
            png.append(chunk("pHYs", phys))
        }
        png.append(chunk("PLTE", plte))

        // tRNS holds palette alphas, truncated after the last non-opaque entry
        // and omitted entirely for fully opaque palettes.
        if let lastTransparent = palette.lastIndex(where: { $0.alpha < 255 }) {
            let trns = Data(palette[...lastTransparent].map(\.alpha))
            png.append(chunk("tRNS", trns))
        }

        png.append(chunk("IDAT", idat))
        png.append(chunk("IEND", Data()))
        return png
    }

    /// Prefixes each row with a None filter byte and packs indices big-endian
    /// (leftmost pixel in the most significant bits), rows padded to whole bytes.
    static func packScanlines(pixels: [UInt8], width: Int, height: Int, bitDepth: Int) -> [UInt8] {
        let pixelsPerByte = 8 / bitDepth
        let rowBytes = (width + pixelsPerByte - 1) / pixelsPerByte
        var out = [UInt8](repeating: 0, count: (rowBytes + 1) * height)

        out.withUnsafeMutableBufferPointer { dst in
            pixels.withUnsafeBufferPointer { src in
                // Empty only for a zero-row or zero-column image, whose scanlines
                // are the all-zero filter bytes `out` already holds.
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                for row in 0..<height {
                    var write = row * (rowBytes + 1)
                    dst[write] = 0  // filter: None
                    write += 1
                    if bitDepth == 8 {
                        UnsafeMutableRawPointer(dstBase + write)
                            .copyMemory(from: srcBase + row * width, byteCount: width)
                        continue
                    }
                    var byte: UInt8 = 0
                    var bitsUsed = 0
                    for col in 0..<width {
                        byte = (byte << bitDepth) | src[row * width + col]
                        bitsUsed += bitDepth
                        if bitsUsed == 8 {
                            dst[write] = byte
                            write += 1
                            byte = 0
                            bitsUsed = 0
                        }
                    }
                    if bitsUsed > 0 {
                        dst[write] = byte << (8 - bitsUsed)
                    }
                }
            }
        }
        return out
    }

    /// Fixed, so that a file doesn't depend on how many cores made it.
    private static let blockSize = 128 << 10

    /// A zlib stream, as PNG's IDAT requires, deflated in blocks across the
    /// cores. On a 12 MP image that took level 5 from 399 to 56 ms and level 9
    /// from 3,960 to 510 ms, for a size within 0.2 % of one unbroken stream's.
    static func zlibCompress(_ source: [UInt8], effort: CompressionEffort) -> Data? {
        guard !source.isEmpty else { return nil }
        let blockCount = (source.count + blockSize - 1) / blockSize
        var blocks = [Data?](repeating: nil, count: blockCount)
        source.withUnsafeBufferPointer { bytes in
            blocks.withUnsafeMutableBufferPointer { blocks in
                // Each iteration writes only its own element.
                DispatchQueue.concurrentPerform(iterations: blockCount) { index in
                    let start = index * blockSize
                    blocks[index] = deflateBlock(
                        start..<min(start + blockSize, bytes.count), of: bytes, effort: effort)
                }
            }
        }

        var out = Data([0x78, 0x9C])
        for block in blocks {
            guard let block else { return nil }
            out.append(block)
        }
        out.appendBigEndian(adler32(source))
        return out
    }

    /// One block of raw deflate. It starts with the 32 KB before it as its
    /// dictionary, so matches reach back across the seam, and unless it is the
    /// last it ends in a sync flush, on a byte boundary where the next can join.
    private static func deflateBlock(
        _ range: Range<Int>, of source: UnsafeBufferPointer<UInt8>, effort: CompressionEffort
    ) -> Data? {
        guard let base = source.baseAddress else { return nil }
        let isLast = range.upperBound == source.count
        var stream = z_stream()
        // One pointer throughout: libz keeps the stream's address and checks it.
        return withUnsafeMutablePointer(to: &stream) { stream in
            // Negative window bits: no zlib header, which belongs to the whole.
            guard
                deflateInit2_(
                    stream, effort.rawValue, Z_DEFLATED, -MAX_WBITS, MAX_MEM_LEVEL, Z_DEFAULT_STRATEGY,
                    ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { return nil }
            defer { deflateEnd(stream) }

            let windowLength = min(range.lowerBound, 1 << MAX_WBITS)
            if windowLength > 0 {
                let window = base + range.lowerBound - windowLength
                guard deflateSetDictionary(stream, window, uInt(windowLength)) == Z_OK else { return nil }
            }

            // deflateBound(_:_:) leaves out the flush's own few bytes.
            var out = Data(count: Int(deflateBound(stream, uLong(range.count))) + 16)
            let isComplete = out.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                stream.pointee.next_in = UnsafeMutablePointer(mutating: base + range.lowerBound)
                stream.pointee.avail_in = uInt(range.count)
                stream.pointee.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                stream.pointee.avail_out = uInt(buffer.count)
                let status = deflate(stream, isLast ? Z_FINISH : Z_SYNC_FLUSH)
                return status == (isLast ? Z_STREAM_END : Z_OK)
                    && stream.pointee.avail_in == 0 && stream.pointee.avail_out > 0
            }
            guard isComplete else { return nil }
            out.count = Int(stream.pointee.total_out)
            return out
        }
    }

    // Checksums come from libz too; these wrappers only adapt Swift types to
    // the C signatures.

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { buf in
            UInt32(ImageAlpha.adler32(1, buf.baseAddress, uInt(buf.count)))
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            UInt32(ImageAlpha.crc32(0, buf.bindMemory(to: UInt8.self).baseAddress, uInt(buf.count)))
        }
    }

    private static func chunk(_ type: String, _ payload: Data) -> Data {
        var out = Data()
        out.appendBigEndian(UInt32(payload.count))
        var typed = Data(type.utf8)
        typed.append(payload)
        out.append(typed)
        out.appendBigEndian(crc32(typed))
        return out
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
