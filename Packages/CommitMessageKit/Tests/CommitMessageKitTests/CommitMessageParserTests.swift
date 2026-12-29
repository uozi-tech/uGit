import Foundation
import Testing
@testable import CommitMessageKit

private func parse(_ reply: String) -> Result<CommitMessage, CommitMessageParseError> {
    Result { () throws(CommitMessageParseError) in try CommitMessageParser.parse(reply) }
}

private func message(_ title: String, _ description: String? = nil) -> Result<CommitMessage, CommitMessageParseError> {
    .success(CommitMessage(title: title, description: description))
}

@Suite("AI 提交信息：回复解析")
struct CommitMessageParserTests {
    @Test("47 条回复与原版 parseAICommitMessage 结果一致（含错误文案）")
    func matchesTypeScriptReference() throws {
        let reference = try TSReference.load()
        #expect(reference.parses.count == 47)
        for item in reference.parses {
            switch parse(item.raw) {
            case .success(let result):
                #expect(item.error == nil, "原版报错，Swift 却解析成功：\(item.raw.debugDescription)")
                #expect(result.title == item.title, "\(item.raw.debugDescription)")
                #expect(result.description == item.description, "\(item.raw.debugDescription)")
            case .failure(let error):
                #expect(error.message == item.error, "\(item.raw.debugDescription)")
            }
        }
    }

    // MARK: - 严格 JSON

    @Test("严格 JSON：标题和正文都 trim，空白正文为 nil")
    func strictJSON() {
        #expect(parse(#"{"title":" feat: x ","description":" body "}"#) == message("feat: x", "body"))
        #expect(parse(#"{"title":"t","description":null}"#) == message("t"))
        #expect(parse(#"{"title":"t"}"#) == message("t"))
        #expect(parse(#"{"title":"t","description":"  \n "}"#) == message("t"))
        #expect(parse(#"{"title":"t","description":"a\nb","other":1}"#) == message("t", "a\nb"))
    }

    @Test("严格 JSON 的错误：非对象、标题无效、正文类型错")
    func strictJSONErrors() {
        #expect(parse("42") == .failure(.notAnObject))
        #expect(parse("\"text\"") == .failure(.notAnObject))
        #expect(parse("null") == .failure(.notAnObject))
        #expect(parse("false") == .failure(.notAnObject))
        #expect(parse("[]") == .failure(.invalidTitle))
        #expect(parse(#"{"title":""}"#) == .failure(.invalidTitle))
        #expect(parse(#"{"title":" "}"#) == .failure(.invalidTitle))
        #expect(parse(#"{"title":true}"#) == .failure(.invalidTitle))
        #expect(parse(#"{"description":"x"}"#) == .failure(.invalidTitle))
        #expect(parse(#"{"title":"t","description":[]}"#) == .failure(.invalidDescription))
        #expect(parse(#"{"title":"t","description":false}"#) == .failure(.invalidDescription))
    }

    // MARK: - 代码围栏

    @Test("代码围栏：带或不带语言名都剥掉，内部仍走完整解析")
    func codeFences() {
        #expect(parse("```json\n{\"title\":\"a\"}\n```") == message("a"))
        #expect(parse("  ```\n{\"title\":\"a\"}\n```  ") == message("a"))
        #expect(parse("```json  \n{\"title\":\"a\"}\n```") == message("a"))
        #expect(parse("```text\nfix: x\n\nbody\n```") == message("fix: x", "body"))
    }

    @Test("围栏剥离只认整段包裹")
    func fenceMustWrapWholeReply() {
        #expect(CommitMessageParser.stripMarkdownCodeFence("```\nx\n```") == "x")
        #expect(CommitMessageParser.stripMarkdownCodeFence("```js\r\nx\r\n```") == "x\r")
        #expect(CommitMessageParser.stripMarkdownCodeFence("```\n\n```") == "")
        #expect(CommitMessageParser.stripMarkdownCodeFence("pre\n```\nx\n```") == "pre\n```\nx\n```")
        #expect(CommitMessageParser.stripMarkdownCodeFence("```\nx\n```\npost") == "```\nx\n```\npost")
        #expect(CommitMessageParser.stripMarkdownCodeFence("```x```") == "```x```")
        #expect(CommitMessageParser.stripMarkdownCodeFence("```c++\nx\n```") == "```c++\nx\n```")
    }

    // MARK: - 宽松读取

    @Test("宽松读取：未转义引号、尾逗号、不带引号的键、无大括号")
    func relaxedParsing() {
        #expect(parse(#"{"title": "say "hi" now", "description": "d",}"#) == message(#"say "hi" now"#, "d"))
        #expect(parse(#"title: "bare", description: "d""#) == message("bare", "d"))
        #expect(parse(#""title":"t","description":"d""#) == message("t", "d"))
        #expect(parse(#"{"title":"t"} trailing words"#) == message("t"))
    }

    @Test("宽松读取：转义只认 \\n \\r \\t，其余取字符本身")
    func relaxedEscapes() {
        #expect(parse(#"{"title":"a\tb \" c \\ \u0041","x":1,}"#) == message("a\tb \" c \\ u0041"))
        #expect(parse(#"{"title":"t","description":"l1\nl2",}"#) == message("t", "l1\nl2"))
    }

    @Test("宽松读取：description 为 null / 非字符串 / 未闭合时视为没有正文")
    func relaxedDescriptionVariants() {
        #expect(parse(#"{"title":"t","description": null ,}"#) == message("t"))
        #expect(parse(#"{"title":"t","description": null"#) == message("t"))
        #expect(parse(#"{"title":"t","description": nullable,}"#) == message("t"))
        #expect(parse(#"{"title":"t","description": 3,}"#) == message("t"))
        #expect(parse(#"{"title":"t","description":"open"#) == message("t"))
    }

    @Test("宽松读取：标题为空时直接报标题错误，不退回纯文本")
    func relaxedEmptyTitleThrows() {
        #expect(parse(#"{"title":"  ","description":"d",}"#) == .failure(.invalidTitle))
    }

    @Test("宽松读取不检查左边界：subtitle 也命中 title（原版行为）")
    func relaxedFieldWithoutBoundary() {
        #expect(parse(#"{"subtitle":"s","description":"d",}"#) == message("s", "d"))
    }

    @Test("宽松读取：标题值不是双引号字符串时读不出")
    func relaxedTitleMustBeQuoted() {
        #expect(parse("{'title':'single'}") == .failure(.invalidJSON))
        #expect(parse("title: unquoted") == .failure(.invalidJSON))
        #expect(parse(#"{"title":"never closed"#) == .failure(.invalidJSON))
    }

    // MARK: - 像结构化数据

    @Test("看起来像 JSON 但读不出标题：报 invalidJSON")
    func structuredLookingErrors() {
        #expect(parse("{") == .failure(.invalidJSON))
        #expect(parse("  [1, 2") == .failure(.invalidJSON))
        #expect(parse(#"{"description":"only body",}"#) == .failure(.invalidJSON))
        // 纯文本正文里出现 `description:` 也会被判为坏 JSON（原版行为）。
        #expect(parse("fix: x\n\nthe description: why") == .failure(.invalidJSON))
    }

    // MARK: - 纯文本

    @Test("纯文本：第一个非空行是标题，其余为正文")
    func plainText() {
        #expect(parse("feat: add x\n\nline 1\nline 2") == message("feat: add x", "line 1\nline 2"))
        #expect(parse("\n\n  fix: y  \n") == message("fix: y"))
        #expect(parse("only title") == message("only title"))
        #expect(parse("feat: crlf\r\n\r\nbody\r\nmore") == message("feat: crlf", "body\nmore"))
        #expect(parse("标题\n\n  正文第一行\n正文第二行  ") == message("标题", "正文第一行\n正文第二行"))
    }

    @Test("纯文本为空：emptyMessage")
    func plainTextEmpty() {
        #expect(parse("") == .failure(.emptyMessage))
        #expect(parse(" \n\t\u{3000}\u{FEFF}") == .failure(.emptyMessage))
    }

    @Test("错误文案与原版一致")
    func errorMessages() {
        #expect(CommitMessageParseError.invalidJSON.message == "AI returned invalid JSON for commit message generation")
        #expect(CommitMessageParseError.emptyMessage.description.hasSuffix("message must include a non-empty title"))
    }
}
