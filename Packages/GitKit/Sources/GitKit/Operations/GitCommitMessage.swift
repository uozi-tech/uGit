import Foundation

/// 共同作者（`Co-authored-by` trailer）。
public struct GitCoAuthor: Sendable, Hashable, Identifiable {
    public var name: String
    public var email: String

    public init(name: String, email: String) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var id: String { "\(name) <\(email)>" }
    public var trailerValue: String { "\(name) <\(email)>" }

    /// 解析 `Name <email>`；缺邮箱或格式不对返回 `nil`。
    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.lastIndex(of: "<"), trimmed.hasSuffix(">") else { return nil }
        let name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        let email = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, email.contains("@"), !email.contains(" ") else { return nil }
        self.init(name: name, email: email)
    }
}

/// 提交说明的拼装与拆分（纯函数）。
///
/// 格式：标题一行；有正文时空一行接正文；有共同作者时再空一行接 trailer 块
/// （`Co-authored-by: Name <email>`，GitHub / Gitea 都按这个识别）。
/// 提交时配合 `git commit --cleanup=whitespace`：只去首尾空行与行尾空白，保留以 `#` 开头的行
/// （中文团队常写 `#123 修复…`，默认的 strip 会把它当注释删掉）。
public enum GitCommitMessage {
    public static let coAuthorTrailer = "Co-authored-by"

    public static func compose(summary: String, description: String, coAuthors: [GitCoAuthor] = []) -> String {
        var message = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            message += "\n\n" + body
        }
        let trailers = coAuthors
            .filter { !$0.name.isEmpty && !$0.email.isEmpty }
            .map { "\(coAuthorTrailer): \($0.trailerValue)" }
        if !trailers.isEmpty {
            // 正文最后一段本身就是 trailer 块时，接在它后面，不再空行。
            let endsWithTrailers = body.split(separator: "\n", omittingEmptySubsequences: false).last
                .map { isTrailerLine(String($0)) } ?? false
            message += (endsWithTrailers ? "\n" : "\n\n") + trailers.joined(separator: "\n")
        }
        return message + "\n"
    }

    /// 把已有说明（amend 时读 HEAD 的说明）拆回标题、正文与共同作者。
    public static func split(_ message: String) -> (summary: String, description: String, coAuthors: [GitCoAuthor]) {
        var lines = message.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return ("", "", []) }
        let summary = lines.removeFirst()

        var coAuthors: [GitCoAuthor] = []
        // 末尾的 Co-authored-by 行（键不分大小写）抽出来，其余 trailer（Signed-off-by 等）留在正文。
        while let last = lines.last, let value = coAuthorValue(last) {
            if let author = GitCoAuthor(parsing: value) { coAuthors.insert(author, at: 0) }
            lines.removeLast()
        }
        let description = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (summary, description, coAuthors)
    }

    /// 最后一段（从末尾往前到第一个空白行），只看结尾几行，不扫全文。只认 ASCII 空白的空行：别的空白行当成有字，
    /// 切出来的会长一点，但不会短。
    static func lastParagraph(of text: String) -> Substring {
        let bytes = text.utf8
        var start = bytes.endIndex
        var index = bytes.endIndex
        var lineHasText = false
        var paragraphHasText = false
        while index > bytes.startIndex {
            bytes.formIndex(before: &index)
            switch bytes[index] {
            case UInt8(ascii: "\n"):
                if lineHasText { paragraphHasText = true } else if paragraphHasText { return text[start...] }
                start = bytes.index(after: index)
                lineHasText = false
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"): break
            default: lineHasText = true
            }
        }
        return lineHasText || !paragraphHasText ? text[...] : text[start...]
    }

    /// 说明末尾 trailer 块里的共同作者，按出现顺序、去重（邮箱不分大小写）。
    ///
    /// trailer 块 = 标题之后的最后一段，且该段每一行都是 `Token: value`（或以空白开头的续行）——与 git
    /// `interpret-trailers` 的认定一致到够用的程度；`Co-authored-by` 的键不分大小写（`Co-Authored-By` 常见）。
    /// 正文中间顺手写的 `Co-authored-by:` 不算。
    public static func coAuthors(in message: String) -> [GitCoAuthor] {
        let lines = message.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        // 只看标题之后：标题行本身不算 trailer。
        var paragraph: [String] = []
        for line in lines.dropFirst().reversed() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if paragraph.isEmpty { continue }
                break
            }
            paragraph.insert(line, at: 0)
        }
        guard let first = paragraph.first, isTrailerLine(first),
              paragraph.allSatisfy({ isTrailerLine($0) || $0.first?.isWhitespace == true }) else { return [] }
        var seen: Set<String> = []
        return paragraph.compactMap { line in
            guard let value = coAuthorValue(line), let author = GitCoAuthor(parsing: value),
                  seen.insert(author.email.lowercased()).inserted else { return nil }
            return author
        }
    }

    /// `Co-authored-by: …` 行的值（键不分大小写）；不是这种行返回 `nil`。
    private static func coAuthorValue(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":"),
              line[..<colon].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(coAuthorTrailer) == .orderedSame else { return nil }
        return String(line[line.index(after: colon)...])
    }

    private static func isTrailerLine(_ line: String) -> Bool {
        guard let colon = line.firstIndex(of: ":") else { return false }
        let token = line[..<colon]
        return !token.isEmpty && token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } && line[colon...].hasPrefix(": ")
    }
}
