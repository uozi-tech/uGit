import Testing
@testable import GitKit

private let esc = "\u{1B}"

private func plain(_ raw: String) -> String {
    TerminalTranscript.plainText(raw)
}

private func runs(_ raw: String, line: Int = 0) -> [TerminalRun] {
    TerminalTranscript(raw).lines[line].runs
}

@Suite("终端输出整理")
struct TerminalTranscriptTests {
    @Test("没有控制字符：原样返回（含换行、制表符、中文与 emoji）")
    func passthrough() {
        let text = "error: 推送失败\n\tsrc/a.swift 👍🏽\n"
        #expect(!TerminalTranscript.needsProcessing(text))
        #expect(plain(text) == text)
        #expect(plain("") == "")
    }

    @Test("SGR 颜色去掉后只剩文字")
    func stripsColor() {
        #expect(plain("\(esc)[31merror\(esc)[0m: lint failed") == "error: lint failed")
        #expect(plain("\(esc)[1;32m✔\(esc)[39;22m done\(esc)[m") == "✔ done")
    }

    @Test("SGR 转成样式：16 色、亮色、粗体、复位")
    func sgrStyles() {
        let result = runs("\(esc)[1;31mE\(esc)[0m ok \(esc)[92mG\(esc)[39m!")
        #expect(result == [
            TerminalRun(text: "E", style: TerminalStyle(foreground: .indexed(1), isBold: true)),
            TerminalRun(text: " ok ", style: TerminalStyle()),
            TerminalRun(text: "G", style: TerminalStyle(foreground: .indexed(10))),
            TerminalRun(text: "!", style: TerminalStyle()),
        ])
    }

    @Test("SGR：暗淡、斜体、下划线、反显及各自的关闭")
    func sgrAttributes() {
        let result = runs("\(esc)[2;3;4;7ma\(esc)[22;23;24;27mb\(esc)[4:0mc")
        #expect(result[0].style == TerminalStyle(isDim: true, isItalic: true, isUnderlined: true, isInverse: true))
        #expect(result[1] == TerminalRun(text: "bc", style: TerminalStyle()))
    }

    @Test("256 色与真彩色：分号与冒号两种写法，背景色读掉不用")
    func extendedColors() {
        #expect(runs("\(esc)[38;5;196mx")[0].style.foreground == .indexed(196))
        #expect(runs("\(esc)[38:5:208mx")[0].style.foreground == .indexed(208))
        #expect(runs("\(esc)[38;2;10;20;30mx")[0].style.foreground == .rgb(10, 20, 30))
        #expect(runs("\(esc)[38:2::10:20:30mx")[0].style.foreground == .rgb(10, 20, 30))
        // 48 的参数整段读掉，不能把 2 / 5 误当成暗淡 / 闪烁，后面的 1 照常生效。
        #expect(runs("\(esc)[48;2;1;2;3;1mx")[0].style == TerminalStyle(isBold: true))
        #expect(runs("\(esc)[48;5;2;31mx")[0].style == TerminalStyle(foreground: .indexed(1)))
    }

    @Test("折算到 16 色")
    func basicIndex() {
        #expect(TerminalColor.indexed(9).basicIndex == 9)
        #expect(TerminalColor.indexed(196).basicIndex == 9)   // 纯红
        #expect(TerminalColor.indexed(46).basicIndex == 10)   // 纯绿
        #expect(TerminalColor.indexed(232).basicIndex == 0)   // 最暗的灰
        #expect(TerminalColor.indexed(244).basicIndex == 8)   // 中灰
        #expect(TerminalColor.rgb(255, 165, 0).basicIndex == 3) // 橙色 → 黄
        #expect(TerminalColor.rgb(250, 250, 250).basicIndex == 15)
    }

    @Test("\\r 覆写：进度只留最终状态，CRLF 照常换行")
    func carriageReturn() {
        #expect(plain("Counting objects:  50% (1/2)\rCounting objects: 100% (2/2), done.\n") == "Counting objects: 100% (2/2), done.\n")
        // 新内容比旧的短：没覆写到的部分保留（终端就是这样），工具通常会再发一个清行。
        #expect(plain("abcdef\rXY") == "XYcdef")
        #expect(plain("abcdef\rXY\(esc)[K") == "XY")
        #expect(plain("a\r\nb\r\n") == "a\nb\n")
    }

    @Test("退格与清行的三种模式")
    func backspaceAndErase() {
        #expect(plain("ab\u{08}c") == "ac")
        #expect(plain("abcdef\(esc)[3D\(esc)[0K") == "abc")
        #expect(plain("abcdef\(esc)[3D\(esc)[1K") == "    ef")
        #expect(plain("abcdef\(esc)[2Kxy") == "      xy")
        #expect(plain("abcdef\(esc)[2K\(esc)[Gxy") == "xy")
    }

    @Test("多行 spinner：上移 + 清行重画后只留最终状态")
    func multilineRedraw() {
        // log-update / listr2 的写法：每帧先把上一帧擦掉（清行、上移），再整帧重写。
        let frame1 = "⠋ lint\n⠋ test"
        let erase = "\(esc)[2K\(esc)[1A\(esc)[2K\(esc)[G"
        let frame2 = "✔ lint\n✖ test"
        #expect(plain(frame1 + erase + frame2 + "\n") == "✔ lint\n✖ test\n")
        // ESC[J 清掉光标之后的所有行。
        #expect(plain("a\nb\nc\(esc)[2A\(esc)[G\(esc)[Jz") == "z")
    }

    @Test("光标移动有边界：不越过已有的最后一行，右移有上限")
    func cursorBounds() {
        #expect(plain("a\(esc)[5Bb") == "ab")
        #expect(plain("a\(esc)[9A\(esc)[9Db") == "b")
        #expect(plain("\(esc)[99999Cx").count == TerminalTranscript.maxColumn + 1)
        #expect(plain("\(esc)[5Gx") == "    x")
    }

    @Test("清屏不丢之前的输出")
    func clearScreenKeepsHistory() {
        #expect(plain("before\n\(esc)[2J\(esc)[Hafter") == "before\nafter")
    }

    @Test("私有模式、OSC 标题与超链接、DCS、两字节 ESC、其他控制字符都丢掉")
    func dropsOtherSequences() {
        #expect(plain("\(esc)[?25lhidden cursor\(esc)[?25h") == "hidden cursor")
        #expect(plain("\(esc)]0;title\u{07}text") == "text")
        #expect(plain("see \(esc)]8;;https://example.com\(esc)\\docs\(esc)]8;;\(esc)\\ here") == "see docs here")
        #expect(plain("\(esc)P1$r0m\(esc)\\ok") == "ok")
        #expect(plain("\(esc)(Bx\(esc)7y\(esc)8") == "xy")
        #expect(plain("bell\u{07}\u{00}\u{7F}!") == "bell!")
        #expect(plain("\u{9B}31mc1\u{9B}0m") == "c1")
    }

    @Test("没收尾的序列：不漏成乱码，也不吞掉下一行")
    func truncatedSequences() {
        #expect(plain("ok\(esc)[") == "ok")
        #expect(plain("ok\(esc)") == "ok")
        #expect(plain("\(esc)]0;title without end\nnext line") == "\nnext line")
        // 中间字节出现在参数之后，整条丢弃但照样结束。
        #expect(plain("\(esc)[1 qx") == "x")
        // 序列里夹了别的 ESC：前一条作废，从新的开始。
        #expect(plain("\(esc)[3\(esc)[31mx") == "x")
        #expect(runs("\(esc)[3\(esc)[31mx")[0].style.foreground == .indexed(1))
    }

    @Test("超长参数整条丢弃")
    func overlongParameters() {
        let parameters = String(repeating: "1;", count: 100)
        #expect(plain("\(esc)[\(parameters)mx") == "x")
        #expect(runs("\(esc)[\(parameters)mx")[0].style == TerminalStyle())
    }

    @Test("增量喂入：序列跨两段也能接上")
    func incremental() {
        var transcript = TerminalTranscript()
        transcript.feed("\(esc)[3")
        transcript.feed("1mred\(esc)")
        transcript.feed("[0m 5")
        transcript.feed("0%\(esc)[3D")
        transcript.feed("\(esc)[Kdone\n")
        #expect(transcript.plainText == "red done\n")
        #expect(transcript.lines[0].runs == [
            TerminalRun(text: "red", style: TerminalStyle(foreground: .indexed(1))),
            TerminalRun(text: " done", style: TerminalStyle()),
        ])
    }

    @Test("行结构与原文一致：以换行结尾时最后一行为空")
    func lineStructure() {
        let lines = TerminalTranscript("a\n\nb\n").lines
        #expect(lines.map(\.text) == ["a", "", "b", ""])
    }
}
