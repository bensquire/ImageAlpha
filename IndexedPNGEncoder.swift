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

    /// The raw value is libdeflate's level.
    enum CompressionEffort: Int32 {
        /// For a result as soon as it's in. On a 12 MP photo, 23 ms for 4.38 MB;
        /// the system's libz took 49 ms at level 5, for 4.47.
        case fast = 6
        /// For the file that actually gets saved: 4.04 MB in 0.2 s, where libz's
        /// best was 4.34 in 0.16. Levels 10 and 11 are quicker, but lose to libz
        /// on gradients: 81 KB at level 10, where libz made 61 and this makes 60.
        case maximum = 12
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

    /// A zlib stream, as PNG's IDAT requires, deflated in pieces across the
    /// cores: 0.2 s on a 12 MP photo rather than 1.5. Matches don't reach back
    /// across a seam, which costs 0.5 % at this size. The size is fixed, so that
    /// a file doesn't depend on how many cores made it.
    static func zlibCompress(
        _ source: [UInt8], effort: CompressionEffort, pieceSize: Int = 512 << 10
    ) -> Data? {
        guard !source.isEmpty else { return nil }
        let pieceCount = (source.count + pieceSize - 1) / pieceSize
        var pieces = [[UInt8]?](repeating: nil, count: pieceCount)
        source.withUnsafeBufferPointer { bytes in
            pieces.withUnsafeMutableBufferPointer { pieces in
                // Each iteration writes only its own element.
                DispatchQueue.concurrentPerform(iterations: pieceCount) { index in
                    let start = index * pieceSize
                    let piece = bytes[start..<min(start + pieceSize, bytes.count)]
                    pieces[index] = deflate(
                        UnsafeBufferPointer(rebasing: piece), isLast: index == pieceCount - 1, effort: effort)
                }
            }
        }

        var out = Data([0x78, 0x9C])
        for piece in pieces {
            guard let piece else { return nil }
            out.append(contentsOf: piece)
        }
        out.appendBigEndian(adler32(source))
        return out
    }

    /// One piece of raw deflate. Unless it's the last it ends on a byte
    /// boundary with the stream still open, so that the next can be appended.
    private static func deflate(
        _ piece: UnsafeBufferPointer<UInt8>, isLast: Bool, effort: CompressionEffort
    ) -> [UInt8]? {
        guard let compressor = libdeflate_alloc_compressor(effort.rawValue) else { return nil }
        defer { libdeflate_free_compressor(compressor) }
        let bound =
            libdeflate_deflate_compress_bound(compressor, piece.count) + Int(LIBDEFLATE_PIECE_END_NBYTES)
        let compress = isLast ? libdeflate_deflate_compress : libdeflate_deflate_compress_piece
        let out = [UInt8](unsafeUninitializedCapacity: bound) { buffer, count in
            count = compress(compressor, piece.baseAddress, piece.count, buffer.baseAddress, bound)
        }
        return out.isEmpty ? nil : out
    }

    // Checksums come from the system's libz; these wrappers only adapt Swift
    // types to the C signatures.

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
