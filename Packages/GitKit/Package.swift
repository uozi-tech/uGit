// swift-tools-version: 6.2

import PackageDescription

/// GitKit：uGit 的 git 引擎层。纯逻辑、不含任何 UI，可以脱离 App 单独 `swift test`。
///
/// - `GitKit`：`GitRunner`（Process 封装）、各命令输出的解析器、类型化操作层。
/// - `GitKitTestSupport`：`TemporaryRepository` 临时仓库夹具，供本包测试和 App 测试共用。
///   只依赖 Foundation，不引入测试框架，所以 App 的测试 target 也能直接链。
let package = Package(
    name: "GitKit",
    platforms: [
        // App 本身要 macOS 26；内核还单独给 tolo 用，`Mutex` 要 15。
        .macOS(.v15),
    ],
    products: [
        .library(name: "GitKit", targets: ["GitKit"]),
        .library(name: "GitKitTestSupport", targets: ["GitKitTestSupport"]),
        .executable(name: "ugit-core", targets: ["ugit-core"]),
    ],
    dependencies: [
        // 只给 ugit-core 用（PR）；GitKit 本身不依赖它。
        .package(path: "../HostingKit"),
    ],
    targets: [
        .target(name: "GitKit"),
        .target(name: "GitKitTestSupport", dependencies: ["GitKit"]),
        // 给 tolo 这类非 Swift 程序调用的命令行外壳，输出 JSON，见 docs/ugit-core.md。
        .executableTarget(name: "ugit-core", dependencies: ["GitKit", .product(name: "HostingKit", package: "HostingKit")]),
        .testTarget(
            name: "GitKitTests",
            dependencies: ["GitKit", "GitKitTestSupport"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
