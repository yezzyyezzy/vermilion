// swift-tools-version:5.10
import PackageDescription

var targets: [Target] = [
    .target(name: "ZhupiCore"),
    .executableTarget(name: "zhupi", dependencies: ["ZhupiCore"]),
    .testTarget(name: "ZhupiCoreTests", dependencies: ["ZhupiCore"]),
]

// 界面只能在 Mac 上编译。其余部分在 Linux 上也能编译和测试。
#if os(macOS)
targets.append(.executableTarget(name: "ZhupiApp", dependencies: ["ZhupiCore"]))
#else
targets.append(.executableTarget(name: "zhupi-harness", dependencies: ["ZhupiCore"]))
#endif

let package = Package(name: "Zhupi", platforms: [.macOS(.v14)], targets: targets)
