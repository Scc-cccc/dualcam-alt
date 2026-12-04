import UIKit
import AVFoundation
import Photos

/// 主界面（液态玻璃设计稿）：全屏双摄预览 + 玻璃控件。
/// 左上三图标胶囊（闪光灯 / 画幅 / 实况）；右上画中画小窗（可拖动、点按交换主副，黑色细线描边由合成器绘制）；
/// 左下相册缩略图 + 视频/拍照胶囊；中间小号玻璃快门；右下画质胶囊在上、变焦胶囊在下。
final class ViewController: UIViewController {

    private var engine: DualCamEngine?
    private let photoCoordinator = PhotoCaptureCoordinator()

    private let previewView = MetalPreviewView(frame: .zero, device: nil)
    private let pipFrameView = UIView() // 小窗位置示意框（与合成器黑线重合，拖动反馈）

    // 左上胶囊
    private var capsuleView: UIVisualEffectView!
    private let flashButton = UIButton(type: .system)
    private let aspectButton = UIButton(type: .system)
    private let liveButton = UIButton(type: .system)
    private let dualButton = UIButton(type: .system)

    // 顶部状态 / 计时
    private var statusPill: UIVisualEffectView!
    private let statusLabel = UILabel()
    private var statusHideWork: DispatchWorkItem?
    private var timerPill: UIVisualEffectView!
    private let timerLabel = UILabel()
    private var recordTimer: Timer?
    private var recordStartDate: Date?

    // 左下
    private let thumbnailButton = UIButton(type: .custom)
    private let thumbnailImageView = UIImageView()
    private var modePill: UIVisualEffectView!
    private let videoModeButton = UIButton(type: .system)
    private let photoModeButton = UIButton(type: .system)

    // 中间快门
    private var shutterGlass: UIVisualEffectView!
    private let shutterInner = UIView()
    private var shutterInnerW: NSLayoutConstraint!
    private var shutterInnerH: NSLayoutConstraint!

    // 右下
    private var flipPill: UIVisualEffectView!
    private let flipButton = UIButton(type: .system)
    private var qualityPill: UIVisualEffectView!
    private let qualityButton = UIButton(type: .system)
    private var zoomPill: UIVisualEffectView!
    private var zoomButtons: [UIButton] = []

    // 状态
    private var isRecording = false
    private var isPhotoMode = false
    private var swapMain = false
    private var pipRect = CGRect(x: 0.65, y: 0.05, width: 0.30, height: 0.25)
    private var dragOffset: CGPoint?

    private var torchOn = false
    private var photoFlashOn = false

    private let qualityPresets: [(preset: VideoQualityPreset, label: String)] = [
        (.high1080p30, "1080P · 30"),
        (.high1080p60, "1080P · 60"),
        (.ultra4K30, "4K · 30"),
        (.ultra4K60, "4K · 60")
    ]
    private var qualityIndex = 2 // 默认 4K·30，与引擎默认一致

    private let aspectStyles: [(style: AspectStyle, label: String)] = [
        (.full, "9:16"),
        (.ratio4x3, "3:4"),
        (.square, "1:1")
    ]
    private var aspectIndex = 0

    private let zoomFactors: [CGFloat] = [1, 2, 3]
    private var currentZoom: CGFloat = 1
    private var pinchStartZoom: CGFloat = 1

    private var previewConstraints: [NSLayoutConstraint] = []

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

    // MARK: - 玻璃控件工厂

    private func makeGlass(cornerRadius: CGFloat) -> UIVisualEffectView {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            effect = UIGlassEffect(style: .regular)
        } else {
            effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        let v = UIVisualEffectView(effect: effect)
        v.layer.cornerRadius = cornerRadius
        v.layer.masksToBounds = true
        v.layer.borderWidth = 1
        v.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    private func setIcon(_ button: UIButton, symbol: String) {
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
    }

    // MARK: - 界面搭建

    private func setupPreview() {
        previewView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewView)
        applyPreviewLayout()

        pipFrameView.layer.borderColor = UIColor.black.cgColor
        pipFrameView.layer.borderWidth = 1
        pipFrameView.isUserInteractionEnabled = false
        pipFrameView.isHidden = true
        previewView.addSubview(pipFrameView)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePipDrag(_:)))
        previewView.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePreviewTap(_:)))
        tap.require(toFail: pan)
        previewView.addGestureRecognizer(tap)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        previewView.addGestureRecognizer(pinch)
    }

    /// 预览区随画幅变化：9:16 全屏；3:4 / 1:1 时居中成对应比例的画布，周围留黑
    private func applyPreviewLayout() {
        NSLayoutConstraint.deactivate(previewConstraints)
        previewConstraints = []
        let style = aspectStyles[aspectIndex].style
        switch style {
        case .full:
            previewConstraints = [
                previewView.topAnchor.constraint(equalTo: view.topAnchor),
                previewView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                previewView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                previewView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            ]
        case .ratio4x3, .square:
            let ratio: CGFloat = (style == .ratio4x3) ? 4.0 / 3.0 : 1.0
            previewConstraints = [
                previewView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                previewView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                previewView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                previewView.heightAnchor.constraint(equalTo: previewView.widthAnchor, multiplier: ratio)
            ]
        }
        NSLayoutConstraint.activate(previewConstraints)
        view.layoutIfNeeded()
        updatePipFrame()
    }

    private func setupControls() {
        // 左上胶囊：闪光灯 / 画幅 / 实况
        capsuleView = makeGlass(cornerRadius: 22)
        view.addSubview(capsuleView)
        setIcon(flashButton, symbol: "bolt.slash")
        flashButton.addTarget(self, action: #selector(flashTapped), for: .touchUpInside)
        setIcon(aspectButton, symbol: "aspectratio")
        aspectButton.addTarget(self, action: #selector(aspectTapped), for: .touchUpInside)
        setIcon(liveButton, symbol: "livephoto.slash")
        liveButton.addTarget(self, action: #selector(liveTapped), for: .touchUpInside)
        liveButton.alpha = 0.45
        setIcon(dualButton, symbol: "rectangle.on.rectangle")
        dualButton.addTarget(self, action: #selector(dualTapped), for: .touchUpInside)
        for button in [flashButton, aspectButton, liveButton, dualButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            capsuleView.contentView.addSubview(button)
        }
        NSLayoutConstraint.activate([
            capsuleView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            capsuleView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            capsuleView.heightAnchor.constraint(equalToConstant: 44),
            flashButton.leadingAnchor.constraint(equalTo: capsuleView.contentView.leadingAnchor, constant: 6),
            flashButton.centerYAnchor.constraint(equalTo: capsuleView.contentView.centerYAnchor),
            flashButton.widthAnchor.constraint(equalToConstant: 42),
            flashButton.heightAnchor.constraint(equalToConstant: 44),
            aspectButton.leadingAnchor.constraint(equalTo: flashButton.trailingAnchor),
            aspectButton.centerYAnchor.constraint(equalTo: capsuleView.contentView.centerYAnchor),
            aspectButton.widthAnchor.constraint(equalToConstant: 42),
            aspectButton.heightAnchor.constraint(equalToConstant: 44),
            liveButton.leadingAnchor.constraint(equalTo: aspectButton.trailingAnchor),
            liveButton.centerYAnchor.constraint(equalTo: capsuleView.contentView.centerYAnchor),
            liveButton.widthAnchor.constraint(equalToConstant: 42),
            liveButton.heightAnchor.constraint(equalToConstant: 44),
            dualButton.leadingAnchor.constraint(equalTo: liveButton.trailingAnchor),
            dualButton.centerYAnchor.constraint(equalTo: capsuleView.contentView.centerYAnchor),
            dualButton.widthAnchor.constraint(equalToConstant: 42),
            dualButton.heightAnchor.constraint(equalToConstant: 44),
            dualButton.trailingAnchor.constraint(equalTo: capsuleView.contentView.trailingAnchor, constant: -6)
        ])

        // 顶部中央：状态胶囊（短暂出现）与录制计时胶囊
        statusPill = makeGlass(cornerRadius: 14)
        statusPill.alpha = 0
        view.addSubview(statusPill)
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusPill.contentView.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusPill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 64),
            statusPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusPill.heightAnchor.constraint(equalToConstant: 28),
            statusLabel.leadingAnchor.constraint(equalTo: statusPill.contentView.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: statusPill.contentView.trailingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: statusPill.contentView.centerYAnchor)
        ])

        timerPill = makeGlass(cornerRadius: 14)
        timerPill.isHidden = true
        view.addSubview(timerPill)
        timerLabel.textColor = .white
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timerLabel.text = "● 00:00"
        timerLabel.translatesAutoresizingMaskIntoConstraints = false
        timerPill.contentView.addSubview(timerLabel)
        NSLayoutConstraint.activate([
            timerPill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            timerPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            timerPill.heightAnchor.constraint(equalToConstant: 28),
            timerLabel.leadingAnchor.constraint(equalTo: timerPill.contentView.leadingAnchor, constant: 12),
            timerLabel.trailingAnchor.constraint(equalTo: timerPill.contentView.trailingAnchor, constant: -12),
            timerLabel.centerYAnchor.constraint(equalTo: timerPill.contentView.centerYAnchor)
        ])

        // 左下：相册缩略图 + 视频/拍照胶囊
        thumbnailButton.translatesAutoresizingMaskIntoConstraints = false
        thumbnailButton.layer.cornerRadius = 12
        thumbnailButton.layer.masksToBounds = true
        thumbnailButton.layer.borderWidth = 1
        thumbnailButton.layer.borderColor = UIColor.white.withAlphaComponent(0.4).cgColor
        thumbnailButton.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        thumbnailButton.addTarget(self, action: #selector(thumbnailTapped), for: .touchUpInside)
        view.addSubview(thumbnailButton)
        thumbnailImageView.contentMode = .scaleAspectFill
        thumbnailImageView.clipsToBounds = true
        thumbnailImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailImageView.isUserInteractionEnabled = false
        thumbnailButton.addSubview(thumbnailImageView)

        modePill = makeGlass(cornerRadius: 19)
        view.addSubview(modePill)
        for (button, title) in [(videoModeButton, "视频"), (photoModeButton, "拍照")] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
            button.layer.cornerRadius = 15
            button.translatesAutoresizingMaskIntoConstraints = false
            modePill.contentView.addSubview(button)
        }
        videoModeButton.addTarget(self, action: #selector(videoModeTapped), for: .touchUpInside)
        photoModeButton.addTarget(self, action: #selector(photoModeTapped), for: .touchUpInside)
        updateModePill()
        NSLayoutConstraint.activate([
            modePill.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            modePill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            modePill.heightAnchor.constraint(equalToConstant: 38),
            videoModeButton.leadingAnchor.constraint(equalTo: modePill.contentView.leadingAnchor, constant: 4),
            videoModeButton.centerYAnchor.constraint(equalTo: modePill.contentView.centerYAnchor),
            videoModeButton.widthAnchor.constraint(equalToConstant: 56),
            videoModeButton.heightAnchor.constraint(equalToConstant: 30),
            photoModeButton.leadingAnchor.constraint(equalTo: videoModeButton.trailingAnchor, constant: 2),
            photoModeButton.centerYAnchor.constraint(equalTo: modePill.contentView.centerYAnchor),
            photoModeButton.widthAnchor.constraint(equalToConstant: 56),
            photoModeButton.heightAnchor.constraint(equalToConstant: 30),
            photoModeButton.trailingAnchor.constraint(equalTo: modePill.contentView.trailingAnchor, constant: -4),
            thumbnailButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            thumbnailButton.bottomAnchor.constraint(equalTo: modePill.topAnchor, constant: -10),
            thumbnailButton.widthAnchor.constraint(equalToConstant: 52),
            thumbnailButton.heightAnchor.constraint(equalToConstant: 52),
            thumbnailImageView.leadingAnchor.constraint(equalTo: thumbnailButton.leadingAnchor),
            thumbnailImageView.trailingAnchor.constraint(equalTo: thumbnailButton.trailingAnchor),
            thumbnailImageView.topAnchor.constraint(equalTo: thumbnailButton.topAnchor),
            thumbnailImageView.bottomAnchor.constraint(equalTo: thumbnailButton.bottomAnchor)
        ])

        // 中间：小号玻璃快门
        shutterGlass = makeGlass(cornerRadius: 32)
        view.addSubview(shutterGlass)
        let shutterTap = UIButton(type: .custom)
        shutterTap.translatesAutoresizingMaskIntoConstraints = false
        shutterTap.addTarget(self, action: #selector(shutterTapped), for: .touchUpInside)
        shutterGlass.contentView.addSubview(shutterTap)
        shutterInner.isUserInteractionEnabled = false
        shutterInner.translatesAutoresizingMaskIntoConstraints = false
        shutterGlass.contentView.addSubview(shutterInner)
        shutterInnerW = shutterInner.widthAnchor.constraint(equalToConstant: 26)
        shutterInnerH = shutterInner.heightAnchor.constraint(equalToConstant: 26)
        NSLayoutConstraint.activate([
            shutterGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shutterGlass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            shutterGlass.widthAnchor.constraint(equalToConstant: 64),
            shutterGlass.heightAnchor.constraint(equalToConstant: 64),
            shutterTap.leadingAnchor.constraint(equalTo: shutterGlass.contentView.leadingAnchor),
            shutterTap.trailingAnchor.constraint(equalTo: shutterGlass.contentView.trailingAnchor),
            shutterTap.topAnchor.constraint(equalTo: shutterGlass.contentView.topAnchor),
            shutterTap.bottomAnchor.constraint(equalTo: shutterGlass.contentView.bottomAnchor),
            shutterInner.centerXAnchor.constraint(equalTo: shutterGlass.contentView.centerXAnchor),
            shutterInner.centerYAnchor.constraint(equalTo: shutterGlass.contentView.centerYAnchor),
            shutterInnerW,
            shutterInnerH
        ])
        updateShutterAppearance()

        // 右下：画质胶囊（上）+ 变焦胶囊（下）
        qualityPill = makeGlass(cornerRadius: 17)
        view.addSubview(qualityPill)
        qualityButton.setTitle(qualityPresets[qualityIndex].label, for: .normal)
        qualityButton.setTitleColor(.white, for: .normal)
        qualityButton.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
        qualityButton.translatesAutoresizingMaskIntoConstraints = false
        qualityButton.addTarget(self, action: #selector(qualityTapped), for: .touchUpInside)
        qualityPill.contentView.addSubview(qualityButton)

        zoomPill = makeGlass(cornerRadius: 17)
        view.addSubview(zoomPill)
        for (index, factor) in zoomFactors.enumerated() {
            let button = UIButton(type: .system)
            button.setTitle("\(Int(factor))x", for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 13.5, weight: .semibold)
            button.layer.cornerRadius = 13
            button.translatesAutoresizingMaskIntoConstraints = false
            button.tag = index
            button.addTarget(self, action: #selector(zoomTapped(_:)), for: .touchUpInside)
            zoomPill.contentView.addSubview(button)
            zoomButtons.append(button)
        }
        updateZoomPill()

        // 右下竖列最上方：前后摄像头切换圆钮（双摄时=主副画面互换，单摄时=切换摄像头）
        flipPill = makeGlass(cornerRadius: 22)
        view.addSubview(flipPill)
        setIcon(flipButton, symbol: "arrow.triangle.2.circlepath.camera")
        flipButton.addTarget(self, action: #selector(flipTapped), for: .touchUpInside)
        flipButton.translatesAutoresizingMaskIntoConstraints = false
        flipPill.contentView.addSubview(flipButton)
        NSLayoutConstraint.activate([
            flipPill.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            flipPill.bottomAnchor.constraint(equalTo: qualityPill.topAnchor, constant: -10),
            flipPill.widthAnchor.constraint(equalToConstant: 44),
            flipPill.heightAnchor.constraint(equalToConstant: 44),
            flipButton.leadingAnchor.constraint(equalTo: flipPill.contentView.leadingAnchor),
            flipButton.trailingAnchor.constraint(equalTo: flipPill.contentView.trailingAnchor),
            flipButton.topAnchor.constraint(equalTo: flipPill.contentView.topAnchor),
            flipButton.bottomAnchor.constraint(equalTo: flipPill.contentView.bottomAnchor),
            zoomPill.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            zoomPill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            zoomPill.heightAnchor.constraint(equalToConstant: 34),
            qualityPill.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            qualityPill.bottomAnchor.constraint(equalTo: zoomPill.topAnchor, constant: -10),
            qualityPill.heightAnchor.constraint(equalToConstant: 34),
            qualityButton.leadingAnchor.constraint(equalTo: qualityPill.contentView.leadingAnchor, constant: 14),
            qualityButton.trailingAnchor.constraint(equalTo: qualityPill.contentView.trailingAnchor, constant: -14),
            qualityButton.centerYAnchor.constraint(equalTo: qualityPill.contentView.centerYAnchor)
        ])
        for (index, button) in zoomButtons.enumerated() {
            NSLayoutConstraint.activate([
                button.centerYAnchor.constraint(equalTo: zoomPill.contentView.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 40),
                button.heightAnchor.constraint(equalToConstant: 26)
            ])
            if index == 0 {
                button.leadingAnchor.constraint(equalTo: zoomPill.contentView.leadingAnchor, constant: 4).isActive = true
            } else {
                button.leadingAnchor.constraint(equalTo: zoomButtons[index - 1].trailingAnchor, constant: 2).isActive = true
            }
            if index == zoomButtons.count - 1 {
                button.trailingAnchor.constraint(equalTo: zoomPill.contentView.trailingAnchor, constant: -4).isActive = true
            }
        }
    }

    // MARK: - 权限与启动

    private func requestPermissionsAndStart() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    guard videoGranted else {
                        self.showStatus("没有相机权限，请到系统设置里开启")
                        return
                    }
                    guard AVCaptureMultiCamSession.isMultiCamSupported else {
                        self.showStatus("这台设备不支持双摄同开")
                        return
                    }
                    let engine = DualCamEngine()
                    engine.previewDelegate = self
                    engine.configureSession()
                    engine.startRunning()
                    self.engine = engine
                    self.pipFrameView.isHidden = false
                    self.updatePipFrame()
                    self.refreshThumbnail()
                }
            }
        }
    }

    // MARK: - 状态提示

    private func showStatus(_ text: String) {
        statusLabel.text = text
        statusHideWork?.cancel()
        UIView.animate(withDuration: 0.25) { self.statusPill.alpha = 1 }
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.4) { self?.statusPill.alpha = 0 }
        }
        statusHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    // MARK: - 模式 / 画质 / 画幅 / 闪光 / 实况

    private func updateModePill() {
        for (button, isVideo) in [(videoModeButton, true), (photoModeButton, false)] {
            let selected = (isVideo != isPhotoMode)
            button.backgroundColor = selected ? UIColor.white.withAlphaComponent(0.85) : .clear
            button.setTitleColor(selected ? .black : .white, for: .normal)
        }
    }

    @objc private func videoModeTapped() { setPhotoMode(false) }
    @objc private func photoModeTapped() { setPhotoMode(true) }

    private func setPhotoMode(_ photo: Bool) {
        guard isPhotoMode != photo else { return }
        isPhotoMode = photo
        engine?.mode = photo ? .photo : .video
        if photo, torchOn {
            _ = engine?.setTorch(on: false)
            torchOn = false
        }
        updateModePill()
        updateShutterAppearance()
        updateFlashIcon()
    }

    @objc private func dualTapped() {
        guard let engine = engine else { return }
        guard !isRecording else {
            showStatus("录制中不能开关双摄，先停录")
            return
        }
        engine.dualModeEnabled.toggle()
        updateDualIcon()
        showStatus(engine.dualModeEnabled ? "双摄模式开" : "双摄关，单摄拍摄")
    }

    @objc private func flipTapped() {
        guard let engine = engine else { return }
        guard !isRecording else {
            showStatus("录制中不能切换摄像头，先停录")
            return
        }
        if engine.dualModeEnabled {
            swapMain.toggle()
            applyLayout()
            showStatus(swapMain ? "前置为主画面" : "后置为主画面")
        } else {
            engine.singleCameraPosition = (engine.singleCameraPosition == .back) ? .front : .back
            showStatus(engine.singleCameraPosition == .back ? "已切换到后置摄像头" : "已切换到前置摄像头")
        }
    }

    private func updateDualIcon() {
        guard let engine = engine else { return }
        dualButton.alpha = engine.dualModeEnabled ? 1.0 : 0.45
    }

    @objc private func qualityTapped() {
        guard let engine = engine else { return }
        // 录制中换画质会中途改相机格式，与写入器画布脱节：先拦住，停录后再换。
        guard !isRecording else {
            showStatus("录制中不能换画质，先停录")
            return
        }
        qualityIndex = (qualityIndex + 1) % qualityPresets.count
        let item = qualityPresets[qualityIndex]
        engine.qualityPreset = item.preset
        qualityButton.setTitle(item.label, for: .normal)
        engine.configureSession()
        showStatus("画质：\(item.label)")
    }

    @objc private func aspectTapped() {
        guard let engine = engine else { return }
        aspectIndex = (aspectIndex + 1) % aspectStyles.count
        let item = aspectStyles[aspectIndex]
        engine.aspectStyle = item.style
        applyPreviewLayout()
        showStatus("画幅：\(item.label)")
    }

    private func updateFlashIcon() {
        let on = isPhotoMode ? photoFlashOn : torchOn
        setIcon(flashButton, symbol: on ? "bolt.fill" : "bolt.slash")
        flashButton.tintColor = on ? .systemYellow : .white
    }

    @objc private func flashTapped() {
        guard let engine = engine else { return }
        if isPhotoMode {
            photoFlashOn.toggle()
            engine.photoFlashOn = photoFlashOn
            showStatus(photoFlashOn ? "闪光灯开（后置）" : "闪光灯关")
        } else {
            let target = !torchOn
            if engine.setTorch(on: target) {
                torchOn = target
                showStatus(torchOn ? "手电筒开" : "手电筒关")
            } else {
                showStatus("当前模式下手电筒不可用")
            }
        }
        updateFlashIcon()
    }

    @objc private func liveTapped() {
        // 多摄会话下 AVCapturePhotoOutput 的实况照片被系统关闭（isLivePhotoSupported 为 false），如实提示，不做假开关
        if engine?.isLivePhotoSupported == true {
            showStatus("实况照片在双摄合成下暂不可用")
        } else {
            showStatus("双摄同开时系统不支持实况照片")
        }
    }

    // MARK: - 变焦

    private func updateZoomPill() {
        for (index, button) in zoomButtons.enumerated() {
            let selected = abs(currentZoom - zoomFactors[index]) < 0.05
            button.backgroundColor = selected ? UIColor.white.withAlphaComponent(0.85) : .clear
            button.setTitleColor(selected ? .black : .white, for: .normal)
        }
    }

    @objc private func zoomTapped(_ sender: UIButton) {
        currentZoom = zoomFactors[sender.tag]
        engine?.setZoomFactor(currentZoom)
        updateZoomPill()
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartZoom = currentZoom
        case .changed:
            currentZoom = min(max(pinchStartZoom * gesture.scale, 1), 6)
            engine?.setZoomFactor(currentZoom)
            updateZoomPill()
        default:
            break
        }
    }

    // MARK: - 快门：拍照 / 录制

    private func updateShutterAppearance() {
        if isPhotoMode {
            shutterInner.backgroundColor = .white
            shutterInner.layer.cornerRadius = 23
            shutterInnerW.constant = 46
            shutterInnerH.constant = 46
        } else if isRecording {
            shutterInner.backgroundColor = .systemRed
            shutterInner.layer.cornerRadius = 6
            shutterInnerW.constant = 26
            shutterInnerH.constant = 26
        } else {
            shutterInner.backgroundColor = .systemRed
            shutterInner.layer.cornerRadius = 13
            shutterInnerW.constant = 26
            shutterInnerH.constant = 26
        }
    }

    @objc private func shutterTapped() {
        guard let engine = engine else { return }
        if isPhotoMode {
            capturePhoto(engine: engine)
        } else {
            toggleRecording(engine: engine)
        }
    }

    private func capturePhoto(engine: DualCamEngine) {
        let saveCompletion: ([Data]) -> Void = { [weak self] dataList in
            guard let self = self else { return }
            if dataList.isEmpty {
                DispatchQueue.main.async { self.showStatus("抓拍失败，没有拿到照片数据") }
                return
            }
            var saved = 0
            for data in dataList {
                PhotoCaptureCoordinator.savePhoto(data: data) { ok in
                    if ok { saved += 1 }
                    DispatchQueue.main.async {
                        if saved == dataList.count {
                            self.showStatus("已保存 \(saved) 张照片到相册")
                            self.refreshThumbnail()
                        }
                    }
                }
            }
        }
        if engine.dualModeEnabled {
            photoCoordinator.begin(expectedCount: 2, completion: saveCompletion)
            engine.captureDualPhoto(delegate: photoCoordinator)
        } else {
            photoCoordinator.begin(expectedCount: 1, completion: saveCompletion)
            engine.captureSinglePhoto(position: engine.singleCameraPosition, delegate: photoCoordinator)
        }
    }

    private func toggleRecording(engine: DualCamEngine) {
        if isRecording {
            engine.stopRecording { [weak self] result in
                DispatchQueue.main.async {
                    self?.isRecording = false
                    self?.stopRecordTimer()
                    self?.updateShutterAppearance()
                }
                switch result {
                case .success(let url):
                    PhotoCaptureCoordinator.saveVideo(fileURL: url) { ok in
                        DispatchQueue.main.async {
                            self?.showStatus(ok ? "视频已保存到相册" : "视频保存失败（相册权限？）")
                            if ok { self?.refreshThumbnail() }
                        }
                    }
                case .failure(let error):
                    DispatchQueue.main.async {
                        self?.showStatus("录制失败：\(error.localizedDescription)")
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
                startRecordTimer()
            } catch {
                showStatus("无法开始录制：\(error.localizedDescription)")
            }
        }
    }

    private func startRecordTimer() {
        recordStartDate = Date()
        timerLabel.text = "● 00:00"
        timerPill.isHidden = false
        recordTimer?.invalidate()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, let start = self.recordStartDate else { return }
            let seconds = Int(Date().timeIntervalSince(start))
            self.timerLabel.text = String(format: "● %02d:%02d", seconds / 60, seconds % 60)
        }
    }

    private func stopRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = nil
        recordStartDate = nil
        timerPill.isHidden = true
    }

    // MARK: - 相册缩略图

    private func refreshThumbnail() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard status == .authorized || status == .limited else { return }
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = 1
            let result = PHAsset.fetchAssets(with: options)
            guard let asset = result.firstObject else { return }
            let imageOptions = PHImageRequestOptions()
            imageOptions.deliveryMode = .opportunistic
            imageOptions.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(for: asset,
                                                  targetSize: CGSize(width: 120, height: 120),
                                                  contentMode: .aspectFill,
                                                  options: imageOptions) { image, _ in
                DispatchQueue.main.async {
                    self?.thumbnailImageView.image = image
                }
            }
        }
    }

    @objc private func thumbnailTapped() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url) { [weak self] ok in
            if !ok { self?.showStatus("打不开相册") }
        }
    }

    // MARK: - 小窗手势

    @objc private func handlePreviewTap(_ gesture: UITapGestureRecognizer) {
        guard engine != nil, engine?.dualModeEnabled == true else { return }
        let point = gesture.location(in: previewView)
        let normalized = previewView.imageNormalizedPoint(from: point)
        if pipRect.contains(normalized) {
            swapMain.toggle()
            applyLayout()
        }
    }

    @objc private func handlePipDrag(_ gesture: UIPanGestureRecognizer) {
        guard engine != nil, engine?.dualModeEnabled == true else { return }
        let point = gesture.location(in: previewView)
        let normalized = previewView.imageNormalizedPoint(from: point)

        switch gesture.state {
        case .began:
            if pipRect.contains(normalized) {
                dragOffset = CGPoint(x: normalized.x - pipRect.minX, y: normalized.y - pipRect.minY)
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
        default:
            break
        }
    }

    private func applyLayout() {
        engine?.layoutStyle = .pictureInPicture(pipRectNormalized: pipRect, swapMain: swapMain)
        updatePipFrame()
    }

    private func updatePipFrame() {
        guard engine != nil, previewView.bounds.width > 0 else { return }
        let frame = previewView.viewRect(fromImageNormalized: pipRect)
        pipFrameView.frame = frame
        pipFrameView.layer.cornerRadius = frame.width * 0.08
    }
}

// MARK: - 预览帧回调

extension ViewController: DualCamPreviewDelegate {
    func dualCamEngine(_ engine: DualCamEngine, didOutputPreviewPixelBuffer pixelBuffer: CVPixelBuffer) {
        previewView.display(pixelBuffer: pixelBuffer)
    }
}
