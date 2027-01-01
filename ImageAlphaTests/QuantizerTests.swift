import AppKit
import CoreGraphics
import IOSurface
import ImageIO
import Testing

@testable import ImageAlpha

/// End-to-end tests: source pixels → libimagequant → indexed PNG → decode.
struct QuantizerTests {

    // MARK: - Helpers

    /// A width×height image cycling through the given opaque RGB colors.
    private func makeImage(width: Int, height: Int, colors: [[UInt8]]) throws -> CGImage {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let color = colors[i % colors.count]
            rgba[i * 4] = color[0]
            rgba[i * 4 + 1] = color[1]
            rgba[i * 4 + 2] = color[2]
            rgba[i * 4 + 3] = color.count > 3 ? color[3] : 255
        }
        return try makeTestCGImage(width: width, height: height, rgba: rgba)
    }

    private func decodeRGBA(_ pngData: Data) throws -> DecodedImage {
        try #require(DecodedImage(pngData: pngData))
    }

    // MARK: - Output format

    @Test func producesIndexedColorTypePNG() async throws {
        // Arrange
        let image = try makeImage(width: 32, height: 32, colors: [[255, 0, 0], [0, 255, 0], [0, 0, 255]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Assert: IHDR byte 25 is the color type; 3 means indexed
        #expect(result.pngData[25] == 3)
    }

    @Test func outputDecodesToOriginalDimensions() async throws {
        // Arrange
        let image = try makeImage(width: 40, height: 24, colors: [[10, 20, 30], [200, 100, 0]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())
        let decoded = try decodeRGBA(result.pngData)

        // Assert
        #expect(decoded.width == 40)
        #expect(decoded.height == 24)
    }

    // MARK: - Color reduction

    @Test func reducesManyColorsToRequestedMaximum() async throws {
        // Arrange: 64x64 gradient with far more than 16 unique colors
        let image = try makeGradientImage(width: 64, height: 64)
        let quantizer = Quantizer()
        let options = QuantizationOptions(numberOfColors: 16)

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: options)
        let decoded = try decodeRGBA(result.pngData)

        // Assert
        #expect(uniqueColors(in: decoded.rgba).count <= 16)
    }

    @Test func preservesSmallPaletteExactly() async throws {
        // Arrange: 4 distinct opaque colors, quantized to 256 (no reduction needed)
        let colors: [[UInt8]] = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0]]
        let image = try makeImage(width: 32, height: 32, colors: colors)
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())
        let decoded = try decodeRGBA(result.pngData)
        let unique = uniqueColors(in: decoded.rgba)

        // Assert
        #expect(unique.count <= 4)
        for color in colors {
            let expected = [color[0], color[1], color[2], UInt8(255)]
            let matched = unique.contains { zip($0, expected).allSatisfy { abs(Int($0) - Int($1)) <= 2 } }
            #expect(matched, "expected \(expected) in quantized palette")
        }
    }

    // MARK: - Transparency

    @Test func preservesFullyTransparentPixels() async throws {
        // Arrange: left half transparent, right half opaque red
        let width = 16, height = 16
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in (width / 2)..<width {
                let i = (y * width + x) * 4
                rgba[i] = 255
                rgba[i + 3] = 255
            }
        }
        let image = try makeTestCGImage(width: width, height: height, rgba: rgba)
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())
        let decoded = try decodeRGBA(result.pngData)

        // Assert
        for y in 0..<height {
            let transparentIdx = (y * width) * 4
            let opaqueIdx = (y * width + width - 1) * 4
            #expect(decoded.rgba[transparentIdx + 3] == 0, "row \(y) left should stay transparent")
            #expect(decoded.rgba[opaqueIdx + 3] == 255, "row \(y) right should stay opaque")
        }
    }

    @Test func preservesSemiTransparentAlphaApproximately() async throws {
        // Arrange: a single 50%-alpha color; decode comparison uses tolerance
        // because encoding round-trips through premultiplication.
        let image = try makeImage(width: 16, height: 16, colors: [[200, 80, 40, 128]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())
        let decoded = try decodeRGBA(result.pngData)

        // Assert: alpha survives; premultiplied RGB ≈ 200*128/255 etc.
        #expect(abs(Int(decoded.rgba[3]) - 128) <= 2)
        #expect(abs(Int(decoded.rgba[0]) - 100) <= 3)
        #expect(abs(Int(decoded.rgba[1]) - 40) <= 3)
        #expect(abs(Int(decoded.rgba[2]) - 20) <= 3)
    }

    @Test func keepsColorOfNearlyTransparentPixels() async throws {
        // Arrange: premultiplying on the way in turned (200, 100, 50) at
        // alpha 8 into (191, 96, 64); the palette must hold the original.
        let image = try makeImage(width: 16, height: 16, colors: [[200, 100, 50, 8], [0, 0, 255, 255]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Assert: read the palette itself, since decoding premultiplies again
        let palette = try #require(result.bitmap?.palette)
        let faint = try #require(palette.first { $0.alpha == 8 }, "no alpha-8 entry in \(palette)")
        #expect(faint == IndexedPNGEncoder.PaletteEntry(red: 200, green: 100, blue: 50, alpha: 8))
    }

    // MARK: - Color space

    @Test func convertsTaggedSourceToSRGB() async throws {
        // Arrange: sRGB (200, 100, 50) expressed in Display P3, so only a
        // conversion back to sRGB recovers it.
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let srgbColor = CGColor(srgbRed: 200 / 255, green: 100 / 255, blue: 50 / 255, alpha: 1)
        let p3Color = try #require(srgbColor.converted(to: p3, intent: .defaultIntent, options: nil))
        let p3Bytes = try #require(p3Color.components).prefix(3).map { UInt8(($0 * 255).rounded()) }
        let rgba = [UInt8]((0..<64).flatMap { _ in p3Bytes + [255] })
        let image = try makeTestCGImage(width: 8, height: 8, rgba: rgba, space: p3)
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Assert
        let entry = try #require(result.bitmap?.palette.first)
        #expect(
            abs(Int(entry.red) - 200) <= 2 && abs(Int(entry.green) - 100) <= 2
                && abs(Int(entry.blue) - 50) <= 2,
            "expected ≈(200, 100, 50), got \(entry)")
    }

    // MARK: - On the screen

    /// One colour at every alpha, a pixel of each
    private func makeEveryAlpha(width: Int, height: Int) -> IndexedBitmap {
        let palette = (0..<256).map {
            IndexedPNGEncoder.PaletteEntry(red: 200, green: 100, blue: 50, alpha: UInt8($0))
        }
        let pixels = (0..<(width * height)).map { UInt8($0 % 256) }
        return IndexedBitmap(width: width, height: height, palette: palette, pixels: pixels, density: nil)
    }

    @Test func thePictureHasTheSavedPixelsPremultiplied() throws {
        // Arrange: 5 pixels across, so a surface has padding after each row
        let bitmap = makeEveryAlpha(width: 5, height: 52)

        // Act
        let surface = try #require(Quantizer.makePicture(of: bitmap) as? IOSurface)

        // Assert
        let expected = bitmap.pixels.flatMap { alpha in
            [200, 100, 50, 255].map { UInt8((Double($0) * Double(alpha) / 255).rounded()) }
        }
        #expect(surface.bytesPerRow > 20)
        #expect(premultipliedRGBA(surface) == expected)
    }

    @Test func thePictureIsTaggedSRGB() throws {
        // Act
        let surface = try #require(
            Quantizer.makePicture(of: makeEveryAlpha(width: 4, height: 4)) as? IOSurface)

        // Assert
        let space = try #require(surface.attachment(forKey: kIOSurfaceColorSpace as String))
        #expect(CGColorSpace(propertyListPlist: space as CFPropertyList)?.name == CGColorSpace.sRGB)
    }

    @Test func aResultTooLargeForASurfaceStillHasAPicture() throws {
        // Arrange
        let width = IOSurfaceGetPropertyMaximum(kIOSurfaceWidth) + 1

        // Act
        let picture = try #require(Quantizer.makePicture(of: makeEveryAlpha(width: width, height: 1)))

        // Assert: the last of the first 256 is opaque, and its bytes are in BGRA order
        try #require(CFGetTypeID(picture) == CGImage.typeID)
        let image = unsafeDowncast(picture, to: CGImage.self)
        let bytes = try #require(image.dataProvider?.data as Data?)
        #expect(image.width == width)
        #expect(Array(bytes[1020..<1024]) == [50, 100, 200, 255])
    }

    @Test func theImageForOtherAppsKeepsFaintColors() throws {
        // Arrange
        let bitmap = makeEveryAlpha(width: 16, height: 16)
        let png = try #require(IndexedPNGEncoder.encode(bitmap))

        // Act
        let image = try #require(Quantizer.makeImage(fromPNG: png))

        // Assert: premultiplied, alpha 1 would have left nothing of 200, 100, 50
        let bytes = try #require(image.dataProvider?.data as Data?)
        #expect(Array(bytes[4..<8]) == [200, 100, 50, 1])
        #expect(image.alphaInfo == .last)
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
    }

    // MARK: - Options

    @Test func ditheringSpreadsTheErrorWithinTheSamePalette() async throws {
        // Arrange: a gradient at 2 colours, so plain remapping leaves bands
        // that dithering must break up
        let image = try makeGradientImage(width: 64, height: 64)
        let quantizer = Quantizer()

        // Act: the pair, with and without
        let plain = try await quantizer.quantize(
            cgImage: image, options: QuantizationOptions(numberOfColors: 2, dithering: false))
        let dithered = try await quantizer.quantize(
            cgImage: image, options: QuantizationOptions(numberOfColors: 2, dithering: true))

        // Assert
        let plainPixels = try decodeRGBA(plain.pngData).rgba
        let ditheredPixels = try decodeRGBA(dithered.pngData).rgba
        #expect(uniqueColors(in: ditheredPixels).count <= 2)
        #expect(ditheredPixels != plainPixels, "dithering put every pixel where plain remapping did")
    }

    // MARK: - Keeping the image between runs

    @Test func anImageUsedBeforeGivesTheSameResult() async throws {
        // Arrange: what each of these makes of the image on its own
        let image = try makeGradientImage(width: 300, height: 300)
        let runs = [
            QuantizationOptions(numberOfColors: 40, dithering: true),
            QuantizationOptions(numberOfColors: 7),
            QuantizationOptions(dithering: true, speed: 1),
            QuantizationOptions(qualityTarget: 60),
        ]
        var expected: [Data] = []
        for options in runs {
            expected.append(try await Quantizer().quantize(cgImage: image, options: options).pngData)
        }
        let quantizer = Quantizer()

        // Act
        var results: [Data] = []
        for options in runs {
            results.append(try await quantizer.quantize(cgImage: image, options: options).pngData)
        }

        // Assert
        #expect(results == expected)
    }

    @Test func anotherImageOfTheSameSizeGetsItsOwnResult() async throws {
        // Arrange
        let red = try makeImage(width: 20, height: 20, colors: [[255, 0, 0]])
        let blue = try makeImage(width: 20, height: 20, colors: [[0, 0, 255]])
        let quantizer = Quantizer()
        _ = try await quantizer.quantize(cgImage: red, options: QuantizationOptions())

        // Act
        let result = try await quantizer.quantize(cgImage: blue, options: QuantizationOptions())

        // Assert
        let pixels = try decodeRGBA(result.pngData).rgba
        #expect(Array(pixels.prefix(4)) == [0, 0, 255, 255])
    }

    @Test func letsGoOfTheImageWhenIdle() async throws {
        // Arrange
        let image = try makeImage(width: 20, height: 20, colors: [[255, 0, 0]])
        let quantizer = Quantizer(timeToKeepImage: .zero)
        _ = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Act
        await quantizer.imageRelease?.value

        // Assert
        #expect(await !quantizer.isKeepingImage, "the pixels are still in memory")
    }

    // MARK: - Cancellation

    @Test func aSupersededRunStopsPartWay() async throws {
        // Arrange: how long this takes when left alone, about 200 ms
        let image = try makeGradientImage(width: 1000, height: 1000)
        let options = QuantizationOptions(dithering: true, speed: 1)
        let quantizer = Quantizer()
        let clock = ContinuousClock()
        let wholeRun = try await clock.measure {
            _ = try await quantizer.quantize(cgImage: image, options: options)
        }

        // Act: cancel one part way through. On a busy machine it can be over
        // before the cancel, or slow to get its turn, so the quickest of a few.
        var quickest = wholeRun
        for _ in 0..<10 where quickest >= wholeRun / 2 {
            let start = clock.now
            let run = Task { try await quantizer.quantize(cgImage: image, options: options) }
            try await Task.sleep(for: .milliseconds(20))
            run.cancel()
            guard case .failure(let error) = await run.result else { continue }
            #expect(error is CancellationError)
            quickest = min(quickest, clock.now - start)
        }

        // Assert: it used to run to the end first, with the next run waiting
        #expect(quickest < wholeRun / 2, "took \(quickest) at best to stop, of \(wholeRun) in all")
    }

    // MARK: - Quality target & quality metric

    @Test func qualityTargetUsesFewerColorsThanMax() async throws {
        // Arrange: a gradient with far more than 256 unique colors; a low
        // quality target should let libimagequant settle on a small palette.
        let image = try makeGradientImage(width: 64, height: 64)
        let quantizer = Quantizer()
        let options = QuantizationOptions(numberOfColors: 256, qualityTarget: 10)

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: options)
        let decoded = try decodeRGBA(result.pngData)

        // Assert
        #expect(result.paletteCount < 256)
        #expect(uniqueColors(in: decoded.rgba).count <= result.paletteCount)
    }

    @Test func reportsPaletteCountMatchingSmallPalette() async throws {
        // Arrange: 3 distinct colors, so the palette can't need more than 3
        let image = try makeImage(width: 32, height: 32, colors: [[255, 0, 0], [0, 255, 0], [0, 0, 255]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Assert
        #expect((1...3).contains(result.paletteCount))
    }

    @Test func reportsQualityMetricInRange() async throws {
        // Arrange
        let image = try makeImage(width: 32, height: 32, colors: [[255, 0, 0], [0, 255, 0], [0, 0, 255]])
        let quantizer = Quantizer()

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: QuantizationOptions())

        // Assert: exact palette match should score at or near perfect
        let quality = try #require(result.quality)
        #expect((0...100).contains(quality))
        #expect(quality >= 90)
    }

    @Test func quantizedPNGIsSmallerThanTruecolorSource() async throws {
        // Arrange: noisy image so the RGBA source PNG doesn't compress trivially
        let image = try makeNoiseImage(width: 128, height: 128)
        let sourcePNG = try encodeTruecolorPNG(image)
        let quantizer = Quantizer()
        let options = QuantizationOptions(numberOfColors: 256)

        // Act
        let result = try await quantizer.quantize(cgImage: image, options: options)

        // Assert
        #expect(result.pngData.count < sourcePNG.count)
    }
}
