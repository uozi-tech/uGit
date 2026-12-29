import Foundation

/// 解析出的提交信息。
public struct CommitMessage: Sendable, Hashable {
    /// 标题，已去首尾空白，保证非空。
    public var title: String
    /// 正文，已去首尾空白；为空时是 `nil`。
    public var description: String?

    public init(title: String, description: String?) {
        self.title = title
        self.description = description
    }
}

/// 解析失败的原因。`message` 是原版抛出的英文错误文本，中文提示由 App 层按 case 给出。
public enum CommitMessageParseError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 看起来像 JSON（以 `{`/`[` 开头或含 `title:`/`description:`），但既不是合法 JSON 也读不出字段。
    case invalidJSON
    /// 合法 JSON，但不是对象。
    case notAnObject
    /// `title` 缺失、不是字符串或全空白。
    case invalidTitle
    /// `description` 存在且不是字符串也不是 `null`。
    case invalidDescription
    /// 纯文本回复里没有任何非空行。
    case emptyMessage

    public var message: String {
        switch self {
        case .invalidJSON:
            "AI returned invalid JSON for commit message generation"
        case .notAnObject:
            "AI returned an invalid commit message payload: expected an object"
        case .invalidTitle:
            "AI returned an invalid commit message payload: \"title\" must be a non-empty string"
        case .invalidDescription:
            "AI returned an invalid commit message payload: \"description\" must be a string when provided"
        case .emptyMessage:
            "AI returned an invalid commit message payload: message must include a non-empty title"
        }
    }

    public var description: String { message }
}

/// 解析模型回复，移植自原版 `parseAICommitMessage`。依次尝试：
///
/// 1. 去掉包住整段回复的 Markdown 代码围栏（```` ```json … ``` ````），再 trim；
/// 2. 严格 JSON：必须是对象，`title` 非空字符串，`description` 可为字符串 / `null` / 缺失；
/// 3. 宽松读取：JSON 不合法时用类似 JSON 的规则直接找 `title` / `description` 字段
///    （容忍未转义引号、尾逗号、不带引号的键、不完整的 JSON）；
/// 4. 仍读不出 `title` 但内容像结构化数据时报 `.invalidJSON`；
/// 5. 否则当纯文本：第一个非空行是标题，其余是正文。
public enum CommitMessageParser {
    public static func parse(_ reply: String) throws(CommitMessageParseError) -> CommitMessage {
        let cleaned = JSWhitespace.trim(stripMarkdownCodeFence(reply))

        if let object = strictJSON(cleaned) {
            return try validate(object)
        }
        if let relaxed = try parseRelaxed(cleaned) {
            return relaxed
        }
        if looksStructured(cleaned) {
            throw .invalidJSON
        }
        return try parsePlain(cleaned)
    }

    // MARK: - 严格 JSON

    /// 成功时返回解析结果；不是合法 JSON（按 JS `JSON.parse` 的标准）时返回 `nil`。
    private static func strictJSON(_ text: String) -> StrictJSON.Value? {
        StrictJSON.parse(text)
    }

    /// 原版 `validateAICommitMessagePayload`。JS 里数组也是对象，读 `title` 得到 `undefined`，
    /// 所以数组报的是 `title` 错误而不是「不是对象」。
    private static func validate(_ value: StrictJSON.Value) throws(CommitMessageParseError) -> CommitMessage {
        switch value {
        case .string, .number, .bool, .null:
            throw .notAnObject
        case .array:
            throw .invalidTitle
        case .object(let object):
            let description: Field
            switch object["description"] {
            case nil, .null?:
                description = .absent
            case .string(let string)?:
                description = .string(string)
            default:
                description = .invalid
            }
            let title: String? = if case .string(let string)? = object["title"] { string } else { nil }
            return try validate(title: title, description: description)
        }
    }

    private enum Field {
        case absent
        case string(String)
        case invalid
    }

    private static func validate(title: String?, description: Field) throws(CommitMessageParseError) -> CommitMessage {
        guard let title, !JSWhitespace.isBlank(title) else { throw .invalidTitle }
        switch description {
        case .absent:
            return CommitMessage(title: JSWhitespace.trim(title), description: nil)
        case .invalid:
            throw .invalidDescription
        case .string(let text):
            let trimmed = JSWhitespace.trim(text)
            return CommitMessage(title: JSWhitespace.trim(title), description: trimmed.isEmpty ? nil : trimmed)
        }
    }

    // MARK: - 纯文本

    private static func parsePlain(_ message: String) throws(CommitMessageParseError) -> CommitMessage {
        let lines = splitLines(JSWhitespace.trim(message))
        guard let titleIndex = lines.firstIndex(where: { !JSWhitespace.isBlank($0) }) else {
            throw .emptyMessage
        }
        let title = JSWhitespace.trim(lines[titleIndex])
        let description = JSWhitespace.trim(lines[(titleIndex + 1)...].joined(separator: "\n"))
        return CommitMessage(title: title, description: description.isEmpty ? nil : description)
    }

    /// JS `split(/\r?\n/)`：按 `\n` 切，并去掉每段末尾紧挨着的一个 `\r`。按 Unicode scalar 处理，
    /// 因为 Swift 把 `\r\n` 当成一个字符。
    private static func splitLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                if current.last == "\r" { current.removeLast() }
                lines.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        lines.append(String(current))
        return lines
    }

    // MARK: - 宽松读取

    private static func parseRelaxed(_ message: String) throws(CommitMessageParseError) -> CommitMessage? {
        let scalars = Array(message.unicodeScalars)
        guard let titleStart = fieldValueStart(in: scalars, field: "title"),
              let title = readString(in: scalars, at: titleStart) else {
            return nil
        }

        let description: Field
        if let start = fieldValueStart(in: scalars, field: "description") {
            if isNullLiteral(in: scalars, at: start) {
                description = .absent
            } else if let text = readString(in: scalars, at: start) {
                description = .string(text)
            } else {
                // 原版：值不是字符串（数字、未闭合……）时读出 null，等同于没有正文。
                description = .absent
            }
        } else {
            description = .absent
        }
        // 标题为空白时原版在这里抛错，而不是退回纯文本。
        return try validate(title: title, description: description)
    }

    /// 原版 `getJsonLikeFieldValueStart`：找第一处 `"?field"?\s*:`，返回冒号后跳过空白的位置。
    /// 注意不检查左边界，`"subtitle":` 也会命中 `title`，原版如此。
    private static func fieldValueStart(in scalars: [Unicode.Scalar], field: String) -> Int? {
        let name = Array(field.unicodeScalars)
        var start = 0
        while start < scalars.count {
            var index = start
            if scalars[index] == "\"" { index += 1 }
            if matches(name, in: scalars, at: index) {
                index += name.count
                if index < scalars.count, scalars[index] == "\"" { index += 1 }
                while index < scalars.count, JSWhitespace.contains(scalars[index]) { index += 1 }
                if index < scalars.count, scalars[index] == ":" {
                    index += 1
                    while index < scalars.count, JSWhitespace.contains(scalars[index]) { index += 1 }
                    return index
                }
            }
            start += 1
        }
        return nil
    }

    private static func matches(_ needle: [Unicode.Scalar], in scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index + needle.count <= scalars.count else { return false }
        return scalars[index..<(index + needle.count)].elementsEqual(needle)
    }

    /// 原版 `/^null(?:\s*[,}]|\s*$)/`。
    private static func isNullLiteral(in scalars: [Unicode.Scalar], at start: Int) -> Bool {
        guard matches(Array("null".unicodeScalars), in: scalars, at: start) else { return false }
        var index = start + 4
        while index < scalars.count, JSWhitespace.contains(scalars[index]) { index += 1 }
        return index == scalars.count || scalars[index] == "," || scalars[index] == "}"
    }

    /// 原版 `readJsonLikeStringAt`：从引号开始读，转义只认 `\n` `\r` `\t`，其余转义取字符本身
    /// （所以 `\u0041` 读成 `u0041`）；未转义的引号只有后面紧跟（可隔空白）`,`、`}` 或结尾时才算闭合。
    private static func readString(in scalars: [Unicode.Scalar], at start: Int) -> String? {
        guard start < scalars.count, scalars[start] == "\"" else { return nil }
        var value = String.UnicodeScalarView()
        var escaped = false
        var index = start + 1
        while index < scalars.count {
            let scalar = scalars[index]
            if escaped {
                switch scalar {
                case "n": value.append("\n")
                case "r": value.append("\r")
                case "t": value.append("\t")
                default: value.append(scalar)
                }
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == "\"", isLikelyStringEnd(in: scalars, quoteIndex: index) {
                return String(value)
            } else {
                value.append(scalar)
            }
            index += 1
        }
        return nil
    }

    private static func isLikelyStringEnd(in scalars: [Unicode.Scalar], quoteIndex: Int) -> Bool {
        var index = quoteIndex + 1
        while index < scalars.count {
            let scalar = scalars[index]
            if !JSWhitespace.contains(scalar) {
                return scalar == "," || scalar == "}"
            }
            index += 1
        }
        return true
    }

    /// 原版 `looksLikeStructuredCommitMessage`：`/^\s*[{[]/` 或任意位置出现 `/"?(?:title|description)"?\s*:/`。
    ///
    /// 后一条意味着纯文本正文里写了 `description:` 也会被判为坏 JSON，原版如此。
    private static func looksStructured(_ message: String) -> Bool {
        let scalars = Array(message.unicodeScalars)
        if let first = scalars.first(where: { !JSWhitespace.contains($0) }), first == "{" || first == "[" {
            return true
        }
        return fieldValueStart(in: scalars, field: "title") != nil
            || fieldValueStart(in: scalars, field: "description") != nil
    }

    // MARK: - 代码围栏

    /// 原版 `stripMarkdownCodeFence`：trim 后整段形如 ```` ```lang\n…\n``` ```` 时取中间内容，否则原样返回（不 trim）。
    ///
    /// 正则与原版 `/^```(?:[a-zA-Z0-9_-]+)?\s*\n([\s\S]*?)\n```$/` 等价：ICU 的 `^`/`$` 和 `\s` 与 JS 略有不同，
    /// 所以换成 `\A`/`\z` 和显式的 JS 空白字符类。
    static func stripMarkdownCodeFence(_ message: String) -> String {
        let trimmed = JSWhitespace.trim(message)
        let text = trimmed as NSString
        guard let match = fencePattern.firstMatch(in: trimmed, range: NSRange(location: 0, length: text.length)) else {
            return message
        }
        // 用 NSString 取子串：捕获组可能切在 "\r\n" 这个 Character 中间。
        return text.substring(with: match.range(at: 1))
    }

    private static let jsWhitespaceClass = #"[\t\n\x{0B}\f\r \x{A0}\x{FEFF}\x{2028}\x{2029}\p{Zs}]"#

    private static let fencePattern = try! NSRegularExpression(
        pattern: #"\A```(?:[a-zA-Z0-9_-]+)?"# + jsWhitespaceClass + #"*\n([\s\S]*?)\n```\z"#
    )
}
