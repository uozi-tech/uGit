import Foundation

extension Data {
    /// 按 `\n` 逐行回调（不含换行符，CRLF 的 `\r` 保留）。末尾的换行不产生空行，不以换行结尾的最后一行照样算一行。
    ///
    /// 直接在连续内存上用 `memchr` 找换行：几 MB 的补丁逐字节取 `Data` 下标要慢一个量级。传给 `body` 的切片
    /// 只在回调期间有效，要留下的内容自己拷走。
    public func forEachLine(_ body: (Slice<UnsafeRawBufferPointer>) throws -> Void) rethrows {
        try withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var start = 0
            while start < buffer.count {
                let end = memchr(base + start, 0x0A, buffer.count - start).map { UnsafeRawPointer($0) - base } ?? buffer.count
                try body(buffer[start..<end])
                start = end + 1
            }
        }
    }
}
