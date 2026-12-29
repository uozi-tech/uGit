import Foundation
import Observation

/// 仓库级「只读模式」（计划 §6.1 / §6.2）：打开后内置助手只剩读工具、`run_git` 只放行只读命令，
/// 命令行的 `review` / `pr-create` 也一律拒绝（`repository_readonly`）。按仓库路径存在本机 defaults。
@Observable
final class RepositoryAccess {
    /// 偏好键（`DefaultsKey` 表的别名）。
    static let key = DefaultsKey.agentReadOnlyRepositories

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var readOnlyPaths: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        readOnlyPaths = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func isReadOnly(_ path: String) -> Bool {
        readOnlyPaths.contains(Self.normalized(path))
    }

    func setReadOnly(_ readOnly: Bool, for path: String) {
        let key = Self.normalized(path)
        if readOnly { readOnlyPaths.insert(key) } else { readOnlyPaths.remove(key) }
        defaults.set(readOnlyPaths.sorted(), forKey: Self.key)
    }

    nonisolated static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
