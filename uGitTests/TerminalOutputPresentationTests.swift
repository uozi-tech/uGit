import AppKit
import Testing
import GitKit
@testable import uGit

/// 失败提示框里 git / hook 原始输出的整理（解析器本身的测试在 GitKit 的 `TerminalTranscriptTests`）。
@Suite("git 原始输出的显示")
struct TerminalOutputPresentationTests {
    private static let esc = "\u{1B}"

    private func failure(_ stderr: String) -> GitError {
        .commandFailed(GitCommandFailure(arguments: ["commit"], exitCode: 1, stderr: stderr))
    }

    @Test("归类不了的错误：说明用整理后的纯文本，不再重复给原始输出")
    func genericMessageIsPlain() {
        let error = failure("\(Self.esc)[31mhusky - pre-commit script failed (code 1)\(Self.esc)[0m\n")
        let message = GitErrorPresentation.message(for: error)
        #expect(message == "husky - pre-commit script failed (code 1)")
        #expect(GitErrorPresentation.outputDetail(for: error, message: message) == nil)
    }

    @Test("提示框：归类不了的多行输出放进输出区，说明只写一句；单行的直接当说明")
    func alertText() {
        let hookOutput = "lint  10%\rlint 100%\(Self.esc)[K\n\(Self.esc)[1;31m✖ 2 problems\(Self.esc)[0m\n"
        let multi = GitErrorPresentation.alertText(for: failure(hookOutput))
        #expect(multi.message == "git 命令失败（退出码 1），输出如下。")
        #expect(multi.detail == hookOutput)

        let single = GitErrorPresentation.alertText(for: failure("\(Self.esc)[31mfatal: odd\(Self.esc)[0m\n"))
        #expect(single.message == "fatal: odd")
        #expect(single.detail == nil)

        // 归类过的失败：说明是中文文案，原始输出照常给。
        let lock = GitErrorPresentation.alertText(for: failure("fatal: Unable to create '/r/.git/index.lock': File exists.\nAnother git process seems to be running"))
        #expect(lock.message.contains("index.lock"))
        #expect(lock.detail != nil)
    }

    @Test("说明是归类文案时保留原文（带颜色），复制取纯文本")
    func detailKeepsRawOutput() {
        let raw = "remote: Counting objects:  50%\rremote: Counting objects: 100%, done.\n\(Self.esc)[1;31mrejected\(Self.esc)[m\n"
        let error = failure(raw)
        let detail = GitErrorPresentation.outputDetail(for: error, message: "推送被拒绝")
        #expect(detail == raw)
        #expect(GitErrorPresentation.plainOutput(raw) == "remote: Counting objects: 100%, done.\nrejected")
    }

    @Test("没有输出或只有控制序列：不给原始输出")
    func emptyDetail() {
        #expect(GitErrorPresentation.outputDetail(for: failure(""), message: "x") == nil)
        #expect(GitErrorPresentation.outputDetail(for: failure("\(Self.esc)[0m\r\n  \n"), message: "x") == nil)
        #expect(GitErrorPresentation.outputDetail(for: CancellationError(), message: "x") == nil)
    }

    @Test("着色：16 色映射到主题色，粗体换字重，首尾空行去掉")
    @MainActor
    func attributedRendering() throws {
        let raw = "\n\(Self.esc)[1;31m✖ lint\(Self.esc)[0m failed\n\(Self.esc)[2mhint\(Self.esc)[0m\n\n"
        let text = TerminalOutputText.attributedString(raw, size: 11)
        #expect(text.string == "✖ lint failed\nhint")

        /// 某段文字的属性（整段是同一种样式）。
        func attributes(of piece: String) throws -> [NSAttributedString.Key: Any] {
            let range = (text.string as NSString).range(of: piece)
            var effective = NSRange()
            let attributes = text.attributes(at: range.location, effectiveRange: &effective)
            #expect(NSIntersectionRange(effective, range) == range, "「\(piece)」里样式不一致")
            return attributes
        }
        let red = try attributes(of: "✖ lint")
        #expect(red[.foregroundColor] as? NSColor == TerminalOutputText.red)
        #expect(red[.font] as? NSFont == DrawFont.mono(11, .semibold))
        let plain = try attributes(of: " failed")
        #expect(plain[.foregroundColor] as? NSColor == TerminalOutputText.text)
        #expect(plain[.font] as? NSFont == DrawFont.mono(11))
        #expect(try attributes(of: "hint")[.foregroundColor] as? NSColor == TerminalOutputText.dim)
    }

    @Test("没有控制字符的输出原样显示（只去首尾空白）")
    @MainActor
    func plainPassthrough() {
        let text = TerminalOutputText.attributedString("  error: 失败\n\tdetail\n", size: 11)
        #expect(text.string == "error: 失败\n\tdetail")
        var effective = NSRange()
        _ = text.attributes(at: 0, effectiveRange: &effective)
        #expect(effective.length == text.length)
    }
}
