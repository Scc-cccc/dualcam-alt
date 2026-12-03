import UIKit
import AVFoundation

/// 主界面：全屏预览 + 模式/版面/画质控制 + 快门/录制键。
/// 画中画模式下可直接拖动小窗，拖动会实时更新引擎 layoutStyle 的 pipRectNormalized。
final class ViewController: UIViewController {

    private var engine: DualCamEngine?
    private let photoCoordinator = PhotoCaptureCoordinator()

    private let previewView = MetalPreviewView(frame: .zero, device: nil)
    private let pipFrameView = UIView() // 小窗位置示意框（拖动反馈）

    private let statusLabel = UILabel()
    private let modeControl = UISegmentedControl(items: ["视频", "拍照"])
    private let layoutControl = UISegmentedControl(items: ["画中画", "上下分屏"])
    private let qualityControl = UISegmentedControl(items: ["1080p", "4K30", "4K60"])
    private let swapButton = UIButton(type: .system)
    private let shutterButton = UIButton(type: .custom)

    private var isRecording = false
    private var currentLayoutIsPiP = true
    private var swapMain = false
    private var pipRect = CGRect(x: 0.65, y: 0.05, width: 0.30, height: 0.25)

    // 拖动小窗状态
    private var dragOffset: CGPoint? // 手指落点相对小窗左上角的偏移（归一化）

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupPreview()
        setupControls()
        requestPermissionsAndStart()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updatePipFrame()
    }

    // MARK: - 界面搭建

    private func setupPreview() {
        previewView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewView)
        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: view.topAnchor),
            previewView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            previewView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        pipFrameView.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        pipFrameView.layer.borderWidth = 1.5
        pipFrameView.layer.cornerRadius = 12
        pipFrameView.isUserInteractionEnabled = false
        pipFrameView.isHidden = true
        view.addSubview(pipFrameView)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePipDrag(_:)))
        previewView.addGestureRecognizer(pan)
    }

    private func setupControls() {
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textAlignment = .center
        statusLabel.text = "正在请求相机权限…"

        modeControl.selectedSegmentIndex = 0
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        layoutControl.selectedSegmentIndex = 0
        layoutControl.addTarget(self, action: #selector(layoutChanged), for: .valueChanged)
        qualityControl.selectedSegmentIndex = 1 // 默认 4K30，与引擎默认一致
        qualityControl.addTarget(self, action: #selector(qualityChanged), for: .valueChanged)

        for control in [modeControl, layoutControl, qualityControl] {
            control.backgroundColor = UIColor.black.withAlphaComponent(0.45)
            control.selectedSegmentTintColor = UIColor.white.withAlphaComponent(0.85)
            control.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
            control.setTitleTextAttributes([.foregroundColor: UIColor.black], for: .selected)
        }

        swapButton.setTitle("交换主副", for: .normal)
        swapButton.setTitleColor(.white, for: .normal)
        swapButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        swapButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        swapButton.layer.cornerRadius = 16
        swapButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        swapButton.addTarget(self, action: #selector(swapTapped), for: .touchUpInside)

        shutterButton.backgroundColor = .white
        shutterButton.layer.cornerRadius = 34
        shutterButton.layer.borderColor = UIColor.white.cgColor
        shutterButton.layer.borderWidth = 4
        shutterButton.clipsToBounds = true
        shutterButton.addTarget(self, action: #selector(shutterTapped), for: .touchUpInside)

        let topStack = UIStackView(arrangedSubviews: [qualityControl, swapButton])
        topStack.axis = .horizontal
        topStack.spacing = 10
        topStack.alignment = .center

        let bottomStack = UIStackView(arrangedSubviews: [statusLabel, layoutControl, modeControl, shutterButton])
        bottomStack.axis = .vertical
        bottomStack.spacing = 12
        bottomStack.alignment = .center

        for stack in [topStack, bottomStack] {
            stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
        }
        shutterButton.widthAnchor.constraint(equalToConstant: 68).isActive = true
        shutterButton.heightAnchor.constraint(equalToConstant: 68).isActive = true

        NSLayoutConstraint.activate([
            topStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            topStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bottomStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            bottomStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bottomStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            bottomStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16)
        ])
    }

    // MARK: - 权限与启动

    private func requestPermissionsAndStart() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    guard videoGranted else {
                        self.statusLabel.text = "没有相机权限，请到系统设置里开启"
                        return
                    }
                    guard AVCaptureMultiCamSession.isMultiCamSupported else {
                        self.statusLabel.text = "这台设备不支持双摄同开（需 iPhone XS 及以上机型）"
                        return
                    }
                    guard let engine = DualCamEngine() else {
                        self.statusLabel.text = "引擎初始化失败"
                        return
                    }
                    engine.previewDelegate = self
                    engine.configureSession()
                    engine.startRunning()
                    self.engine = engine
                    self.statusLabel.text = "预览中 · 拖动小窗可以移动它的位置"
                    self.pipFrameView.isHidden = false
                    self.updatePipFrame()
                }
            }
        }
    }

    // MARK: - 控件动作

    @objc private func modeChanged() {
        engine?.mode = (modeControl.selectedSegmentIndex == 0) ? .video : .photo
        updateShutterAppearance()
        statusLabel.text = engine?.mode == .photo ? "拍照模式 · 一次抓拍前后两张" : "视频模式"
    }

    @objc private func layoutChanged() {
        currentLayoutIsPiP = (layoutControl.selectedSegmentIndex == 0)
        applyLayout()
    }

    @objc private func swapTapped() {
        swapMain.toggle()
        applyLayout()
    }

    @objc private func qualityChanged() {
        guard let engine = engine else { return }
        switch qualityControl.selectedSegmentIndex {
        case 0: engine.qualityPreset = .high1080p30
        case 2: engine.qualityPreset = .ultra4K60
        default: engine.qualityPreset = .ultra4K30
        }
        // 重新走一遍配置，让新的格式筛选生效（configureSession 内部会重选格式）
        engine.configureSession()
        statusLabel.text = "画质已切换：\(qualityControl.titleForSegment(at: qualityControl.selectedSegmentIndex) ?? "")"
    }

    private func applyLayout() {
        guard let engine = engine else { return }
        if currentLayoutIsPiP {
            engine.layoutStyle = .pictureInPicture(pipRectNormalized: pipRect, swapMain: swapMain)
            pipFrameView.isHidden = false
        } else {
            engine.layoutStyle = .splitVertical(swapMain: swapMain)
            pipFrameView.isHidden = true
        }
        updatePipFrame()
    }

    private func updateShutterAppearance() {
        if engine?.mode == .photo {
            shutterButton.backgroundColor = .white
            shutterButton.layer.cornerRadius = 34
        } else {
            shutterButton.backgroundColor = isRecording ? .systemRed : .white
            shutterButton.layer.cornerRadius = isRecording ? 10 : 34
        }
    }

    @objc private func shutterTapped() {
        guard let engine = engine else { return }
        if engine.mode == .photo {
            capturePhoto(engine: engine)
        } else {
            toggleRecording(engine: engine)
        }
    }

    private func capturePhoto(engine: DualCamEngine) {
        photoCoordinator.begin(expectedCount: 2) { [weak self] dataList in
            var saved = 0
            for data in dataList {
                PhotoCaptureCoordinator.savePhoto(data: data) { ok in
                    if ok { saved += 1 }
                    DispatchQueue.main.async {
                        self?.statusLabel.text = "已保存 \(saved) 张照片到相册"
                    }
                }
            }
            if dataList.isEmpty {
                DispatchQueue.main.async {
                    self?.statusLabel.text = "抓拍失败，没有拿到照片数据"
                }
            }
        }
        engine.captureDualPhoto(delegate: photoCoordinator)
    }

    private func toggleRecording(engine: DualCamEngine) {
        if isRecording {
            engine.stopRecording { [weak self] result in
                DispatchQueue.main.async {
                    self?.isRecording = false
                    self?.updateShutterAppearance()
                }
                switch result {
                case .success(let url):
                    PhotoCaptureCoordinator.saveVideo(fileURL: url) { ok in
                        DispatchQueue.main.async {
                            self?.statusLabel.text = ok ? "视频已保存到相册" : "视频保存失败（相册权限？）"
                        }
                    }
                case .failure(let error):
                    DispatchQueue.main.async {
                        self?.statusLabel.text = "录制失败：\(error.localizedDescription)"
                    }
                }
            }
        } else {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("DualCam-\(UUID().uuidString).mov")
            do {
                try engine.startRecording(to: url)
                isRecording = true
                updateShutterAppearance()
                statusLabel.text = "录制中…"
            } catch {
                statusLabel.text = "无法开始录制：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 拖动小窗

    @objc private func handlePipDrag(_ gesture: UIPanGestureRecognizer) {
        guard currentLayoutIsPiP, engine != nil else { return }
        let point = gesture.location(in: previewView)
        let normalized = previewView.imageNormalizedPoint(from: point)

        switch gesture.state {
        case .began:
            // 只有手指落在小窗内才开始拖动
            if pipRect.contains(normalized) {
                dragOffset = CGPoint(x: normalized.x - pipRect.minX, y: normalized.y - pipRect.minY)
                pipFrameView.layer.borderColor = UIColor.systemYellow.cgColor
            } else {
                dragOffset = nil
            }
        case .changed:
            guard let offset = dragOffset else { return }
            var newRect = pipRect
            newRect.origin.x = min(max(normalized.x - offset.x, 0), 1 - newRect.width)
            newRect.origin.y = min(max(normalized.y - offset.y, 0), 1 - newRect.height)
            pipRect = newRect
            applyLayout()
        case .ended, .cancelled, .failed:
            dragOffset = nil
            pipFrameView.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        default:
            break
        }
    }

    private func updatePipFrame() {
        guard currentLayoutIsPiP else { return }
        pipFrameView.frame = previewView.viewRect(fromImageNormalized: pipRect)
    }
}

// MARK: - 预览帧回调

extension ViewController: DualCamPreviewDelegate {
    func dualCamEngine(_ engine: DualCamEngine, didOutputPreviewPixelBuffer pixelBuffer: CVPixelBuffer) {
        previewView.display(pixelBuffer: pixelBuffer)
    }
}
