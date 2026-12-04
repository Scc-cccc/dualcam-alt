import Foundation
import AVFoundation
import Metal
import MetalKit
import CoreImage
import UIKit

enum CaptureMode {
    case photo
    case video
}

enum LayoutStyle {
    case pictureInPicture(pipRectNormalized: CGRect, swapMain: Bool)
    case splitVertical(swapMain: Bool)
}

enum VideoQualityPreset {
    case high1080p30
    case high1080p60
    case ultra4K30
    case ultra4K60
}

/// 画幅（竖屏）：全屏 9:16 / 3:4 / 1:1，通过改变合成画布尺寸实现（合成器对主画面做 aspect-fill 裁剪，不拉伸）
enum AspectStyle {
    case full
    case ratio4x3
    case square
}

final class DualCamEngine: NSObject {
    // MARK: - 会话与设备
    let session = AVCaptureMultiCamSession()
    private let sessionQueue = DispatchQueue(label: "com.dualcam.session")
    private let videoQueue = DispatchQueue(label: "com.dualcam.video")
    private let audioQueue = DispatchQueue(label: "com.dualcam.audio")

    private var backDevice: AVCaptureDevice?
    private var frontDevice: AVCaptureDevice?
    private var backInput: AVCaptureDeviceInput?
    private var frontInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?

    // MARK: - 输出管线
    private let backVideoOutput = AVCaptureVideoDataOutput()
    private let frontVideoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let backPhotoOutput = AVCapturePhotoOutput()
    private let frontPhotoOutput = AVCapturePhotoOutput()

    // MARK: - Metal 与合成状态
    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private let ciContext: CIContext

    private var latestBackPixelBuffer: CVPixelBuffer?
    private var latestFrontPixelBuffer: CVPixelBuffer?
    private let bufferLock = NSLock()

    // MARK: - 录制状态
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var isRecording = false
    private var hasStartedSessionTime = false
    private var outputSize = CGSize(width: 1920, height: 1080)

    // MARK: - 模式与版面配置
    var mode: CaptureMode = .video
    var layoutStyle: LayoutStyle = .pictureInPicture(
        pipRectNormalized: CGRect(x: 0.65, y: 0.05, width: 0.30, height: 0.25),
        swapMain: false
    )
    var qualityPreset: VideoQualityPreset = .ultra4K30
    var aspectStyle: AspectStyle = .full
    /// 拍照闪光（仅后置；captureDualPhoto 时应用）
    var photoFlashOn: Bool = false
    /// 双摄模式开关：关掉后只用一台摄像头拍摄（单摄模式）
    var dualModeEnabled: Bool = true
    /// 单摄模式下使用哪台摄像头（前后切换改这个）
    var singleCameraPosition: AVCaptureDevice.Position = .back

    /// 当前画幅下预览合成画布（宽固定 1080）
    var previewCanvasSize: CGSize {
        switch aspectStyle {
        case .full: return CGSize(width: 1080, height: 1920)
        case .ratio4x3: return CGSize(width: 1080, height: 1440)
        case .square: return CGSize(width: 1080, height: 1080)
        }
    }

    /// 当前画幅下录制画布（宽与当前档位一致，高按画幅换算）
    var recordingCanvasSize: CGSize {
        switch aspectStyle {
        case .full: return outputSize
        case .ratio4x3: return CGSize(width: outputSize.width, height: outputSize.width * 4 / 3)
        case .square: return CGSize(width: outputSize.width, height: outputSize.width)
        }
    }

    /// 双摄同开时系统是否允许实况照片（多摄会话下通常为 false）
    var isLivePhotoSupported: Bool {
        backPhotoOutput.isLivePhotoCaptureSupported && frontPhotoOutput.isLivePhotoCaptureSupported
    }

    /// 后置手电筒（视频模式补光）。成功返回 true；设备无闪光灯或多摄下不可用返回 false。
    func setTorch(on: Bool) -> Bool {
        // 单摄前置时不该点亮后置手电筒
        if !dualModeEnabled && singleCameraPosition == .front { return false }
        guard let device = backDevice, device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
            return device.torchMode == (on ? .on : .off)
        } catch {
            return false
        }
    }

    /// 双路同步变焦（数字变焦，按各设备可用范围钳制）
    func setZoomFactor(_ factor: CGFloat) {
        for device in [backDevice, frontDevice] {
            guard let device = device else { continue }
            let clamped = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            try? device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
        }
    }

    weak var previewDelegate: DualCamPreviewDelegate?

    // NSObject 的 init 非可失败，不能用 init?；调用方（ViewController）已先查 isMultiCamSupported，
    // 且所有支持多摄的 iPhone 都有 Metal 设备，这里直接取用。
    override init() {
        let device = MTLCreateSystemDefaultDevice()!
        self.metalDevice = device
        self.commandQueue = device.makeCommandQueue()!
        self.ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])

        super.init()

        var cache: CVMetalTextureCache?
        if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &cache) == kCVReturnSuccess {
            self.textureCache = cache
        }

        observeThermalAndLifecycle()
    }

    // MARK: - 配置会话
    func configureSession(includeAudio: Bool = true) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }

            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }

            guard let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
                return
            }
            self.backDevice = back
            self.frontDevice = front

            // 1. 添加前后摄输入
            if self.backInput == nil, let input = try? AVCaptureDeviceInput(device: back), self.session.canAddInput(input) {
                self.session.addInput(input)
                self.backInput = input
            }
            if self.frontInput == nil, let input = try? AVCaptureDeviceInput(device: front), self.session.canAddInput(input) {
                self.session.addInput(input)
                self.frontInput = input
            }

            // 2. 筛选多摄兼容的高画质格式
            self.applyBestMultiCamFormats()

            // 3. 添加视频帧输出（用于 Metal 实时预览与高画质合成）
            self.backVideoOutput.alwaysDiscardsLateVideoFrames = true
            self.frontVideoOutput.alwaysDiscardsLateVideoFrames = true
            let pixelFormat: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            self.backVideoOutput.videoSettings = pixelFormat
            self.frontVideoOutput.videoSettings = pixelFormat
            self.backVideoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
            self.frontVideoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)

            if self.session.canAddOutput(self.backVideoOutput) {
                self.session.addOutput(self.backVideoOutput)
            }
            if self.session.canAddOutput(self.frontVideoOutput) {
                self.session.addOutput(self.frontVideoOutput)
            }

            // 4. 添加拍照输出（支持双摄抓拍）
            if self.session.canAddOutput(self.backPhotoOutput) {
                self.session.addOutput(self.backPhotoOutput)
                self.backPhotoOutput.maxPhotoQualityPrioritization = .quality
            }
            if self.session.canAddOutput(self.frontPhotoOutput) {
                self.session.addOutput(self.frontPhotoOutput)
                self.frontPhotoOutput.maxPhotoQualityPrioritization = .quality
            }

            // 5. 添加音频输入与输出
            if includeAudio, self.audioInput == nil,
               let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic),
               self.session.canAddInput(micInput) {
                self.session.addInput(micInput)
                self.audioInput = micInput

                self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
                if self.session.canAddOutput(self.audioOutput) {
                    self.session.addOutput(self.audioOutput)
                }
            }

            // 6. 配置视频连接方向与镜像
            if let backConn = self.backVideoOutput.connection(with: .video) {
                if backConn.isVideoRotationAngleSupported(90) {
                    backConn.videoRotationAngle = 90
                }
            }
            if let frontConn = self.frontVideoOutput.connection(with: .video) {
                if frontConn.isVideoRotationAngleSupported(90) {
                    frontConn.videoRotationAngle = 90
                }
                if frontConn.isVideoMirroringSupported {
                    // 与 v1 同一个闪退病因：连接默认 automaticallyAdjustsVideoMirroring == true，
                    // 开着时直接设 isVideoMirrored 会抛 NSInvalidArgumentException，必须先关掉。
                    frontConn.automaticallyAdjustsVideoMirroring = false
                    frontConn.isVideoMirrored = true
                }
            }
        }
    }

    private func applyBestMultiCamFormats() {
        guard let back = backDevice, let front = frontDevice else { return }

        let targetDimensions: CMVideoDimensions
        let targetFPS: Double

        switch qualityPreset {
        case .high1080p30:
            targetDimensions = CMVideoDimensions(width: 1920, height: 1080)
            targetFPS = 30
            outputSize = CGSize(width: 1080, height: 1920)
        case .high1080p60:
            targetDimensions = CMVideoDimensions(width: 1920, height: 1080)
            targetFPS = 60
            outputSize = CGSize(width: 1080, height: 1920)
        case .ultra4K30:
            targetDimensions = CMVideoDimensions(width: 3840, height: 2160)
            targetFPS = 30
            outputSize = CGSize(width: 2160, height: 3840)
        case .ultra4K60:
            targetDimensions = CMVideoDimensions(width: 3840, height: 2160)
            targetFPS = 60
            outputSize = CGSize(width: 2160, height: 3840)
        }

        if let backFmt = selectFormat(for: back, dimensions: targetDimensions, fps: targetFPS) {
            try? back.lockForConfiguration()
            back.activeFormat = backFmt
            back.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
            back.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
            back.unlockForConfiguration()
        }

        // 前置通常作为副窗或同档位，必要时可降一档以控制多摄总带宽
        let frontDims = (qualityPreset == .ultra4K60) ? CMVideoDimensions(width: 1920, height: 1080) : targetDimensions
        let frontFPS: Double = (qualityPreset == .ultra4K60) ? 30 : targetFPS
        if let frontFmt = selectFormat(for: front, dimensions: frontDims, fps: frontFPS) {
            try? front.lockForConfiguration()
            front.activeFormat = frontFmt
            front.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(frontFPS))
            front.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(frontFPS))
            front.unlockForConfiguration()
        }
    }

    private func selectFormat(for device: AVCaptureDevice, dimensions: CMVideoDimensions, fps: Double) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { fmt in
            guard fmt.isMultiCamSupported else { return false }
            let desc = fmt.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let supportsFPS = fmt.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= fps && fps <= range.maxFrameRate
            }
            return dims.width >= dimensions.width && dims.height >= dimensions.height && supportsFPS
        }

        // 优先选择分辨率最接近目标的格式（显式类型标注，避免新编译器推断失败；同宽时取较低高度以省带宽）
        return candidates.sorted(by: { (lhs: AVCaptureDevice.Format, rhs: AVCaptureDevice.Format) -> Bool in
            let lDims = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let rDims = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lDiff = abs(Int(lDims.width) - Int(dimensions.width))
            let rDiff = abs(Int(rDims.width) - Int(dimensions.width))
            if lDiff != rDiff { return lDiff < rDiff }
            return lDims.height < rDims.height
        }).first
    }

    func startRunning() {
        sessionQueue.async { [weak self] in
            guard let self = self, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    func stopRunning() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    // MARK: - 拍照（前后双摄抓拍）
    func captureDualPhoto(delegate: AVCapturePhotoCaptureDelegate) {
        let backSettings = AVCapturePhotoSettings()
        backSettings.photoQualityPrioritization = .quality
        if backPhotoOutput.supportedFlashModes.contains(.on) {
            backSettings.flashMode = photoFlashOn ? .on : .off
        }
        backPhotoOutput.capturePhoto(with: backSettings, delegate: delegate)

        let frontSettings = AVCapturePhotoSettings()
        frontSettings.photoQualityPrioritization = .quality
        frontPhotoOutput.capturePhoto(with: frontSettings, delegate: delegate)
    }

    // MARK: - 拍照（单摄模式：只拍当前摄像头）
    func captureSinglePhoto(position: AVCaptureDevice.Position, delegate: AVCapturePhotoCaptureDelegate) {
        let settings = AVCapturePhotoSettings()
        settings.photoQualityPrioritization = .quality
        if position == .back {
            if backPhotoOutput.supportedFlashModes.contains(.on) {
                settings.flashMode = photoFlashOn ? .on : .off
            }
            backPhotoOutput.capturePhoto(with: settings, delegate: delegate)
        } else {
            frontPhotoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    // MARK: - 视频录制（高画质 HEVC + 音画写入）
    func startRecording(to fileURL: URL, bitrate: Int = 28_000_000) throws {
        let writer = try AVAssetWriter(outputURL: fileURL, fileType: .mov)

        let canvas = recordingCanvasSize
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(canvas.width),
            AVVideoHeightKey: Int(canvas.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate
                // 注意：不要再加帧率键。新 SDK 已移除 AVVideoExpectedFrameRateKey 常量，
                // 之前用等值字符串键代替，2026-12-04 崩溃日志证实 AVAssetWriterInput 初始化时
                // 校验设置字典会因这个键抛 NSInvalidArgumentException（一点录制就闪退）。
                // 帧率由帧时间戳决定，写入器不需要这个提示键。
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(canvas.width),
            kCVPixelBufferHeightKey as String: Int(canvas.height),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        if writer.canAdd(vInput) {
            writer.add(vInput)
        }

        let aInput: AVAssetWriterInput?
        if audioInput != nil {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                aInput = input
            } else {
                aInput = nil
            }
        } else {
            aInput = nil
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "DualCam", code: -1)
        }

        bufferLock.lock()
        self.assetWriter = writer
        self.videoWriterInput = vInput
        self.audioWriterInput = aInput
        self.pixelBufferAdaptor = adaptor
        self.hasStartedSessionTime = false
        self.isRecording = true
        bufferLock.unlock()
    }

    func stopRecording(completion: @escaping (Result<URL, Error>) -> Void) {
        bufferLock.lock()
        guard isRecording, let writer = assetWriter else {
            bufferLock.unlock()
            return
        }
        isRecording = false
        let url = writer.outputURL
        videoWriterInput?.markAsFinished()
        audioWriterInput?.markAsFinished()
        bufferLock.unlock()

        writer.finishWriting { [weak self] in
            self?.bufferLock.lock()
            self?.assetWriter = nil
            self?.videoWriterInput = nil
            self?.audioWriterInput = nil
            self?.pixelBufferAdaptor = nil
            self?.hasStartedSessionTime = false
            self?.bufferLock.unlock()

            if writer.status == .completed {
                completion(.success(url))
            } else {
                completion(.failure(writer.error ?? NSError(domain: "DualCam", code: -2)))
            }
        }
    }

    // MARK: - 合成渲染（实时预览 + 录制帧）
    // 优先走自定义 Metal Shader 合成（圆角小窗 + 边框 + 可选 LUT），失败时回退到 CoreImage 路径
    private lazy var compositor: MetalCompositor? = MetalCompositor(device: metalDevice, commandQueue: commandQueue)

    /// 给合成器换 LUT（512x512、8x8 切片的标准 2D LUT 图）；传 nil 恢复直通
    func setCompositorLUT(_ image: CGImage?) {
        compositor?.setLUT(image: image)
    }

    private func renderComposite(backBuffer: CVPixelBuffer,
                                 frontBuffer: CVPixelBuffer,
                                 canvasSize: CGSize) -> CVPixelBuffer? {
        var outBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(canvasSize.width),
            kCVPixelBufferHeightKey as String: Int(canvasSize.height),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(canvasSize.width), Int(canvasSize.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &outBuffer)
        guard let target = outBuffer else { return nil }

        // 按当前版面解析主/副画面
        let swapMain: Bool
        let style: MetalCompositor.Style
        switch layoutStyle {
        case .pictureInPicture(let pipRect, let swap):
            swapMain = swap
            // 小窗描边：黑色发丝线（iPhone 17 双摄录制同款细线），宽度随画布约 0.3%
            style = MetalCompositor.Style(mode: .pictureInPicture,
                                          pipRectNormalized: pipRect,
                                          borderWidth: Float(max(2, canvasSize.width * 0.003)),
                                          borderColor: SIMD4<Float>(0, 0, 0, 1))
        case .splitVertical(let swap):
            swapMain = swap
            style = MetalCompositor.Style(mode: .splitVertical, pipRectNormalized: .zero)
        }
        let mainBuffer = swapMain ? frontBuffer : backBuffer
        let subBuffer = swapMain ? backBuffer : frontBuffer

        if let compositor = compositor,
           compositor.render(main: mainBuffer, sub: subBuffer, target: target, style: style) {
            return target
        }
        return renderCompositeFallback(backBuffer: backBuffer, frontBuffer: frontBuffer, canvasSize: canvasSize, target: target)
    }

    /// 单摄合成：单路画面铺满画布（CoreImage 缩放；缓冲与画布同为竖屏比例，不变形）
    private func renderSingle(buffer: CVPixelBuffer, canvasSize: CGSize) -> CVPixelBuffer? {
        var outBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(canvasSize.width),
            kCVPixelBufferHeightKey as String: Int(canvasSize.height),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(canvasSize.width), Int(canvasSize.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &outBuffer)
        guard let target = outBuffer else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        let scaled = ci.transformed(by: CGAffineTransform(
            scaleX: canvasSize.width / ci.extent.width,
            y: canvasSize.height / ci.extent.height
        ))
        ciContext.render(scaled, to: target)
        return target
    }

    /// 把一帧画面写进录像文件（开始时间以第一帧的时间戳为准）
    private func appendRecordFrame(_ buffer: CVPixelBuffer, pts: CMTime) {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        guard let writer = assetWriter,
              let adaptor = pixelBufferAdaptor,
              let vInput = videoWriterInput,
              vInput.isReadyForMoreMediaData else { return }
        if !hasStartedSessionTime {
            writer.startSession(atSourceTime: pts)
            hasStartedSessionTime = true
        }
        adaptor.append(buffer, withPresentationTime: pts)
    }

    /// CoreImage 回退路径（Metal 合成不可用时使用，逻辑与最初版本一致）
    private func renderCompositeFallback(backBuffer: CVPixelBuffer,
                                         frontBuffer: CVPixelBuffer,
                                         canvasSize: CGSize,
                                         target: CVPixelBuffer) -> CVPixelBuffer? {
        let backCI = CIImage(cvPixelBuffer: backBuffer)
        let frontCI = CIImage(cvPixelBuffer: frontBuffer)

        let mainCI: CIImage
        let subCI: CIImage
        switch layoutStyle {
        case .pictureInPicture(_, let swapMain), .splitVertical(let swapMain):
            mainCI = swapMain ? frontCI : backCI
            subCI = swapMain ? backCI : frontCI
        }

        let mainScaled = mainCI.transformed(by: CGAffineTransform(
            scaleX: canvasSize.width / mainCI.extent.width,
            y: canvasSize.height / mainCI.extent.height
        ))

        var composed = mainScaled

        switch layoutStyle {
        case .pictureInPicture(let pipRect, _):
            let pipW = canvasSize.width * pipRect.width
            let pipH = canvasSize.height * pipRect.height
            let pipX = canvasSize.width * pipRect.minX
            let pipY = canvasSize.height * (1.0 - pipRect.maxY)
            let subScaled = subCI
                .transformed(by: CGAffineTransform(scaleX: pipW / subCI.extent.width, y: pipH / subCI.extent.height))
                .transformed(by: CGAffineTransform(translationX: pipX, y: pipY))
            composed = subScaled.composited(over: composed)

        case .splitVertical:
            let halfH = canvasSize.height * 0.5
            let topCI = mainCI.transformed(by: CGAffineTransform(
                scaleX: canvasSize.width / mainCI.extent.width,
                y: halfH / mainCI.extent.height
            )).transformed(by: CGAffineTransform(translationX: 0, y: halfH))

            let bottomCI = subCI.transformed(by: CGAffineTransform(
                scaleX: canvasSize.width / subCI.extent.width,
                y: halfH / subCI.extent.height
            ))
            composed = bottomCI.composited(over: topCI)
        }

        ciContext.render(composed, to: target)
        return target
    }

    // MARK: - 热状态与中断保护
    private func observeThermalAndLifecycle() {
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            let state = ProcessInfo.processInfo.thermalState
            if state == .serious || state == .critical {
                // 发热过高时自动降级到 1080p30，防止掉帧或系统关停相机
                self.qualityPreset = .high1080p30
                self.sessionQueue.async {
                    self.session.beginConfiguration()
                    self.applyBestMultiCamFormats()
                    self.session.commitConfiguration()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopRecording { _ in }
        }
    }
}

protocol DualCamPreviewDelegate: AnyObject {
    func dualCamEngine(_ engine: DualCamEngine, didOutputPreviewPixelBuffer pixelBuffer: CVPixelBuffer)
}

extension DualCamEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === audioOutput {
            bufferLock.lock()
            defer { bufferLock.unlock() }
            guard isRecording, hasStartedSessionTime,
                  let audioInput = audioWriterInput, audioInput.isReadyForMoreMediaData else {
                return
            }
            audioInput.append(sampleBuffer)
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        bufferLock.lock()
        if output === backVideoOutput {
            latestBackPixelBuffer = pixelBuffer
        } else if output === frontVideoOutput {
            latestFrontPixelBuffer = pixelBuffer
        }
        let backBuf = latestBackPixelBuffer
        let frontBuf = latestFrontPixelBuffer
        let recording = isRecording
        bufferLock.unlock()

        let dual = dualModeEnabled
        let activePosition = singleCameraPosition

        if dual {
            guard let bBuf = backBuf, let fBuf = frontBuf else { return }
            // 每帧合成都会新建像素缓冲，用 autoreleasepool 及时释放，防 4K 录制时内存暴涨被系统杀掉。
            autoreleasepool {
                // 1. 预览合成（画布尺寸随当前画幅）
                if let previewBuf = renderComposite(backBuffer: bBuf, frontBuffer: fBuf, canvasSize: previewCanvasSize) {
                    previewDelegate?.dualCamEngine(self, didOutputPreviewPixelBuffer: previewBuf)
                }
                // 2. 录制写帧：只以后置路的回调为准写一帧。
                // 原写法前后两路回调各写一帧：写入器每秒收到约 2 倍帧，两路时间戳交错不单调，
                // 4K 下还翻倍了合成与编码负载（build #2/#3 时代录制闪退的可疑点之一）。
                if recording, output === backVideoOutput {
                    if let recordBuf = renderComposite(backBuffer: bBuf, frontBuffer: fBuf, canvasSize: recordingCanvasSize) {
                        appendRecordFrame(recordBuf, pts: pts)
                    }
                }
            }
        } else {
            // 单摄模式：只用当前摄像头的画面，录制由当前摄像头那路回调驱动写帧
            let activeBuf = (activePosition == .back) ? backBuf : frontBuf
            guard let aBuf = activeBuf else { return }
            let isDriverOutput = (activePosition == .back && output === backVideoOutput)
                || (activePosition == .front && output === frontVideoOutput)
            autoreleasepool {
                if let previewBuf = renderSingle(buffer: aBuf, canvasSize: previewCanvasSize) {
                    previewDelegate?.dualCamEngine(self, didOutputPreviewPixelBuffer: previewBuf)
                }
                if recording, isDriverOutput {
                    if let recordBuf = renderSingle(buffer: aBuf, canvasSize: recordingCanvasSize) {
                        appendRecordFrame(recordBuf, pts: pts)
                    }
                }
            }
        }
    }
}
