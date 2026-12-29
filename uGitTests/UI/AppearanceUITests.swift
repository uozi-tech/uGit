import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 深色模式：同一界面在浅 / 深两种外观下各渲染一次，做亮度统计和取色。
    ///
    /// 不存逐像素基线（字体、系统控件一升级就全红）；判据是「深色下几乎没有亮块、浅色下几乎没有
    /// 暗块」——哪块面板漏了动态色、写死了白底或黑字，都会在另一种外观下变成大片的亮 / 暗像素。
    @Suite("深色模式")
    struct Appearance {
        /// 亮 / 暗像素的上限（占不透明像素）。文字本身就是反差色，会占一点。
        private static let contrastBudget = 0.02

        private func check(_ view: NSView, _ name: String) async {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let stats = UIProbe.luminance(await UIProbe.render(view, appearance: appearance))
                let label = "\(name) \(appearance.rawValue)：不透明 \(stats.opaque) 均值 \(stats.mean) 亮 \(stats.bright) 暗 \(stats.dark)"
                print("[appearance] \(label)")
                #expect(stats.opaque > 0.95, "视图没把自己画满：\(label)")
                if appearance == .darkAqua {
                    #expect(stats.bright < Self.contrastBudget, "深色外观下有大块亮色：\(label)")
                    #expect(stats.mean < 0.3, "\(label)")
                } else {
                    #expect(stats.dark < Self.contrastBudget, "浅色外观下有大块暗色：\(label)")
                    #expect(stats.mean > 0.7, "\(label)")
                }
            }
        }

        @Test("主窗口（欢迎页 + 仓库列表）两种外观都没有反色大块")
        func mainWindow() async throws {
            let fixture = try UIFixture()
            try fixture.seed(["/tmp/uGitUITests/alpha", "/tmp/uGitUITests/beta", "/tmp/uGitUITests/gamma"])
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: NSSize(width: 1100, height: 700))
            defer { UIProbe.close(window) }
            await check(try #require(window.contentView), "主窗口")
        }

        @Test("⌘K 切换器打开时两种外观都没有反色大块")
        func switcher() async throws {
            let fixture = try UIFixture()
            try fixture.seed(["/tmp/uGitUITests/alpha", "/tmp/uGitUITests/beta"])
            let model = fixture.makeWindowModel()
            model.isSwitcherPresented = true
            let window = await UIProbe.mount(MainWindowView(window: model), size: NSSize(width: 1100, height: 700))
            defer { UIProbe.close(window) }
            await check(try #require(window.contentView), "切换器")
        }

        @Test("设置窗口两种外观都没有反色大块")
        func settings() async throws {
            let fixture = try UIFixture()
            let window = await UIProbe.mount(GitSettingsView(environment: fixture.environment), size: NSSize(width: 640, height: 560))
            defer { UIProbe.close(window) }
            await check(try #require(window.contentView), "设置")
        }

        private static let sampleDiff = """
        diff --git a/a.txt b/a.txt
        index 1111111..2222222 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1,3 +1,3 @@ section
         keep
        -old value
        +new value
         tail

        """

        @Test("diff：新增行偏绿、删除行偏红，深色下底色仍是深色")
        func diffRowColors() async throws {
            let file = try #require(try GitDiffParser.parse(Self.sampleDiff).first)
            // 与 App 里一样摆在卡片的凹槽里：diff 视图本身不画底，行底色是半透明叠加。
            let window = await UIProbe.mount(DiffTextView(layout: DiffLayout(file: file)).udWell().padding(8).background(UD.card),
                                             size: NSSize(width: 600, height: 300))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let document = try #require(UIProbe.views(of: DiffContainerView.self, in: content).first).document
            // 行 0 是 hunk 头，1 context、2 删除、3 新增、4 context。取正文区靠右（没有字）的一点。
            func sample(row: Int, in rep: NSBitmapImageRep) -> NSColor? {
                let y = document.geometry.y(forRow: row) + document.geometry.lineHeight / 2
                let point = document.convert(NSPoint(x: document.visibleRect.maxX - 30, y: y), to: content)
                return UIProbe.color(at: point, in: content, rep: rep)
            }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let rep = await UIProbe.render(content, appearance: appearance)
                let removed = try #require(sample(row: 2, in: rep))
                let added = try #require(sample(row: 3, in: rep))
                let context = try #require(sample(row: 4, in: rep))
                print("[appearance] diff \(appearance.rawValue) added=\(added) removed=\(removed) context=\(context)")
                #expect(added.greenComponent > added.redComponent + 0.02, "\(appearance.rawValue) 新增行不偏绿：\(added)")
                #expect(removed.redComponent > removed.greenComponent + 0.02, "\(appearance.rawValue) 删除行不偏红：\(removed)")
                if appearance == .darkAqua {
                    #expect(UIProbe.relativeLuminance(added) < 0.3)
                    #expect(UIProbe.relativeLuminance(removed) < 0.3)
                } else {
                    #expect(UIProbe.relativeLuminance(added) > 0.7)
                    #expect(UIProbe.relativeLuminance(removed) > 0.7)
                }
            }
        }
    }
}
