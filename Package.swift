// swift-tools-version:5.9
import PackageDescription

// 平台无关协议层（信封、签名、seq 窗口、二进制帧、重连策略）以 SwiftPM 包形式维护：
// 同一批源文件既被 JwhApp.xcodeproj 的 App target 直接编译，也能在 macOS 上用 `swift test` 单测。
let package = Package(
    name: "Emm2Core",
    platforms: [
        .iOS(.v15),
        .macOS(.v12)
    ],
    products: [
        .library(name: "Emm2Core", targets: ["Emm2Core"])
    ],
    targets: [
        .target(
            name: "Emm2Core",
            path: "Sources/Emm2Core"
        ),
        .testTarget(
            name: "Emm2CoreTests",
            dependencies: ["Emm2Core"],
            path: "Tests/Emm2CoreTests"
        )
    ]
)
