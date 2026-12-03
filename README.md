# 双摄相机 DualCamApp

基于 `DualCamEngine`（AVCaptureMultiCamSession 前后双摄同开）的完整 iOS App 工程：
Metal 自定义 Shader 单次合成（画中画圆角小窗 + 边框 / 上下分屏 / 可选 LUT）、HEVC 高画质录制、双摄抓拍、MTKView 实时预览、小窗可拖动。

## 文件结构

| 文件 | 作用 |
|---|---|
| `DualCamEngine.swift` | 核心引擎：多摄会话、格式筛选、拍照、HEVC 录制、热保护（你提供的代码，合成功能已升级为 Metal Shader，CI 路径保留为回退） |
| `MetalCompositor.swift` | 自定义 Metal 合成器：一次全屏绘制完成双路 aspect-fill 合成、圆角 SDF 裁剪、描边、可选 2D LUT（512×512，8×8×64） |
| `MetalPreviewView.swift` | MTKView 预览视图，含 aspect-fill 坐标换算（供拖动小窗用） |
| `ViewController.swift` | 主界面：模式/版面/画质切换、交换主副、快门/录制、拖动小窗更新 `pipRectNormalized` |
| `PhotoCaptureCoordinator.swift` | 双摄拍照回调收集 + 保存照片/视频到相册 |
| `AppDelegate.swift` / `SceneDelegate.swift` | 纯代码启动，无 Storyboard |
| `Info.plist` | 已含 `NSCameraUsageDescription`、`NSMicrophoneUsageDescription`、`NSPhotoLibraryAddUsageDescription` |

## 运行要求

- **真机**：iPhone XS / XR 及以上（A12+，支持 MultiCam）；模拟器没有多摄，会直接提示不支持
- Xcode 15+，iOS 17+
- 免费 Apple ID 即可真机调试（个人团队签名，装到自己手机上有效期 7 天）

## 在 Xcode 里打开

1. 解压后双击 `DualCamApp.xcodeproj`
2. 选中项目 → Target `DualCamApp` → Signing & Capabilities → Team 选你的 Apple ID（Bundle ID 已设为 `com.sy.dualcam`，冲突就改成你自己的）
3. 连上 iPhone，选它为运行目标，点 Run
4. 首次运行按提示允许相机/麦克风/相册权限

> 万一工程文件打不开：新建一个 iOS App 工程（UIKit、Storyboard 不勾），把 `DualCamApp` 文件夹里的 7 个 `.swift` 和 `Info.plist` 拖进去，删掉模板自带的 ViewController/AppDelegate/SceneDelegate/Info.plist 即可，效果一样。

## 导出 IPA

IPA 必须在 Mac 上用 Xcode 签名导出，我（云端 Linux 环境）没法直接编译签名：

- **付费开发者账号**：Xcode → Product → Archive → Distribute App → Development / Ad Hoc → 导出 `.ipa`，可装任意已注册设备，有效期 1 年
- **免费 Apple ID**：没有 Archive 导出 IPA 的通道，但 Run 直接装到自己手机完全够用（7 天重签一次）；或把 Archive 出的 `.app` 用侧载工具（AltStore / SideStore）打包安装

## 使用说明

- 顶部：画质三档（1080p / 4K30 / 4K60），切换后自动重新配置格式；「交换主副」互换主画面与小窗
- 中部版面：画中画 / 上下分屏；画中画模式下**直接拖动小窗**即可移动位置（白色边框是小窗位置示意）
- 底部：视频/拍照模式切换，大圆钮拍照或开始/停止录制；照片（前后各一张）和视频都会存入系统相册
- 发热保护：系统热状态到 serious/critical 时引擎会自动降到 1080p30

## 已知注意点

- 4K60 多摄带宽极高：引擎里已对前置降档（1080p30），部分机型可能仍无满足条件的 MultiCam 格式，此时 `selectFormat` 返回 nil、保持设备默认格式，不会崩溃
- 换 LUT：把 512×512 的标准 2D LUT 图转成 `CGImage` 后调用 `engine.setCompositorLUT(image)`；传 nil 恢复直通
- 预览合成分辨率固定 1080×1920（省电），录制按所选画质档位的 `outputSize` 输出，两者互不影响
