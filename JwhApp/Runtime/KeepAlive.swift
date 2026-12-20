import AVFoundation
import Foundation

/// 静音音频保活（方案 §8.4：静音音频 + `UIBackgroundModes: audio`，参考实现已验证）。
///
/// 仅在前台执行任务时开启；停止任务或 App 进入未执行状态时关闭。
/// 注意：需要真机验证长时间锁屏下 WDA 与脚本是否持续可用（方案 §8.4「锁屏」一项）。
final class SilentAudioKeepAlive {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private(set) var isRunning = false

    func start() {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) else {
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        let frameCount = AVAudioFrameCount(44100)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData else {
            return
        }
        buffer.frameLength = frameCount
        for index in 0..<Int(frameCount) {
            channelData[0][index] = 0
        }

        do {
            try engine.start()
        } catch {
            return
        }

        player.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        player.play()

        self.engine = engine
        self.player = player
        self.isRunning = true
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
