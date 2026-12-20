import AVFoundation
import AVKit
import UIKit

/// 画中画「任务进行中」浮窗（方案 §8.12）。
///
/// 实现要点：
/// - `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` 喂**合成帧**，每秒一帧；
/// - 帧内容（状态文案 + 计时）直接画进位图，不依赖页面渲染；
/// - 只读展示：**不承载「停止任务」按钮**，也不展示余额/账号等敏感信息；
/// - 需要后台音频能力（`UIBackgroundModes = audio`）+ 静音音频保活，与 `SilentAudioKeepAlive` 配套。
final class PiPWindowController: NSObject {
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var frameTimer: Timer?
    private var startedAt: Date?
    private var titleText = "任务进行中"
    private var subtitleText = ""
    private var possibleObservation: NSKeyValueObservation?
    private var pendingStart = false

    /// 用户用系统控件关闭小窗（任务不中断，方案 §8.12）。
    var onUserClosed: (() -> Void)?

    var isActive: Bool {
        pipController?.isPictureInPictureActive == true
    }

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// 创建小窗。返回 false 时调用方应降级为 App 内提示。
    @discardableResult
    func start(in hostView: UIView, title: String, subtitle: String) -> Bool {
        guard PiPWindowController.isSupported else {
            return false
        }

        stop()
        titleText = title
        subtitleText = subtitle
        startedAt = Date()

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = hostView.bounds
        layer.videoGravity = .resizeAspect
        hostView.layer.addSublayer(layer)
        displayLayer = layer

        var timebase: CMTimebase?
        _ = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase = timebase {
            layer.controlTimebase = timebase
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
        }

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller

        // isPictureInPicturePossible 通常要等 layer 开始出帧才变 true。
        pendingStart = true
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] controller, _ in
            guard let self = self, self.pendingStart, controller.isPictureInPicturePossible else { return }
            self.pendingStart = false
            controller.startPictureInPicture()
        }

        enqueueFrame()
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.enqueueFrame()
        }
        return true
    }

    /// 更新文案（任务类型变化时）。
    func update(title: String, subtitle: String) {
        titleText = title
        subtitleText = subtitle
        enqueueFrame()
    }

    func stop() {
        frameTimer?.invalidate()
        frameTimer = nil
        possibleObservation = nil
        pendingStart = false

        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil

        displayLayer?.removeFromSuperlayer()
        displayLayer = nil
        startedAt = nil
    }

    // MARK: - 合成帧

    private func enqueueFrame() {
        guard let layer = displayLayer, let startedAt = startedAt else { return }

        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let size = CGSize(width: 480, height: 270)
        guard let sampleBuffer = PiPWindowController.makeFrame(
            size: size,
            title: titleText,
            subtitle: subtitleText,
            elapsedSeconds: elapsed
        ) else {
            return
        }

        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(sampleBuffer)
    }

    private static func makeFrame(size: CGSize, title: String, subtitle: String, elapsedSeconds: Int) -> CMSampleBuffer? {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let titleAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            let timerAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 46, weight: .bold),
                .foregroundColor: UIColor(red: 0.36, green: 0.86, blue: 0.55, alpha: 1)
            ]
            let subtitleAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20),
                .foregroundColor: UIColor(white: 0.7, alpha: 1)
            ]

            title.draw(at: CGPoint(x: 24, y: 28), withAttributes: titleAttributes)
            formatted(elapsedSeconds).draw(at: CGPoint(x: 24, y: 96), withAttributes: timerAttributes)
            if !subtitle.isEmpty {
                subtitle.draw(at: CGPoint(x: 24, y: 190), withAttributes: subtitleAttributes)
            }
        }

        guard let cgImage = image.cgImage else { return nil }

        let width = Int(size.width)
        let height = Int(size.height)
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let bitmapContext = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        bitmapContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &formatDescription
        )
        guard let format = formatDescription else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMTime(seconds: Double(elapsedSeconds), preferredTimescale: 1000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        return sampleBuffer
    }

    private static func formatted(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let rest = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, rest)
        }
        return String(format: "%02d:%02d", minutes, rest)
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PiPWindowController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        // 小窗已出现，停止「待启动」标记。
        pendingStart = false
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        // 用户用系统控件关闭：任务照常继续，只通知上层提示，不自动重开（方案 §8.12）。
        let closedBySystem = startedAt != nil
        if closedBySystem {
            onUserClosed?()
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pendingStart = false
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension PiPWindowController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        // 只读浮窗：不接受播放控制。
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        // 小窗尺寸变化，下一帧按原尺寸绘制即可（videoGravity 会缩放）。
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        // 只读浮窗：没有可 seek 的媒体时间线，直接回调完成。
        completionHandler()
    }
}
