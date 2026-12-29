import Foundation

/// 与 JavaScript `String.prototype.trim()` / 正则 `\s` 相同的空白定义。
///
/// 原版逻辑大量依赖 `trim()` 和 `\s`；Foundation 的 `.whitespacesAndNewlines` 不含 U+FEFF、含 U+0085，
/// 为了逐字符一致，这里单独实现。
enum JSWhitespace {
    static func contains(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0xFEFF, 0x2028, 0x2029:
            return true
        default:
            return scalar.properties.generalCategory == .spaceSeparator
        }
    }

    /// JS `trim()`。
    static func trim(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard let start = scalars.firstIndex(where: { !contains($0) }),
              let end = scalars.lastIndex(where: { !contains($0) }) else {
            return ""
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars[start...end])
        return String(result)
    }

    static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(contains)
    }
}
