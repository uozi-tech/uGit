// swift-tools-version: 6.2

import PackageDescription

/// GitGraphKit：Git Graph 的纯逻辑层（布局、几何、配色、过滤），不含任何 UI。
///
/// 不依赖 GitKit：调用方把提交转成 `GraphCommitInput` 再交给这里。
let package = Package(
    name: "GitGraphKit",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "GitGraphKit", targets: ["GitGraphKit"]),
    ],
    targets: [
        .target(name: "GitGraphKit"),
        .testTarget(
            name: "GitGraphKitTests",
            dependencies: ["GitGraphKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
