// swift-tools-version: 6.2

import PackageDescription

/// CommitMessageKit：AI 生成提交信息的纯逻辑层。
///
/// - 提示词：系统 / 用户提示词（逐字移植 Electron 版 `ai-store.ts`）、随机 tag 包裹 diff 与仓库规则防注入。
/// - 解析：`CommitMessageParser`（移植 `commit-message.ts` 的 `parseAICommitMessage`）。
/// - 请求整形：OpenAI 兼容 / Anthropic 两种协议的请求体、端点、请求头与回复取文本，均关闭 thinking。
///
/// 不做网络：真正发请求由 uAppKit 的传输层负责。
let package = Package(
    name: "CommitMessageKit",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "CommitMessageKit", targets: ["CommitMessageKit"]),
    ],
    targets: [
        .target(name: "CommitMessageKit"),
        .testTarget(
            name: "CommitMessageKitTests",
            dependencies: ["CommitMessageKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
