import AppKit
import SwiftUI
import Testing
@testable import uGit

/// 渲染探针（平时跳过）：量一份真实 PR 正文的解析 / 首次布局 / 懒加载首屏耗时，排查「点开 PR 要等」用。
/// `TEST_RUNNER_MD_PROBE_FILE=<正文.md> xcodebuild test … -only-testing:uGitTests/MarkdownRenderProbe`，
/// 输出以 `MDPROBE` 开头；再加 `TEST_RUNNER_MD_PROBE_LOOP=1` 会循环挂载 12 次并打印 pid，方便 `sample <pid>` 抓栈。
@Suite("Markdown 渲染探针", .enabled(if: ProcessInfo.processInfo.environment["MD_PROBE_FILE"] != nil))
@MainActor
struct MarkdownRenderProbe {
    @Test func measure() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MD_PROBE_FILE"])
        let markdown = try String(contentsOfFile: path, encoding: .utf8)
        let clock = ContinuousClock()
        var parse = Duration.zero
        for _ in 0..<5 { parse += clock.measure { _ = MarkdownDocument(markdown).blocks } }
        let blocks = MarkdownDocument(markdown).blocks
        let window = UIProbe.makeWindow(size: NSSize(width: 820, height: 900), styleMask: [.titled])
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: ScrollView { MarkdownView(markdown: markdown).padding(24).frame(maxWidth: 820) })
        host.frame = NSRect(x: 0, y: 0, width: 820, height: 900)
        let first = clock.measure {
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let textViews = UIProbe.views(of: MarkdownNSTextView.self, in: host).count
        let relayout = clock.measure {
            host.frame.size.width = 700
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        // 拆分：不经 SwiftUI，直接建 400 个 NSTextView + 设内容 + 量尺寸。
        var create = Duration.zero, apply = Duration.zero, fit = Duration.zero
        var views: [MarkdownNSTextView] = []
        for i in 0..<400 {
            var v: MarkdownNSTextView!
            create += clock.measure { v = MarkdownNSTextView() }
            apply += clock.measure { v.apply(.init(source: "[`^1.2.\(i)` → x](https://e.test/\(i))", style: .tableCell(dimmed: false), linkColor: .systemBlue)) }
            fit += clock.measure { _ = v.fittingSize(width: nil) }
            views.append(v)
        }
        print("MDPROBE split create=\(create) apply=\(apply) fit=\(fit)")
        let lazyHost = NSHostingView(rootView: LazyScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { MarkdownBlocks(markdown: markdown) }.padding(24).frame(maxWidth: 820)
        })
        lazyHost.frame = NSRect(x: 0, y: 0, width: 820, height: 900)
        let lazyFirst = clock.measure {
            window.contentView = lazyHost
            lazyHost.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        print("MDPROBE lazy firstLayout=\(lazyFirst) textViews=\(UIProbe.views(of: MarkdownNSTextView.self, in: lazyHost).count)")
        if ProcessInfo.processInfo.environment["MD_PROBE_LOOP"] != nil {
            print("MDPROBE pid=\(ProcessInfo.processInfo.processIdentifier)")
            for _ in 0..<12 {
                let again = NSHostingView(rootView: ScrollView { MarkdownView(markdown: markdown).padding(24).frame(maxWidth: 820) })
                again.frame = NSRect(x: 0, y: 0, width: 820, height: 900)
                window.contentView = again
                again.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        print("MDPROBE blocks=\(blocks.count) textViews=\(textViews) parse×5=\(parse) firstLayout=\(first) relayoutWidth=\(relayout)")
    }
}
