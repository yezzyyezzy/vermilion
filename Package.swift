// swift-tools-version:5.10
import PackageDescription

var targets: [Target] = [
    .target(name: "VermilionCore"),
    .executableTarget(name: "vermilion", dependencies: ["VermilionCore"]),
    .testTarget(name: "VermilionCoreTests", dependencies: ["VermilionCore"]),
]

// 界面只能在 Mac 上编译。其余部分在 Linux 上也能编译和测试。
#if os(macOS)
targets.append(.executableTarget(name: "VermilionApp", dependencies: ["VermilionCore"]))
#else
targets.append(.executableTarget(name: "vermilion-harness", dependencies: ["VermilionCore"]))
#endif

let package = Package(name: "Vermilion", platforms: [.macOS(.v14)], targets: targets)
