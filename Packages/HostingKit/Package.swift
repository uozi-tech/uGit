// swift-tools-version: 6.2

import PackageDescription

/// HostingKit：uGit 的托管平台层（GitHub.com、GitHub Enterprise、Gitea）。
/// 纯逻辑、不含任何 UI，可以脱离 App 单独 `swift test`。
///
/// - `HostingKit`：端点 / 账号 / 仓库 / PR / CI 状态模型，`GitHubClient`、`GiteaClient`，
///   GitHub OAuth 设备码流程、Gitea OAuth2（PKCE + 本机回环回调）与 token 续期，remote → 账号匹配，头像候选解析。
/// - 网络统一走可注入的 `HTTPTransport`，测试用 `URLProtocol` 桩，不发真实请求。
/// - token 只作为值传入；存储（Keychain）是 App 的事。
/// - 也给 ugit-core 用（Mac 与 Linux）：Linux 上没有登录、头像和自带的网络传输，网络由调用方提供。
let package = Package(
    name: "HostingKit",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "HostingKit", targets: ["HostingKit"]),
    ],
    targets: [
        .target(name: "HostingKit"),
        .testTarget(
            name: "HostingKitTests",
            dependencies: ["HostingKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
