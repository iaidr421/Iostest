import AVFoundation
import Foundation

/// 无声音频后台保活：控制器 App 切到后台后 iOS 不再冻结它
final class KeepAlive {
    static let shared = KeepAlive()
    private var player: AVAudioPlayer?

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)

        if player == nil {
            player = try AVAudioPlayer(contentsOf: Self.silenceURL())
        }
        player?.numberOfLoops = -1
        player?.volume = 0.01
        player?.play()
    }

    func stop() {
        player?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 运行时生成 1 秒 8kHz 8bit 单声道静音 WAV
    private static func silenceURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence.wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            let sampleRate = 8000
            let dataSize = sampleRate
            var data = Data()

            func appendU16(_ v: UInt16) {
                withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
            }
            func appendU32(_ v: UInt32) {
                withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
            }

            data.append("RIFF".data(using: .ascii)!)
            appendU32(UInt32(36 + dataSize))
            data.append("WAVE".data(using: .ascii)!)
            data.append("fmt ".data(using: .ascii)!)
            appendU32(16)
            appendU16(1)                      // PCM
            appendU16(1)                      // 单声道
            appendU32(UInt32(sampleRate))
            appendU32(UInt32(sampleRate))     // byteRate
            appendU16(1)                      // blockAlign
            appendU16(8)                      // bits per sample
            data.append("data".data(using: .ascii)!)
            appendU32(UInt32(dataSize))
            data.append(Data(count: dataSize))

            try? data.write(to: url)
        }
        return url
    }
}
