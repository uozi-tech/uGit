import Foundation

/// 与 JavaScript `JSON.parse` 同样严格的 JSON 解析器（RFC 8259）。
///
/// 不用 `JSONSerialization`：新版 Foundation 的实现会接受尾逗号等非标准写法，而解析器的分支
/// （严格 JSON → 宽松读取）依赖「JSON.parse 会不会失败」，宽松一点就会走错分支、改变结果
/// （比如宽松读取不认 `\uXXXX`，严格解析认）。
///
/// 与 JS 的唯一差异：孤立的 UTF-16 代理项（`"\uD800"`）在 Swift 字符串里存不下，换成 U+FFFD。
enum StrictJSON {
    indirect enum Value: Equatable {
        case object([String: Value])
        case array([Value])
        case string(String)
        case number(Double)
        case bool(Bool)
        case null
    }

    static func parse(_ text: String) -> Value? {
        var parser = Parser(units: Array(text.utf16))
        parser.skipWhitespace()
        guard let value = parser.parseValue() else { return nil }
        parser.skipWhitespace()
        return parser.index == parser.units.count ? value : nil
    }

    private struct Parser {
        let units: [UInt16]
        var index = 0

        init(units: [UInt16]) {
            self.units = units
        }

        private var current: UInt16? { index < units.count ? units[index] : nil }

        private static func unit(_ character: Unicode.Scalar) -> UInt16 { UInt16(character.value) }

        mutating func skipWhitespace() {
            // JSON 只认这四种空白。
            while let unit = current, unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                index += 1
            }
        }

        private mutating func consume(_ literal: String) -> Bool {
            let literalUnits = Array(literal.utf16)
            guard index + literalUnits.count <= units.count,
                  Array(units[index..<(index + literalUnits.count)]) == literalUnits else {
                return false
            }
            index += literalUnits.count
            return true
        }

        mutating func parseValue() -> Value? {
            guard let unit = current else { return nil }
            switch unit {
            case Self.unit("{"): return parseObject()
            case Self.unit("["): return parseArray()
            case Self.unit("\""): return parseString().map(Value.string)
            case Self.unit("t"): return consume("true") ? .bool(true) : nil
            case Self.unit("f"): return consume("false") ? .bool(false) : nil
            case Self.unit("n"): return consume("null") ? .null : nil
            default: return parseNumber()
            }
        }

        private mutating func parseObject() -> Value? {
            index += 1
            var object: [String: Value] = [:]
            skipWhitespace()
            if current == Self.unit("}") {
                index += 1
                return .object(object)
            }
            while true {
                skipWhitespace()
                guard current == Self.unit("\""), let key = parseString() else { return nil }
                skipWhitespace()
                guard current == Self.unit(":") else { return nil }
                index += 1
                skipWhitespace()
                guard let value = parseValue() else { return nil }
                object[key] = value // 重复键：后者覆盖，同 JS
                skipWhitespace()
                if current == Self.unit(",") {
                    index += 1
                    continue
                }
                guard current == Self.unit("}") else { return nil }
                index += 1
                return .object(object)
            }
        }

        private mutating func parseArray() -> Value? {
            index += 1
            var array: [Value] = []
            skipWhitespace()
            if current == Self.unit("]") {
                index += 1
                return .array(array)
            }
            while true {
                skipWhitespace()
                guard let value = parseValue() else { return nil }
                array.append(value)
                skipWhitespace()
                if current == Self.unit(",") {
                    index += 1
                    continue
                }
                guard current == Self.unit("]") else { return nil }
                index += 1
                return .array(array)
            }
        }

        private mutating func parseString() -> String? {
            index += 1
            var output: [UInt16] = []
            while let unit = current {
                index += 1
                switch unit {
                case Self.unit("\""):
                    return String(decoding: output, as: UTF16.self)
                case Self.unit("\\"):
                    guard let escape = current else { return nil }
                    index += 1
                    switch escape {
                    case Self.unit("\""): output.append(escape)
                    case Self.unit("\\"): output.append(escape)
                    case Self.unit("/"): output.append(escape)
                    case Self.unit("b"): output.append(0x08)
                    case Self.unit("f"): output.append(0x0C)
                    case Self.unit("n"): output.append(0x0A)
                    case Self.unit("r"): output.append(0x0D)
                    case Self.unit("t"): output.append(0x09)
                    case Self.unit("u"):
                        guard index + 4 <= units.count,
                              let value = UInt16(String(decoding: units[index..<(index + 4)], as: UTF16.self), radix: 16)
                        else { return nil }
                        output.append(value)
                        index += 4
                    default:
                        return nil
                    }
                default:
                    // 未转义的控制字符不合法。
                    guard unit >= 0x20 else { return nil }
                    output.append(unit)
                }
            }
            return nil
        }

        private mutating func parseNumber() -> Value? {
            let start = index
            if current == Self.unit("-") { index += 1 }
            guard let first = current, isDigit(first) else { return nil }
            index += 1
            if first != Self.unit("0") {
                while let unit = current, isDigit(unit) { index += 1 }
            }
            if current == Self.unit(".") {
                index += 1
                guard let unit = current, isDigit(unit) else { return nil }
                while let unit = current, isDigit(unit) { index += 1 }
            }
            if current == Self.unit("e") || current == Self.unit("E") {
                index += 1
                if current == Self.unit("+") || current == Self.unit("-") { index += 1 }
                guard let unit = current, isDigit(unit) else { return nil }
                while let unit = current, isDigit(unit) { index += 1 }
            }
            let literal = String(decoding: units[start..<index], as: UTF16.self)
            return Double(literal).map(Value.number)
        }

        private func isDigit(_ unit: UInt16) -> Bool {
            unit >= Self.unit("0") && unit <= Self.unit("9")
        }
    }
}
