import Foundation
import UIKit

/// 设备信息快照：App 启动时在主线程采集一次，供 HELLO / DEVICE_LOGIN / 心跳上报使用。
/// （`UIDevice`/`UIScreen` 的属性必须在主线程读取，因此这里把读取集中到 `capture()`。）
struct DeviceSnapshot {
    var model: String
    var osVersion: String
    var deviceName: String
    var screenWidth: Int
    var screenHeight: Int
    var screenScale: Double
    var batteryLevel: Int
    var isCharging: Bool
    var freeDiskMB: Int

    /// HELLO / DEVICE_LOGIN 的 `screen` 字段；宽高为整数、缩放为浮点（对齐服务端 ScreenInfo）。
    var screenJSON: JSONValue {
        .object([
            "width": .int(Int64(screenWidth)),
            "height": .int(Int64(screenHeight)),
            "scale": .double(screenScale)
        ])
    }

    /// 自检摘要（方案 §8.5 可本地展示的部分）。
    func diagnosticsSummary(wdaReady: Bool) -> String {
        [
            "型号 \(model)",
            "系统 iOS \(osVersion)",
            "屏幕 \(screenWidth)×\(screenHeight) @\(screenScale)x",
            "电量 \(batteryLevel)% 充电 \(isCharging ? "是" : "否")",
            "剩余空间 \(freeDiskMB) MB",
            "WDA \(wdaReady ? "就绪" : "未就绪")"
        ].joined(separator: "\n")
    }

    /// 采集设备信息。**必须从主线程调用**（`UIDevice`/`UIScreen` 的属性只在主线程有效），
    /// 因此不带 `@MainActor` 标注，靠调用点约束：`AppEnvironment` 初始化时采集一次。
    static func capture() -> DeviceSnapshot {
        UIDevice.current.isBatteryMonitoringEnabled = true

        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { buffer -> String in
            let bytes = buffer.prefix { $0 != 0 }
            return String(decoding: Array(bytes), as: UTF8.self)
        }

        let bounds = UIScreen.main.bounds
        let level = UIDevice.current.batteryLevel
        let batteryState = UIDevice.current.batteryState

        return DeviceSnapshot(
            model: machine.isEmpty ? "iPhone" : machine,
            osVersion: UIDevice.current.systemVersion,
            deviceName: UIDevice.current.name,
            screenWidth: Int(bounds.width.rounded()),
            screenHeight: Int(bounds.height.rounded()),
            screenScale: Double(UIScreen.main.scale),
            batteryLevel: level >= 0 ? Int((level * 100).rounded()) : -1,
            isCharging: batteryState == .charging || batteryState == .full,
            freeDiskMB: DeviceSnapshot.freeDiskMegabytes()
        )
    }

    /// 剩余磁盘（MB），读取失败返回 -1。
    static func freeDiskMegabytes() -> Int {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage else {
            return -1
        }
        return Int(capacity / (1024 * 1024))
    }
}
