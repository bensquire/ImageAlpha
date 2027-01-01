import CoreGraphics
import CoreVideo
import IOSurface
import Metal

/// Draws roughly what a quantization will give, to show while the real one
/// runs: a palette from a sample of the pixels, then every pixel's nearest
/// colour found on the GPU. In a drag an 8 MP photo takes about 20 ms, where
/// the result takes 300.
///
/// Core Image has a filter for the second half, but it leaves alpha out of the
/// match: given 256 colours for dice.png, CIPalettize drew 6,222.
/// /documentation/coreimage/cipalettize
actor PreviewRenderer {

    /// Enough to choose a palette from, with libimagequant at speed 6. On an
    /// 8 MP photo at 256 colours that took 7 ms, not 177, and came within
    /// 0.1 dB of the palette from every pixel. 250,000 pixels at speed 10 took
    /// as long and did worse: at 16 colours, dice.png's white dots went green.
    private static let sampleCount = 40_000
    private static let sampleSpeed = 6

    private static let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()

    /// Compiled here, since a .metal file needs a toolchain Xcode downloads
    /// separately. It takes 0.5 s once; macOS keeps it, and then it's 2 ms.
    private static let pipeline: MTLComputePipelineState? = {
        guard let device = queue?.device,
            let library = try? device.makeLibrary(source: shader, options: nil),
            let function = library.makeFunction(name: "nearestColor")
        else { return nil }
        return try? device.makeComputePipelineState(function: function)
    }()

    /// Colours are compared premultiplied, or two invisible ones could differ.
    /// Error diffusion can't be done a pixel at a time, so `spread` stands in
    /// for it with interleaved gradient noise.
    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        kernel void nearestColor(const device uchar4 *pixels [[buffer(0)]],
                                 constant float4 *palette [[buffer(1)]],
                                 constant uint &count [[buffer(2)]],
                                 constant float &spread [[buffer(3)]],
                                 texture2d<float, access::write> output [[texture(0)]],
                                 uint2 at [[thread_position_in_grid]]) {
            float4 color = float4(pixels[at.y * output.get_width() + at.x]) / 255;
            float noise = fract(52.9829189 * fract(dot(float2(at), float2(0.06711056, 0.00583715))));
            color.rgb = (color.rgb + (noise - 0.5) * spread) * color.a;
            float4 nearest = palette[0];
            float least = INFINITY;
            for (uint i = 0; i < count; i++) {
                float4 difference = color - palette[i];
                float distance = dot(difference, difference);
                if (distance < least) {
                    least = distance;
                    nearest = palette[i];
                }
            }
            output.write(nearest, at);
        }
        """

    /// The image's pixels, kept from one preview to the next: 48 MB for 12 MP.
    private var source: (image: CGImage, pixels: MTLBuffer)?

    /// nil when there's no GPU to draw it, or the image is too large for one.
    func render(_ cgImage: CGImage, options: QuantizationOptions) async -> IOSurface? {
        let width = cgImage.width
        let height = cgImage.height
        guard let queue = Self.queue, let pipeline = Self.pipeline,
            width <= IOSurfaceGetPropertyMaximum(kIOSurfaceWidth),
            height <= IOSurfaceGetPropertyMaximum(kIOSurfaceHeight),
            let pixels = pixels(of: cgImage, on: queue.device),
            let palette = try? Self.samplePalette(of: pixels, count: width * height, options: options),
            let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA,
            ]),
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList()
        else { return nil }
        surface.setAttachment(srgb, forKey: kIOSurfaceColorSpace as String)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderWrite
        guard let texture = queue.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0),
            let commands = queue.makeCommandBuffer(),
            let encoder = commands.makeComputeCommandEncoder()
        else { return nil }

        var colors = palette.map(\.premultiplied)
        var count = UInt32(colors.count)
        var spread = options.dithering ? Self.ditherSpread(forPaletteCount: colors.count) : 0
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(pixels, offset: 0, index: 0)
        encoder.setBytes(&colors, length: colors.count * MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setBytes(&count, length: MemoryLayout<UInt32>.size, index: 2)
        encoder.setBytes(&spread, length: MemoryLayout<Float>.size, index: 3)
        encoder.setTexture(texture, index: 0)
        let groupWidth = pipeline.threadExecutionWidth
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(
                width: groupWidth, height: pipeline.maxTotalThreadsPerThreadgroup / groupWidth, depth: 1))
        encoder.endEncoding()
        commands.commit()
        await commands.completed()
        return commands.status == .completed ? surface : nil
    }

    /// Reading them again takes 9 to 16 ms, so they needn't outlast a drag.
    func releasePixels() {
        source = nil
    }

    private func pixels(of cgImage: CGImage, on device: MTLDevice) -> MTLBuffer? {
        if let source, source.image === cgImage { return source.pixels }
        guard let pixels = device.makeBuffer(length: cgImage.width * cgImage.height * 4),
            Quantizer.readStraightRGBA(cgImage, into: pixels.contents())
        else { return nil }
        source = (cgImage, pixels)
        return pixels
    }

    /// One pixel from each of `sampleCount` equal runs, at a different place in
    /// each, so that a pattern in the image can't keep in step with it.
    private static func samplePalette(
        of buffer: MTLBuffer, count: Int, options: QuantizationOptions
    ) throws -> [IndexedPNGEncoder.PaletteEntry] {
        let pixels = buffer.contents().assumingMemoryBound(to: UInt32.self)
        let run = (count + sampleCount - 1) / sampleCount
        let sample = (0..<(count / run)).map { pixels[$0 * run + $0 &* 7919 % run] }
        var quick = options
        quick.speed = sampleSpeed
        return try sample.withUnsafeBytes {
            guard let base = $0.baseAddress else { throw QuantizationError.failedToGetPixelData }
            return try Quantizer.makePalette(pixels: base, width: sample.count, height: 1, options: quick)
        }
    }

    /// In step with the distance between neighbouring colours, which shrinks
    /// with the cube root of how many there are. Of the strengths tried on
    /// dice.png and a photo, this looked nearest to the dithered result; with
    /// none, the photo's sky had bands the result doesn't.
    private static func ditherSpread(forPaletteCount count: Int) -> Float {
        0.16 / Float(cbrt(Double(count)))
    }
}

extension IndexedPNGEncoder.PaletteEntry {
    fileprivate var premultiplied: SIMD4<Float> {
        let opacity = Float(alpha) / 255
        return SIMD4(SIMD3(Float(red), Float(green), Float(blue)) / 255 * opacity, opacity)
    }
}
