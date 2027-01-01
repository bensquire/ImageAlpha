import CoreGraphics
import Foundation
import IOSurface
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import ImageAlpha

/// Decoded PNG as straight-alpha RGBA bytes, for round-trip assertions.
struct DecodedImage {
    let width: Int
    let height: Int
    let rgba: [UInt8]

    /// Only exact for pixels whose alpha is 0 or 255 (premultiplication is
    /// identity there); semi-transparent pixels come back premultiplied.
    init?(pngData: Data) {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        width = image.width
        height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        rgba = pixels
    }
}

/// Builds a straight-alpha RGBA CGImage from raw bytes.
func makeTestCGImage(
    width: Int, height: Int, rgba: [UInt8], space: CGColorSpace = CGColorSpaceCreateDeviceRGB()
) throws -> CGImage {
    let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
    return try #require(
        CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
}

/// Stands in for a preview, where only which surface it is matters.
func makeSurface() throws -> IOSurface {
    try #require(IOSurface(properties: [.width: 1, .height: 1, .bytesPerElement: 4]))
}

/// The surface's pixels as premultiplied RGBA; it stores BGRA.
func premultipliedRGBA(_ surface: IOSurface) -> [UInt8] {
    surface.lock(options: .readOnly, seed: nil)
    defer { surface.unlock(options: .readOnly, seed: nil) }
    let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
    return (0..<surface.height).flatMap { y in
        (0..<surface.width).flatMap { x -> [UInt8] in
            let i = y * surface.bytesPerRow + x * 4
            return [bytes[i + 2], bytes[i + 1], bytes[i], bytes[i + 3]]
        }
    }
}

/// A width×height gradient with far more unique colors than any palette
/// (channel values wrap round every 64 pixels).
func makeGradientImage(width: Int, height: Int) throws -> CGImage {
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            rgba[i] = UInt8(x * 4 % 256)
            rgba[i + 1] = UInt8(y * 4 % 256)
            rgba[i + 2] = UInt8((x + y) * 2 % 256)
            rgba[i + 3] = 255
        }
    }
    return try makeTestCGImage(width: width, height: height, rgba: rgba)
}

func uniqueColors(in rgba: [UInt8]) -> Set<[UInt8]> {
    var unique = Set<[UInt8]>()
    for i in stride(from: 0, to: rgba.count, by: 4) {
        unique.insert(Array(rgba[i..<(i + 4)]))
    }
    return unique
}

/// Pseudo-random numbers that are the same on every run.
struct SeededNoise {
    var seed: UInt64 = 42

    /// The top 31 bits; a generator this simple has poor low ones.
    mutating func next() -> UInt64 {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return seed >> 33
    }
}

/// Opaque noise, which hardly compresses.
func makeNoiseImage(width: Int, height: Int) throws -> CGImage {
    var noise = SeededNoise()
    let rgba = (0..<(width * height)).flatMap { _ -> [UInt8] in
        let bits = noise.next()
        return [UInt8(bits & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8((bits >> 16) & 0xFF), 255]
    }
    return try makeTestCGImage(width: width, height: height, rgba: rgba)
}

/// Encodes with ImageIO in the given format.
func encodeWithImageIO(_ image: CGImage, as type: UTType) throws -> Data {
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    try #require(CGImageDestinationFinalize(dest))
    return data as Data
}

/// Encodes via ImageIO (truecolor PNG) — the size baseline indexed output must beat.
func encodeTruecolorPNG(_ image: CGImage) throws -> Data {
    try encodeWithImageIO(image, as: .png)
}

/// A fresh, empty temporary directory.
func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Writes `contents` to a fresh file in its own temporary directory.
func writeTemporaryFile(named name: String, contents: Data) throws -> URL {
    let url = try makeTemporaryDirectory().appendingPathComponent(name)
    try contents.write(to: url)
    return url
}

/// Writes `image` as a truecolor PNG in its own temporary directory.
func writePNG(_ image: CGImage, named name: String) throws -> URL {
    try writeTemporaryFile(named: name, contents: encodeTruecolorPNG(image))
}

/// A 64×64 gradient, about 4,000 colours, written as a PNG file.
func writeGradientPNG(named name: String) throws -> URL {
    try writePNG(makeGradientImage(width: 64, height: 64), named: name)
}

/// A small white image, written as a PNG file.
func writeTestPNG(named name: String) throws -> URL {
    let pixels = [UInt8](repeating: 255, count: 4 * 4 * 4)
    return try writePNG(makeTestCGImage(width: 4, height: 4, rgba: pixels), named: name)
}

struct IndexedPNGEncoderTests {

    typealias Entry = IndexedPNGEncoder.PaletteEntry

    // MARK: - Helpers

    private func decodeRGBA(_ pngData: Data) throws -> DecodedImage {
        try #require(DecodedImage(pngData: pngData))
    }

    /// PNG IHDR layout: byte 24 is bit depth, byte 25 is color type.
    private func ihdrBitDepth(_ png: Data) -> UInt8 { png[24] }
    private func ihdrColorType(_ png: Data) -> UInt8 { png[25] }

    private func containsChunk(_ png: Data, _ type: String) -> Bool {
        png.range(of: Data(type.utf8)) != nil
    }

    // MARK: - Compression in pieces

    /// Noise can't be compressed and is stored as it is, which ends a piece by
    /// another route than compressed data does. With hundreds of pieces, they end
    /// at every bit of a byte. libz reads strictly: it wants one stream with the
    /// right checksum and nothing missing.
    @Test(
        arguments: [1, 999, 1_000, 1_001, 300_000],
        [IndexedPNGEncoder.CompressionEffort.fast, .maximum])
    func piecesJoinIntoOneStream(count: Int, effort: IndexedPNGEncoder.CompressionEffort) throws {
        // Arrange: 10 KB of noise, then 10 KB of a pattern, and so on
        var noise = SeededNoise()
        let source = (0..<count).map { (i: Int) -> UInt8 in
            let random = UInt8(noise.next() & 0xFF)
            return i / 10_000 % 2 == 0 ? random : UInt8(i * i % 7)
        }

        // Act
        let compressed = try #require(
            IndexedPNGEncoder.zlibCompress(source, effort: effort, pieceSize: 1_000))

        // Assert
        var length = uLongf(count)
        var inflated = [UInt8](repeating: 0, count: count)
        let status = uncompress(&inflated, &length, [UInt8](compressed), uLong(compressed.count))
        #expect(status == Z_OK, "libz says \(status)")
        #expect(Int(length) == count)
        #expect(inflated == source)
    }

    @Test func anImageOfSeveralPiecesDecodes() throws {
        // Arrange: with its filter byte a row is 256 bytes, so 2,049 rows are one
        // over the 512 KB of a piece
        let width = 255
        let height = 2_049
        let palette = (0..<256).map { Entry(red: UInt8($0), green: UInt8(255 - $0), blue: 7, alpha: 255) }
        let pixels = (0..<(width * height)).map { (i: Int) -> UInt8 in
            UInt8(truncatingIfNeeded: i * 7 + i / width * 31)
        }

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: width, height: height, palette: palette, pixels: pixels))

        // Assert
        let decoded = try decodeRGBA(png)
        #expect(stride(from: 0, to: decoded.rgba.count, by: 4).map { decoded.rgba[$0] } == pixels)
    }

    // MARK: - Size on the page

    @Test func densityReadsBackAsItWasGiven() throws {
        // Arrange: 144 dpi, as a Retina screenshot has
        let density = IndexedPNGEncoder.PixelDensity(pixelsPerMeterX: 5669, pixelsPerMeterY: 5669)
        let palette = [Entry(red: 0, green: 0, blue: 0, alpha: 255)]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: 1, height: 1, palette: palette, pixels: [0], density: density))

        // Assert
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = try #require(properties?[kCGImagePropertyDPIWidth] as? Double)
        #expect(abs(dpi - 144) < 0.1)
    }

    @Test func omitsPHYsWithoutADensity() throws {
        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(
                width: 1, height: 1, palette: [Entry(red: 0, green: 0, blue: 0, alpha: 255)], pixels: [0]))

        // Assert
        #expect(!containsChunk(png, "pHYs"))
    }

    // MARK: - Compression effort

    @Test func maximumEffortDecodesIdenticallyAndIsNoLarger() throws {
        // Arrange: varied indices so the deflate streams are non-trivial
        let width = 64, height = 64
        var palette: [Entry] = []
        for i in 0..<64 {
            palette.append(Entry(red: UInt8(i * 4), green: UInt8(255 - i * 2), blue: UInt8(i), alpha: 255))
        }
        var pixels = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            pixels[i] = UInt8((i * 7 + i / width) % 64)
        }

        // Act
        let fast = try #require(
            IndexedPNGEncoder.encode(
                width: width, height: height, palette: palette, pixels: pixels, effort: .fast
            ))
        let maximum = try #require(
            IndexedPNGEncoder.encode(
                width: width, height: height, palette: palette, pixels: pixels, effort: .maximum
            ))

        // Assert: same pixels out of both, smaller-or-equal file from maximum
        let fastDecoded = try decodeRGBA(fast)
        let maxDecoded = try decodeRGBA(maximum)
        #expect(fastDecoded.rgba == maxDecoded.rgba)
        #expect(maximum.count <= fast.count)
    }

    // MARK: - Bit depth selection

    @Test(arguments: [(2, 1), (3, 2), (16, 4), (17, 8), (256, 8)])
    func bitDepthIsTheSmallestThatIndexesThePalette(paletteCount: Int, expectedDepth: Int) {
        // Act
        let depth = IndexedPNGEncoder.bitDepth(forPaletteCount: paletteCount)

        // Assert
        #expect(depth == expectedDepth)
    }

    // MARK: - Header

    @Test func headerDeclaresIndexedColorAtTheSmallestBitDepth() throws {
        // Arrange
        let palette = [
            Entry(red: 255, green: 0, blue: 0, alpha: 255), Entry(red: 0, green: 255, blue: 0, alpha: 255),
        ]
        let pixels: [UInt8] = [0, 1, 1, 0]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: 2, height: 2, palette: palette, pixels: pixels))

        // Assert
        #expect(ihdrColorType(png) == 3)
        #expect(ihdrBitDepth(png) == 1)
    }

    // MARK: - Round trips

    @Test func roundTripsOpaquePixels() throws {
        // Arrange
        let palette = [
            Entry(red: 255, green: 0, blue: 0, alpha: 255),
            Entry(red: 0, green: 255, blue: 0, alpha: 255),
            Entry(red: 0, green: 0, blue: 255, alpha: 255),
            Entry(red: 17, green: 34, blue: 51, alpha: 255),
        ]
        let width = 5, height = 3
        let pixels: [UInt8] = (0..<(width * height)).map { UInt8($0 % 4) }

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: width, height: height, palette: palette, pixels: pixels))
        let decoded = try decodeRGBA(png)

        // Assert
        #expect(decoded.width == width)
        #expect(decoded.height == height)
        for i in 0..<(width * height) {
            let expected = palette[Int(pixels[i])]
            #expect(
                Array(decoded.rgba[(i * 4)..<(i * 4 + 4)]) == [
                    expected.red, expected.green, expected.blue, 255,
                ],
                "pixel \(i)")
        }
    }

    @Test func roundTripsFullyTransparentPixels() throws {
        // Arrange
        let palette = [
            Entry(red: 0, green: 0, blue: 0, alpha: 0),
            Entry(red: 200, green: 100, blue: 50, alpha: 255),
        ]
        let pixels: [UInt8] = [0, 1, 0, 1]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: 2, height: 2, palette: palette, pixels: pixels))
        let decoded = try decodeRGBA(png)

        // Assert
        #expect(decoded.rgba[3] == 0)  // pixel 0 alpha
        #expect(decoded.rgba[7] == 255)  // pixel 1 alpha
        #expect(decoded.rgba[4] == 200)
        #expect(decoded.rgba[5] == 100)
        #expect(decoded.rgba[6] == 50)
    }

    @Test func roundTripsNonByteAlignedRowWidths() throws {
        // Arrange: 3 pixels/row at 1-bit depth exercises row bit padding
        let palette = [
            Entry(red: 0, green: 0, blue: 0, alpha: 255),
            Entry(red: 255, green: 255, blue: 255, alpha: 255),
        ]
        let width = 3, height = 3
        let pixels: [UInt8] = [1, 0, 1, 0, 1, 0, 1, 1, 0]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: width, height: height, palette: palette, pixels: pixels))
        let decoded = try decodeRGBA(png)

        // Assert
        for i in 0..<(width * height) {
            let expected: UInt8 = pixels[i] == 1 ? 255 : 0
            #expect(decoded.rgba[i * 4] == expected, "pixel \(i)")
        }
    }

    @Test func roundTrips256ColorPalette() throws {
        // Arrange
        let palette = (0..<256).map {
            Entry(red: UInt8($0), green: UInt8(255 - $0), blue: UInt8($0 / 2), alpha: 255)
        }
        let width = 16, height = 16
        let pixels: [UInt8] = (0..<256).map { UInt8($0) }

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: width, height: height, palette: palette, pixels: pixels))
        let decoded = try decodeRGBA(png)

        // Assert
        for i in 0..<(width * height) {
            #expect(
                Array(decoded.rgba[(i * 4)..<(i * 4 + 3)]) == [
                    palette[i].red, palette[i].green, palette[i].blue,
                ],
                "pixel \(i), palette entry \(i)")
        }
    }

    // MARK: - tRNS chunk

    @Test func omitsTRNSChunkWhenPaletteFullyOpaque() throws {
        // Arrange
        let palette = [
            Entry(red: 1, green: 2, blue: 3, alpha: 255), Entry(red: 4, green: 5, blue: 6, alpha: 255),
        ]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: 2, height: 1, palette: palette, pixels: [0, 1]))

        // Assert
        #expect(!containsChunk(png, "tRNS"))
    }

    @Test func includesTRNSChunkWhenPaletteHasTransparency() throws {
        // Arrange
        let palette = [
            Entry(red: 1, green: 2, blue: 3, alpha: 0), Entry(red: 4, green: 5, blue: 6, alpha: 255),
        ]

        // Act
        let png = try #require(
            IndexedPNGEncoder.encode(width: 2, height: 1, palette: palette, pixels: [0, 1]))

        // Assert
        #expect(containsChunk(png, "tRNS"))
    }

    // MARK: - Size

    @Test func indexedOutputIsSmallerThanImageIORGBAEncoding() throws {
        // Arrange: pseudo-random 16-color 64x64 image (seeded, deterministic)
        var palette: [Entry] = []
        for i in 0..<16 {
            let red = UInt8(i * 16)
            let green = UInt8(i * 7 % 256)
            let blue = UInt8(i * 13 % 256)
            palette.append(Entry(red: red, green: green, blue: blue, alpha: 255))
        }
        let width = 64, height = 64
        var noise = SeededNoise()
        let pixels = (0..<(width * height)).map { _ in UInt8(noise.next() % 16) }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let entry = palette[Int(pixels[i])]
            rgba[i * 4] = entry.red
            rgba[i * 4 + 1] = entry.green
            rgba[i * 4 + 2] = entry.blue
            rgba[i * 4 + 3] = 255
        }
        let cgImage = try makeTestCGImage(width: width, height: height, rgba: rgba)
        let imageIOData = try encodeTruecolorPNG(cgImage)

        // Act
        let indexed = try #require(
            IndexedPNGEncoder.encode(width: width, height: height, palette: palette, pixels: pixels))

        // Assert
        #expect(indexed.count < imageIOData.count)
    }

    // MARK: - Invalid input

    @Test func returnsNilForEmptyPalette() {
        // Act
        let png = IndexedPNGEncoder.encode(width: 1, height: 1, palette: [], pixels: [0])

        // Assert
        #expect(png == nil)
    }

    @Test func returnsNilForMismatchedPixelCount() {
        // Arrange
        let palette = [Entry(red: 0, green: 0, blue: 0, alpha: 255)]

        // Act
        let png = IndexedPNGEncoder.encode(width: 2, height: 2, palette: palette, pixels: [0, 0, 0])

        // Assert
        #expect(png == nil)
    }

    @Test func returnsNilForOutOfRangePaletteIndex() {
        // Arrange
        let palette = [Entry(red: 0, green: 0, blue: 0, alpha: 255)]

        // Act
        let png = IndexedPNGEncoder.encode(width: 1, height: 1, palette: palette, pixels: [1])

        // Assert
        #expect(png == nil)
    }

    @Test func returnsNilForZeroDimensions() {
        // Arrange
        let palette = [Entry(red: 0, green: 0, blue: 0, alpha: 255)]

        // Act
        let png = IndexedPNGEncoder.encode(width: 0, height: 0, palette: palette, pixels: [])

        // Assert
        #expect(png == nil)
    }

    // MARK: - Checksums

    @Test func adler32MatchesKnownVector() {
        // Arrange: "Wikipedia" has a documented Adler-32 of 0x11E60398
        let bytes = [UInt8]("Wikipedia".utf8)

        // Act
        let checksum = IndexedPNGEncoder.adler32(bytes)

        // Assert
        #expect(checksum == 0x11E6_0398)
    }

    @Test func crc32MatchesKnownVector() {
        // Arrange: "123456789" has a documented CRC-32 of 0xCBF43926
        let data = Data("123456789".utf8)

        // Act
        let checksum = IndexedPNGEncoder.crc32(data)

        // Assert
        #expect(checksum == 0xCBF4_3926)
    }
}
