import Foundation

/// 名字里有没有过滤词（不分大小写、变音符号，同 `localizedStandardContains`）。过滤几千个分支、几万个文件时每敲一个字都要
/// 逐个过一遍：过滤词和名字都是纯 ASCII 时直接按字节找，比走 ICU 快几十倍；否则退回系统的比较。
nonisolated struct NameFilter {
    let query: String
    /// 过滤词是纯 ASCII 时的小写字节。
    private let bytes: [UInt8]?

    init(_ text: String) {
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        bytes = query.utf8.allSatisfy { $0 < 0x80 } ? query.utf8.map(Self.lowercased) : nil
    }

    var isEmpty: Bool { query.isEmpty }

    /// 没有过滤词时什么都匹配。
    func matches(_ name: String) -> Bool {
        guard !query.isEmpty else { return true }
        if let bytes, let found = name.utf8.withContiguousStorageIfAvailable({ Self.contains(bytes, in: $0) }), let found { return found }
        return name.localizedStandardContains(query)
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }

    /// 不分大小写的字节子串查找；名字里有非 ASCII 字节时返回 nil。
    private static func contains(_ needle: [UInt8], in name: UnsafeBufferPointer<UInt8>) -> Bool? {
        guard !name.contains(where: { $0 >= 0x80 }) else { return nil }
        guard needle.count <= name.count else { return false }
        for start in 0...(name.count - needle.count) where lowercased(name[start]) == needle[0] {
            var offset = 1
            while offset < needle.count, lowercased(name[start + offset]) == needle[offset] { offset += 1 }
            if offset == needle.count { return true }
        }
        return false
    }
}
