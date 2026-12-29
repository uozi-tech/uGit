import Foundation
#if os(Windows)
import WinSDK
#endif

/// 各系统写法不同的几个文件操作。
enum SystemFiles {
    enum Canonical: Equatable {
        case path(String)
        case missing
        /// 没权限之类，不能当作不存在。
        case unknown
    }

    /// 符号链接都解开之后的绝对路径，用 `/` 分隔。
    static func canonical(_ path: String) -> Canonical {
        #if os(Windows)
        let handle = path.withCString(encodedAs: UTF16.self) {
            CreateFileW($0, 0, DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            let error = GetLastError()
            return error == DWORD(ERROR_FILE_NOT_FOUND) || error == DWORD(ERROR_PATH_NOT_FOUND) || error == DWORD(ERROR_INVALID_NAME) ? .missing : .unknown
        }
        defer { CloseHandle(handle) }
        var buffer = [WCHAR](repeating: 0, count: 32768)
        let count = Int(GetFinalPathNameByHandleW(handle, &buffer, DWORD(buffer.count), 0))
        guard count > 0, count < buffer.count else { return .unknown }
        var result = String(decoding: buffer[0..<count], as: UTF16.self).replacingOccurrences(of: "\\", with: "/")
        if result.hasPrefix("//?/UNC/") { result = "//" + result.dropFirst(8) } else if result.hasPrefix("//?/") { result.removeFirst(4) }
        return .path(result)
        #else
        guard let resolved = realpath(path, nil) else { return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown }
        defer { free(resolved) }
        return .path(String(cString: resolved))
        #endif
    }

    static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        let characters = Array(path.prefix(3))
        return path.hasPrefix("/") || path.hasPrefix("\\") || (characters.count == 3 && characters[1] == ":" && (characters[2] == "/" || characters[2] == "\\"))
        #else
        return path.hasPrefix("/")
        #endif
    }

    /// 改名，已有的直接盖掉；同一目录里别人看到的要么是旧的，要么是新的。失败时返回系统给的原因。
    static func replace(_ target: URL, with source: URL) -> String? {
        #if os(Windows)
        let moved = source.path.withCString(encodedAs: UTF16.self) { source in
            target.path.withCString(encodedAs: UTF16.self) { MoveFileExW(source, $0, DWORD(MOVEFILE_REPLACE_EXISTING)) }
        }
        return moved ? nil : "Windows error \(GetLastError())"
        #else
        return rename(source.path, target.path) == 0 ? nil : String(cString: strerror(errno))
        #endif
    }

    /// 只删空目录，返回是否删了。
    static func removeEmptyDirectory(_ url: URL) -> Bool {
        #if os(Windows)
        url.path.withCString(encodedAs: UTF16.self) { RemoveDirectoryW($0) }
        #else
        rmdir(url.path) == 0
        #endif
    }

    /// 只有自己能看的临时目录。
    static func temporaryDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        #if os(Windows)
        // 用户的临时目录本来就只有自己能看。
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #endif
        return url
    }

    /// `fnmatch(pattern, name, 0)`：`*` 可以跨 `/`。
    static func matches(_ pattern: String, _ name: String) -> Bool {
        #if os(Windows)
        glob(Array(pattern)[...], Array(name)[...])
        #else
        fnmatch(pattern, name, 0) == 0
        #endif
    }

    #if os(Windows)
    private static func glob(_ pattern: ArraySlice<Character>, _ name: ArraySlice<Character>) -> Bool {
        guard let first = pattern.first else { return name.isEmpty }
        let rest = pattern.dropFirst()
        switch first {
        case "*": return glob(rest, name) || (!name.isEmpty && glob(pattern, name.dropFirst()))
        case "?": return !name.isEmpty && glob(rest, name.dropFirst())
        case "[":
            guard let character = name.first, let end = rest.dropFirst().firstIndex(of: "]") else { break }
            var set = rest[rest.startIndex..<end]
            let negated = set.first == "!" || set.first == "^"
            if negated { set = set.dropFirst() }
            var found = false
            while let low = set.popFirst() {
                if set.first == "-", let high = set.dropFirst().first {
                    set = set.dropFirst(2)
                    found = found || (low...max(low, high)).contains(character)
                } else {
                    found = found || low == character
                }
            }
            return found != negated && glob(rest[(end + 1)...], name.dropFirst())
        case "\\":
            if let literal = rest.first { return name.first == literal && glob(rest.dropFirst(), name.dropFirst()) }
        default: break
        }
        return name.first == first && glob(rest, name.dropFirst())
    }
    #endif
}
