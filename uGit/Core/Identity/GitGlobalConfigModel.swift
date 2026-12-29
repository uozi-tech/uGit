import Foundation
import Observation
import GitKit

/// 设置 › Git ›「Git 身份」：用户级（`git config --global`）的 `user.name` / `user.email` / `init.defaultBranch`。
///
/// 只读写用户级那一层：仓库里另配的值在配置页改。git 来自注入的 `client`（App 里现取 `GitEnvironment.client`，
/// 设置改了 git 路径也立刻生效；测试里换成隔离了 `GIT_CONFIG_GLOBAL` 的 git）。
@Observable
final class GitGlobalConfigModel {
    enum State: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    var name = ""
    var email = ""
    var defaultBranch = ""
    private(set) var state: State = .loading
    private(set) var isSaving = false
    /// 最近一次保存的结果（成功提示 / 错误），编辑后清掉。
    private(set) var saveMessage: (text: String, isError: Bool)?
    /// 读到的值：判断有没有改动。
    private var saved = (name: "", email: "", defaultBranch: "")

    @ObservationIgnored private let client: () -> GitClient

    init(client: @escaping () -> GitClient) {
        self.client = client
    }

    var hasChanges: Bool {
        trimmed(name) != saved.name || trimmed(email) != saved.email || trimmed(defaultBranch) != saved.defaultBranch
    }

    /// 不能保存的原因。姓名 / 邮箱都可以留空（留空即从用户级删掉），但填了邮箱就要像个邮箱。
    var validationMessage: String? {
        let email = trimmed(email)
        if !email.isEmpty, !email.contains("@") || email.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) {
            return String(localized: "邮箱格式不正确")
        }
        if trimmed(defaultBranch).contains(where: \.isWhitespace) { return String(localized: "分支名不能包含空格") }
        return nil
    }

    func load() async {
        state = .loading
        let client = client()
        do {
            let identity = try await client.configuredIdentity(scope: .global, in: nil)
            let branch = try await client.configValue("init.defaultBranch", scope: .global, in: nil) ?? ""
            saved = (identity.name ?? "", identity.email ?? "", branch)
            name = saved.name
            email = saved.email
            defaultBranch = saved.defaultBranch
            state = .loaded
        } catch {
            state = .failed(GitErrorPresentation.message(for: error))
        }
    }

    func save() async {
        guard validationMessage == nil, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let client = client()
        let branch = trimmed(defaultBranch)
        if !branch.isEmpty, !(await client.isValidBranchName(branch)) {
            saveMessage = (String(localized: "「\(branch)」不是合法的分支名"), true)
            return
        }
        do {
            try await client.setIdentity(GitIdentity(name: trimmed(name), email: trimmed(email)), scope: .global, in: nil)
            try await client.setConfigValue("init.defaultBranch", branch, scope: .global, in: nil)
            NotificationCenter.default.post(name: .gitIdentityDidChange, object: nil)
            await load()
            saveMessage = (String(localized: "已保存到用户级 git 配置"), false)
        } catch {
            saveMessage = (GitErrorPresentation.message(for: error), true)
        }
    }

    func clearSaveMessage() {
        saveMessage = nil
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
