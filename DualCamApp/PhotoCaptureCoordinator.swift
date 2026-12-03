import Foundation
import AVFoundation
import Photos
import UIKit

/// 双摄拍照协调器：同时接收后置与前置两路 AVCapturePhotoOutput 的结果，
/// 两张都到齐后回调，并负责保存到系统相册。
final class PhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {

    private var expectedCount = 0
    private var finishedCount = 0
    private var receivedData: [Data] = []
    private var completion: (([Data]) -> Void)?

    /// 开始一次双摄抓拍：期望收到 expectedCount 张照片后触发 completion
    func begin(expectedCount: Int, completion: @escaping ([Data]) -> Void) {
        self.expectedCount = expectedCount
        self.finishedCount = 0
        self.receivedData = []
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        finishedCount += 1
        if let data = photo.fileDataRepresentation() {
            receivedData.append(data)
        }
        if finishedCount >= expectedCount {
            let result = receivedData
            let callback = completion
            completion = nil
            receivedData = []
            finishedCount = 0
            expectedCount = 0
            callback?(result)
        }
    }

    // MARK: - 保存到相册

    static func savePhoto(data: Data, completion: ((Bool) -> Void)? = nil) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion?(false)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, _ in
                completion?(success)
            }
        }
    }

    static func saveVideo(fileURL: URL, completion: ((Bool) -> Void)? = nil) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion?(false)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: fileURL, options: nil)
            } completionHandler: { success, _ in
                completion?(success)
            }
        }
    }
}
