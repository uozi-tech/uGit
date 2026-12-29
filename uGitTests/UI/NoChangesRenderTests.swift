import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

/// 把「没有本地改动」页的版式（`NoChangesContent`，不碰模型）在几种状态 / 栏宽 / 外观下渲染成 2x PNG，
/// 改版式时拿来过目。默认跳过；设 `UGIT_NO_CHANGES_RENDER_OUT=<输出目录>`（经 xcodebuild 的 `TEST_RUNNER_`
/// 前缀传进宿主进程）才跑：
///
///     TEST_RUNNER_UGIT_NO_CHANGES_RENDER_OUT=/tmp/out xcodebuild … test \
///         -only-testing:uGitTests/UITests/NoChangesRender
nonisolated enum NoChangesRenderConfig {
    static let output = ProcessInfo.processInfo.environment["UGIT_NO_CHANGES_RENDER_OUT"]
}

extension UITests {
    @Suite("没有本地改动：版式渲染", .enabled(if: NoChangesRenderConfig.output != nil))
    struct NoChangesRender {
        struct Scenario {
            var name: String
            var summary: String
            var suggestions: [NoChangesSuggestion]
            var recent: NoChangesRecentCommits
            var branch: String?
        }

        static func commits() -> [GitCommit] {
            let subjects = [
                "储藏入口重做：统一走「储藏改动」弹窗",
                "PR 详情栏：CI 撑满栏宽、整行可点",
                "fix(diff): 首次加载预读新侧全文（≤1 MB），已到文件末尾时不再显示「后面还有内容」",
                "仓库下拉加搜索并修掉空白行",
                "配置页：点结尾换行后的空行能放光标",
            ]
            let authors = ["Jacky", "renovate[bot]", "Lin Wei", "Jacky", "Mio"]
            let ages: [TimeInterval] = [180, 3_900, 26 * 3_600, 3 * 86_400, 20 * 86_400]
            return subjects.indices.map { index in
                let signature = GitSignature(name: authors[index], email: "a\(index)@example.com",
                                             date: Date().addingTimeInterval(-ages[index]), timeZone: .gmt)
                return GitCommit(sha: CommitFactory.sha(index, salt: 0x3513_42ed &* (index + 3)), parents: [CommitFactory.sha(index + 1)],
                                 author: signature, committer: signature, refs: [], subject: subjects[index], body: "")
            }
        }

        static var scenarios: [Scenario] {
            let hosted = NoChangesContext.Hosting(platform: "GitHub", defaultBranch: "main", pullRequestsLoaded: true,
                                                  openPullRequest: nil)
            let pullRequest = NoChangesContext(
                branch: "feature/stash-entry", hasCommits: true, hasRemotes: true, syncAction: .fetch, remote: "origin",
                hosting: hosted, editorName: "Zed", webPlatform: "GitHub",
                upstream: "origin/feature/stash-entry", headShortSHA: "351342e")
            let push = NoChangesContext(
                branch: "main", hasCommits: true, hasRemotes: true, syncAction: .push(ahead: 2), remote: "origin",
                editorName: "Visual Studio Code", webPlatform: "Gitea",
                stash: .init(count: 2, message: "重构登录页"), upstream: "origin/main", headShortSHA: "351342e")
            let local = NoChangesContext(
                branch: "main", hasCommits: true, hasRemotes: false, syncAction: nil, remote: nil, headShortSHA: "351342e")
            let empty = NoChangesContext(branch: "main", hasCommits: false, hasRemotes: false, syncAction: nil, remote: nil)
            func scenario(_ name: String, _ context: NoChangesContext, commits: Int) -> Scenario {
                Scenario(name: name, summary: context.summary, suggestions: context.suggestions,
                         recent: commits > 0 ? .loaded(Array(Self.commits().prefix(commits))) : .hidden, branch: context.branch)
            }
            return [
                scenario("pr", pullRequest, commits: 5),
                scenario("push", push, commits: 5),
                scenario("local", local, commits: 2),
                scenario("empty", empty, commits: 0),
            ]
        }

        /// 更改页右栏的几种大小：反馈截图里那一栏（约 830×450）、高窗口、窄栏、矮窗口。
        static let sizes: [(name: String, size: NSSize)] = [
            ("wide", NSSize(width: 830, height: 450)),
            ("tall", NSSize(width: 830, height: 760)),
            ("narrow", NSSize(width: 400, height: 620)),
            ("short", NSSize(width: 620, height: 300)),
        ]

        @Test("渲染成 PNG（light / dark × 状态 × 栏大小）")
        func render() async throws {
            let root = URL(fileURLWithPath: try #require(NoChangesRenderConfig.output), isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for scenario in Self.scenarios {
                for (sizeName, size) in Self.sizes {
                    let view = NoChangesContent(
                        summary: scenario.summary, suggestions: scenario.suggestions, recent: scenario.recent,
                        branch: scenario.branch, isBusy: false, run: { _ in }, openIntegrationSettings: {},
                        openCommit: { _ in }, openHistory: {}
                    )
                    .background(UD.panel)
                    let window = await UIProbe.mount(view, size: size)
                    defer { UIProbe.close(window) }
                    let content = try #require(window.contentView)
                    for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                        window.appearance = NSAppearance(named: appearance)
                        await UIProbe.settle(250)
                        content.layoutSubtreeIfNeeded()
                        content.displayIfNeeded()
                        let rep = try #require(NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                        rep.size = size
                        content.cacheDisplay(in: content.bounds, to: rep)
                        let file = root.appendingPathComponent("\(scenario.name)-\(sizeName)-\(appearanceName).png")
                        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
                    }
                }
            }
        }
    }
}
