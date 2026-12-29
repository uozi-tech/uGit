import Foundation

/// 扫描冲突文件工作区内容的结果（GitHub Desktop 的冲突标记感知）。
public enum GitConflictMarkerScan: Sendable, Equatable {
    /// 文本文件里还剩的冲突区域数；0 = 标记都处理掉了（可以标记为已解决）。
    case regions(Int)
    /// 二进制文件：没有标记可数。
    case binary
    /// 超过大小上限，不读。
    case tooLarge
    /// 读不到（已删除、是目录 / 子模块、权限等）。
    case unreadable
}

/// 冲突标记计数（纯函数）。
///
/// 只认 git 默认的 7 字符标记（`merge.conflictMarkerSize` / `conflict-marker-size` 属性改过的不认），
/// 标记必须顶格：
/// - `<<<<<<<` 后跟空格或行尾：开始一个区域；
/// - `|||||||`（diff3 / zdiff3 的共同祖先段）后跟空格或行尾；
/// - `=======` 整行恰好如此（行尾 `\r` 不算）；
/// - `>>>>>>>` 后跟空格或行尾：结束区域。
///
/// 计数规则（宁可多报，不让带着标记的文件被当成已解决）：
/// - 完整的 `<<<<<<<` … `=======` … `>>>>>>>` 算一处；
/// - 开了头没收尾（到文件末尾，或中途又遇到 `<<<<<<<`）也算一处；
/// - 区域外孤立的 `>>>>>>>` 算一处（删标记删了一半的残留）；
/// - 区域外孤立的 `=======` / `|||||||` 不算：Markdown / RST 的标题下划线就长这样。
public enum GitConflictMarkers {
    /// 默认大小上限：超过就不读（`tooLarge`）。
    public static let defaultSizeLimit = 8 * 1024 * 1024
    /// 二进制判断看的前缀长度（同 git 的 `buffer_is_binary`：前 8000 字节里有 NUL 即二进制）。
    static let binaryProbeLength = 8000

    /// 数 `data` 里的冲突区域；二进制返回 `nil`。
    public static func count(in data: Data) -> Int? {
        data.withUnsafeBytes { raw -> Int? in
            let bytes = raw.bindMemory(to: UInt8.self)
            if bytes.prefix(binaryProbeLength).contains(0) { return nil }
            return count(bytes)
        }
    }

    /// 读 `url` 并计数。读文件前先看大小（超限不读），不是普通文件算读不到。
    public static func scan(fileAt url: URL, sizeLimit: Int = defaultSizeLimit) -> GitConflictMarkerScan {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return .unreadable }
        if let size = values.fileSize, size > sizeLimit { return .tooLarge }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .unreadable }
        guard data.count <= sizeLimit else { return .tooLarge }
        return count(in: data).map { .regions($0) } ?? .binary
    }

    private enum Marker {
        case start, base, separator, end
    }

    private enum State {
        case outside, ours, base, theirs
    }

    private static func count(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var regions = 0
        var state = State.outside
        var lineStart = 0
        let total = bytes.count
        while lineStart < total {
            var lineEnd = lineStart
            while lineEnd < total, bytes[lineEnd] != 0x0A { lineEnd += 1 }
            var contentEnd = lineEnd
            if contentEnd > lineStart, bytes[contentEnd - 1] == 0x0D { contentEnd -= 1 }
            if let marker = marker(bytes, from: lineStart, to: contentEnd) {
                switch (marker, state) {
                case (.start, .outside):
                    state = .ours
                case (.start, _):
                    // 上一个区域没收尾就又开始了：上一个算一处，从这里重新开始。
                    regions += 1
                    state = .ours
                case (.base, .ours):
                    state = .base
                case (.separator, .ours), (.separator, .base):
                    state = .theirs
                case (.end, .outside):
                    regions += 1
                case (.end, _):
                    regions += 1
                    state = .outside
                default:
                    break
                }
            }
            lineStart = lineEnd + 1
        }
        if state != .outside { regions += 1 }
        return regions
    }

    /// 一行（不含换行和行尾 `\r`）是不是标记。
    private static func marker(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> Marker? {
        let size = 7
        guard end - start >= size else { return nil }
        let first = bytes[start]
        let marker: Marker
        switch first {
        case UInt8(ascii: "<"): marker = .start
        case UInt8(ascii: "|"): marker = .base
        case UInt8(ascii: "="): marker = .separator
        case UInt8(ascii: ">"): marker = .end
        default: return nil
        }
        for index in start..<(start + size) where bytes[index] != first { return nil }
        let rest = start + size
        if marker == .separator { return rest == end ? marker : nil }
        return rest == end || bytes[rest] == UInt8(ascii: " ") ? marker : nil
    }
}

extension GitConflictKind {
    /// git 往工作区文件里写了冲突标记的类型（双方都改 / 都新增）。其余（一边删除、只一边新增、都删除）没有
    /// 标记可数，要用户选一边或手动处理。
    public var writesConflictMarkers: Bool {
        self == .bothModified || self == .bothAdded
    }
}
