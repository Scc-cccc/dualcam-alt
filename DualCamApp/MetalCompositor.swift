import Foundation
import Metal
import CoreVideo
import CoreGraphics

/// 自定义 Metal 合成器：单次全屏绘制完成双路画面合成。
/// 相比逐层 CoreImage 合成，这里在 fragment shader 里一次采样完成：
/// 主画面 aspect-fill 铺满画布，副画面按版面（画中画/上下分屏）叠加，
/// 画中画带圆角裁剪与描边，最后可选叠加 2D LUT（512x512、8x8x64 切片）。
final class MetalCompositor {

    enum Mode: Int32 {
        case pictureInPicture = 0
        case splitVertical = 1
    }

    struct Style {
        var mode: Mode
        /// 归一化坐标，原点在左上（与 UIKit 一致）；仅画中画模式使用
        var pipRectNormalized: CGRect
        /// 小窗圆角半径，占小窗宽度的比例
        var cornerRadiusFraction: Float = 0.08
        /// 小窗边框宽度（画布像素）
        var borderWidth: Float = 6
        var borderColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1)
    }

    // 与 Shader 中 Uniforms 布局一一对应
    private struct Uniforms {
        var canvasSize: SIMD2<Float> = .zero      // 画布像素尺寸
        var mainRect: SIMD4<Float> = .zero         // 主画面在画布中的归一化矩形 (x, y, w, h)，原点左上
        var subRect: SIMD4<Float> = .zero          // 副画面矩形，同上
        var mainCrop: SIMD2<Float> = SIMD2<Float>(1, 1) // aspect-fill 裁剪系数
        var subCrop: SIMD2<Float> = SIMD2<Float>(1, 1)
        var mode: Int32 = 0
        var cornerRadiusPx: Float = 0
        var borderWidthPx: Float = 0
        var borderColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1)
        var lutIntensity: Float = 0
        var padding: Float = 0
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private var lutTexture: MTLTexture?
    private var lutIntensity: Float = 0

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv; // (0,0) 在左上，与 UIKit 坐标一致
    };

    vertex VertexOut dualcamVertex(uint vid [[vertex_id]]) {
        float2 positions[4] = { float2(-1.0,  1.0), float2(1.0,  1.0),
                                float2(-1.0, -1.0), float2(1.0, -1.0) };
        float2 uvs[4]       = { float2(0.0, 0.0), float2(1.0, 0.0),
                                float2(0.0, 1.0), float2(1.0, 1.0) };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    struct Uniforms {
        float2 canvasSize;
        float4 mainRect;
        float4 subRect;
        float2 mainCrop;
        float2 subCrop;
        int mode; // 0 = 画中画, 1 = 上下分屏
        float cornerRadiusPx;
        float borderWidthPx;
        float4 borderColor;
        float lutIntensity;
        float padding;
    };

    static float4 sampleLayer(texture2d<float> tex, sampler s, float2 p, float4 rect, float2 crop) {
        float2 local = (p - rect.xy) / rect.zw;
        float2 uv = 0.5 + (local - 0.5) * crop;
        return tex.sample(s, uv);
    }

    static float sdRoundedBox(float2 p, float2 center, float2 halfSize, float r) {
        float2 q = abs(p - center) - (halfSize - float2(r, r));
        return length(max(q, float2(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
    }

    static float3 applyLUT(texture2d<float> lut, sampler s, float3 c) {
        // 标准 2D LUT：512x512，8x8 个 64x64 切片，蓝色通道选切片（不做切片间插值）
        float blue = c.b * 63.0;
        float slice = floor(blue);
        float tileX = fmod(slice, 8.0);
        float tileY = floor(slice / 8.0);
        float2 tileOffset = float2(tileX * 64.0, tileY * 64.0) / 512.0;
        float2 inTile = (c.rg * 63.0 + 0.5) / 512.0;
        return lut.sample(s, tileOffset + inTile).rgb;
    }

    fragment float4 dualcamFragment(VertexOut in [[stage_in]],
                                    texture2d<float> mainTex [[texture(0)]],
                                    texture2d<float> subTex [[texture(1)]],
                                    texture2d<float> lutTex [[texture(2)]],
                                    constant Uniforms &u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 p = in.uv;

        float4 color = sampleLayer(mainTex, s, p, u.mainRect, u.mainCrop);

        if (u.mode == 0) {
            // 画中画：圆角矩形 SDF 裁剪 + 内描边
            float2 canvasPx = u.canvasSize;
            float2 rectMin = u.subRect.xy * canvasPx;
            float2 rectSize = u.subRect.zw * canvasPx;
            float2 center = rectMin + rectSize * 0.5;
            float2 point = p * canvasPx;
            float d = sdRoundedBox(point, center, rectSize * 0.5, u.cornerRadiusPx);
            if (d <= 0.0) {
                float4 sub = sampleLayer(subTex, s, p, u.subRect, u.subCrop);
                color = (u.borderWidthPx > 0.0 && d > -u.borderWidthPx) ? u.borderColor : sub;
            }
        } else {
            // 上下分屏：下半为副画面
            if (p.y >= u.subRect.y) {
                color = sampleLayer(subTex, s, p, u.subRect, u.subCrop);
            }
        }

        if (u.lutIntensity > 0.0) {
            float3 lutColor = applyLUT(lutTex, s, color.rgb);
            color.rgb = mix(color.rgb, lutColor, u.lutIntensity);
        }
        return color;
    }
    """

    init?(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue

        guard let library = try? device.makeLibrary(source: MetalCompositor.shaderSource, options: nil),
              let vertex = library.makeFunction(name: "dualcamVertex"),
              let fragment = library.makeFunction(name: "dualcamFragment") else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }
        self.pipelineState = pipeline

        var cache: CVMetalTextureCache?
        if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess {
            self.textureCache = cache
        } else {
            return nil
        }
        self.lutTexture = MetalCompositor.makeIdentityLUT(device: device)
    }

    /// 换 LUT：传入 512x512 的标准 2D LUT 图；传 nil 恢复恒等（直通）
    func setLUT(image: CGImage?, intensity: Float = 1.0) {
        guard let image = image, image.width == 512, image.height == 512 else {
            lutTexture = MetalCompositor.makeIdentityLUT(device: device)
            lutIntensity = 0
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 512, height: 512, mipmapped: false)
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        var pixels = [UInt8](repeating: 0, count: 512 * 512 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: &pixels, width: 512, height: 512, bitsPerComponent: 8,
                                      bytesPerRow: 512 * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 512, height: 512))
        // CGContext 内存字节序是 RGBA，转成 BGRA 只需交换 R 与 B
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels.swapAt(i, i + 2)
        }
        texture.replace(region: MTLRegionMake2D(0, 0, 512, 512), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 512 * 4)
        lutTexture = texture
        lutIntensity = intensity
    }

    /// 把主/副两路像素缓冲合成到 target，成功返回 true
    func render(main: CVPixelBuffer, sub: CVPixelBuffer, target: CVPixelBuffer, style: Style) -> Bool {
        guard let cache = textureCache,
              let mainTexture = makeTexture(from: main, cache: cache),
              let subTexture = makeTexture(from: sub, cache: cache),
              let targetTexture = makeTexture(from: target, cache: cache),
              let lut = lutTexture,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return false
        }

        let canvasW = Float(CVPixelBufferGetWidth(target))
        let canvasH = Float(CVPixelBufferGetHeight(target))

        var uniforms = Uniforms()
        uniforms.canvasSize = SIMD2<Float>(canvasW, canvasH)
        uniforms.borderColor = style.borderColor
        uniforms.lutIntensity = lutIntensity

        switch style.mode {
        case .pictureInPicture:
            uniforms.mode = 0
            uniforms.mainRect = SIMD4<Float>(0, 0, 1, 1)
            let r = style.pipRectNormalized
            uniforms.subRect = SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
            uniforms.cornerRadiusPx = style.cornerRadiusFraction * Float(r.width) * canvasW
            uniforms.borderWidthPx = style.borderWidth
        case .splitVertical:
            uniforms.mode = 1
            uniforms.mainRect = SIMD4<Float>(0, 0, 1, 0.5)
            uniforms.subRect = SIMD4<Float>(0, 0.5, 1, 0.5)
            uniforms.cornerRadiusPx = 0
            uniforms.borderWidthPx = 0
        }

        uniforms.mainCrop = aspectFillCrop(textureWidth: CVPixelBufferGetWidth(main),
                                           textureHeight: CVPixelBufferGetHeight(main),
                                           rect: uniforms.mainRect, canvasW: canvasW, canvasH: canvasH)
        uniforms.subCrop = aspectFillCrop(textureWidth: CVPixelBufferGetWidth(sub),
                                          textureHeight: CVPixelBufferGetHeight(sub),
                                          rect: uniforms.subRect, canvasW: canvasW, canvasH: canvasH)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(mainTexture, index: 0)
        encoder.setFragmentTexture(subTexture, index: 1)
        encoder.setFragmentTexture(lut, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return commandBuffer.status == .completed
    }

    // MARK: - 辅助

    private func makeTexture(from pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture = cvTexture else { return nil }
        return CVMetalTextureGetTexture(cvTexture)
    }

    /// aspect-fill：源画面铺满目标矩形时需要裁掉的方向系数 (x, y)，1 表示不裁
    private func aspectFillCrop(textureWidth: Int, textureHeight: Int, rect: SIMD4<Float>, canvasW: Float, canvasH: Float) -> SIMD2<Float> {
        let texAspect = Float(textureWidth) / Float(max(textureHeight, 1))
        let rectAspect = (rect.z * canvasW) / max(rect.w * canvasH, 1)
        if texAspect > rectAspect {
            return SIMD2<Float>(rectAspect / texAspect, 1)
        } else {
            return SIMD2<Float>(1, texAspect / rectAspect)
        }
    }

    private static func makeIdentityLUT(device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 512, height: 512, mipmapped: false)
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var pixels = [UInt8](repeating: 0, count: 512 * 512 * 4)
        for y in 0..<512 {
            for x in 0..<512 {
                let tileX = x / 64
                let tileY = y / 64
                let slice = tileY * 8 + tileX
                let offset = (y * 512 + x) * 4
                pixels[offset + 0] = UInt8(slice * 255 / 63)      // B
                pixels[offset + 1] = UInt8((y % 64) * 255 / 63)   // G
                pixels[offset + 2] = UInt8((x % 64) * 255 / 63)   // R
                pixels[offset + 3] = 255                          // A
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, 512, 512), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 512 * 4)
        return texture
    }
}
