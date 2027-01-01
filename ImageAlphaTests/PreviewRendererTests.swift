import CoreGraphics
import IOSurface
import Metal
import Testing

@testable import ImageAlpha

/// Without a GPU there are no previews, and the app shows only results.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct PreviewRendererTests {

    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)

    /// The surface's pixels as premultiplied RGBA; it stores BGRA.
    private func premultipliedRGBA(_ surface: IOSurface) -> [UInt8] {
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

    @Test func fewColorsAreDrawnExactly() async throws {
        // Arrange: no two pixels alike, so a flip or swapped channels would show
        let rgba: [UInt8] = [
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255,
            255, 255, 255, 255, 200, 100, 40, 255, 255, 255, 255, 0,
        ]
        let image = try makeTestCGImage(width: 3, height: 2, rgba: rgba, space: #require(srgb))

        // Act
        let surface = try #require(await PreviewRenderer().render(image, options: QuantizationOptions()))

        // Assert: the last is transparent, so premultiplied it's all zeros
        #expect(premultipliedRGBA(surface) == Array(rgba.dropLast(4)) + [0, 0, 0, 0])
    }

    @Test(arguments: [false, true])
    func everyPixelIsAPaletteColor(dithering: Bool) async throws {
        // Arrange: one colour at every alpha; CIPalettize, which passes alpha
        // through, would draw all 256
        let rgba: [UInt8] = (0..<256).flatMap { [200, 100, 50, UInt8($0)] as [UInt8] }
        let image = try makeTestCGImage(width: 16, height: 16, rgba: rgba, space: #require(srgb))
        let options = QuantizationOptions(numberOfColors: 8, dithering: dithering)

        // Act
        let surface = try #require(await PreviewRenderer().render(image, options: options))

        // Assert
        let colors = uniqueColors(in: premultipliedRGBA(surface))
        #expect((2...8).contains(colors.count), "drew \(colors.count) colours")
    }

    @Test func ditheringShows() async throws {
        // Arrange
        let image = try makeGradientImage(width: 64, height: 64)
        let renderer = PreviewRenderer()

        // Act
        let plain = try #require(
            await renderer.render(image, options: QuantizationOptions(numberOfColors: 8)))
        let dithered = try #require(
            await renderer.render(image, options: QuantizationOptions(numberOfColors: 8, dithering: true)))

        // Assert
        #expect(premultipliedRGBA(plain) != premultipliedRGBA(dithered))
    }

    @Test func theWholeOfALargeImageIsSampled() async throws {
        // Arrange: 90,000 pixels, over twice the sample, red only in the last rows
        let side = 300
        let rgba: [UInt8] = (0..<(side * side)).flatMap { i -> [UInt8] in
            let gray = UInt8(i % side / 2)
            return i / side < 280 ? [gray, gray, gray, 255] : [255, 0, 0, 255]
        }
        let image = try makeTestCGImage(width: side, height: side, rgba: rgba, space: #require(srgb))

        // Act
        let surface = try #require(
            await PreviewRenderer().render(image, options: QuantizationOptions(numberOfColors: 8)))

        // Assert
        #expect(Array(premultipliedRGBA(surface).suffix(4)) == [255, 0, 0, 255])
    }

    @Test func anotherImageIsNotDrawnFromTheFirstsPixels() async throws {
        // Arrange
        let red = try makeTestCGImage(width: 1, height: 1, rgba: [255, 0, 0, 255], space: #require(srgb))
        let blue = try makeTestCGImage(width: 1, height: 1, rgba: [0, 0, 255, 255], space: #require(srgb))
        let renderer = PreviewRenderer()

        // Act
        _ = await renderer.render(red, options: QuantizationOptions())
        let surface = try #require(await renderer.render(blue, options: QuantizationOptions()))

        // Assert
        #expect(premultipliedRGBA(surface) == [0, 0, 255, 255])
    }

    @Test func anImageTooWideForTheGPUHasNoPreview() async throws {
        // Arrange: Metal would stop the app, not fail
        let width = IOSurfaceGetPropertyMaximum(kIOSurfaceWidth) + 1
        let rgba = [UInt8](repeating: 255, count: width * 4)
        let image = try makeTestCGImage(width: width, height: 1, rgba: rgba)

        // Act
        let surface = await PreviewRenderer().render(image, options: QuantizationOptions())

        // Assert
        #expect(surface == nil)
    }
}
