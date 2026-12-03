import UIKit
import MetalKit
import CoreImage

/// 实时预览视图：接收引擎合成后的 CVPixelBuffer，用 MTKView 显示。
/// 画面以 aspect-fill 方式铺满视图；同时提供视图坐标与画面归一化坐标之间的换算，
/// 供画中画小窗的拖动手势定位使用。
final class MetalPreviewView: MTKView {

    private let ciContext: CIContext
    private var currentBuffer: CVPixelBuffer?
    private let bufferLock = NSLock()

    /// 最近一帧画面的像素尺寸（用于坐标换算）
    private(set) var imageSize: CGSize = .zero

    override init(frame: CGRect, device: MTLDevice?) {
        let metalDevice = device ?? MTLCreateSystemDefaultDevice()
        self.ciContext = CIContext(mtlDevice: metalDevice!, options: [.cacheIntermediates: false])
        super.init(frame: frame, device: metalDevice)
        enableSetNeedsDisplay = false
        isPaused = true
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        contentMode = .scaleAspectFill
        backgroundColor = .black
    }

    required init(coder: NSCoder) {
        let metalDevice = MTLCreateSystemDefaultDevice()
        self.ciContext = CIContext(mtlDevice: metalDevice!, options: [.cacheIntermediates: false])
        super.init(coder: coder)
        device = metalDevice
        enableSetNeedsDisplay = false
        isPaused = true
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        backgroundColor = .black
    }

    /// 引擎回调（在视频队列上调用）：存下最新帧并切回主线程绘制
    func display(pixelBuffer: CVPixelBuffer) {
        bufferLock.lock()
        currentBuffer = pixelBuffer
        imageSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        bufferLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.draw()
        }
    }

    override func draw(_ rect: CGRect) {
        bufferLock.lock()
        let buffer = currentBuffer
        bufferLock.unlock()
        guard let buffer = buffer,
              let drawable = currentDrawable else { return }
        let texture = drawable.texture // 新 SDK 中 texture 为非可选

        var image = CIImage(cvPixelBuffer: buffer)
        // aspect-fill：按较大比例缩放后居中裁剪到 drawable 尺寸
        let target = CGRect(x: 0, y: 0, width: drawableSize.width, height: drawableSize.height)
        let scale = max(target.width / image.extent.width, target.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (target.width - image.extent.width) / 2 - image.extent.minX
        let dy = (target.height - image.extent.height) / 2 - image.extent.minY
        image = image.transformed(by: CGAffineTransform(translationX: dx, y: dy))

        ciContext.render(image, to: texture, commandBuffer: nil, bounds: target, colorSpace: CGColorSpaceCreateDeviceRGB())
        drawable.present()
    }

    // MARK: - 坐标换算（拖动小窗用）

    /// 当前画面在视图中的实际显示区域（aspect-fill，画面坐标原点左上、归一化）
    /// 返回：把视图中的点换算为画面归一化坐标（0~1）
    func imageNormalizedPoint(from viewPoint: CGPoint) -> CGPoint {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGPoint(x: viewPoint.x / max(bounds.width, 1), y: viewPoint.y / max(bounds.height, 1))
        }
        let scale = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let displayed = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(x: (bounds.width - displayed.width) / 2, y: (bounds.height - displayed.height) / 2)
        return CGPoint(
            x: (viewPoint.x - origin.x) / displayed.width,
            y: (viewPoint.y - origin.y) / displayed.height
        )
    }

    /// 把画面归一化矩形换算回视图坐标（用于摆放小窗边框示意层）
    func viewRect(fromImageNormalized rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = max(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let displayed = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(x: (bounds.width - displayed.width) / 2, y: (bounds.height - displayed.height) / 2)
        return CGRect(
            x: origin.x + rect.minX * displayed.width,
            y: origin.y + rect.minY * displayed.height,
            width: rect.width * displayed.width,
            height: rect.height * displayed.height
        )
    }
}
