import Foundation
import Observation
import GitKit
import HostingKit

/// 「设置 git 身份」弹窗的状态（首次启动、提交前、新建仓库首个提交前、git 报 Please tell me who you are）。
///
/// 写入经注入的 `GitClient`（App 里是 `GitEnvironment.client`，测试里是隔离了 `GIT_CONFIG_GLOBAL` 的 git），
/// 用户级走 `git config --global`，「只用于这个仓库」走 `git config --local`。
@Observable
final class GitIdentityPrompt: Identifiable {
    enum Reason: Equatable {
        /// 首次启动发现用户级没有身份。
        case onboarding
        /// 提交前检查发现缺身份。
        case beforeCommit
        /// 新建仓库、首个提交前。
        case newRepository
        /// git 自己报了缺身份（合并、拣选、储藏等会建提交的操作）。
        case operationFailed
    }

    let id = UUID()
    let reason: Reason
    /// 可选「只用于这个仓库」时的仓库；`nil` 时只能写用户级。
    let repository: URL?
    var name: String
    var email: String
    var scope: GitConfigScope = .global
    private(set) var isSaving = false
    private(set) var errorMessage: String?

    @ObservationIgnored let client: GitClient
    /// 关闭弹窗：`true` 表示已保存且 git 能拿到身份。只回调一次。
    @ObservationIgnored private var onFinish: ((Bool) -> Void)?

    init(reason: Reason, repository: URL?, current: GitIdentity, client: GitClient, onFinish: @escaping (Bool) -> Void) {
        self.reason = reason
        self.repository = repository
        self.name = current.name ?? ""
        self.email = current.email ?? ""
        self.client = client
        self.onFinish = onFinish
    }

    /// 不能保存时的原因（显示在按钮旁）。
    var validationMessage: String? {
        Self.validate(name: name, email: email)
    }

    static func validate(name: String, email: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return String(localized: "填写姓名") }
        if email.isEmpty { return String(localized: "填写邮箱") }
        // git 本身不校验邮箱格式，这里只拦明显填错的（漏了 @、带空格、带尖括号会把署名拼坏）。
        if !email.contains("@") || email.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) {
            return String(localized: "邮箱格式不正确")
        }
        if name.contains(where: { $0 == "<" || $0 == ">" || $0.isNewline }) { return String(localized: "姓名不能包含 < > 或换行") }
        return nil
    }

    /// 用托管账号填空着的栏（已填的不覆盖）。
    func fill(from account: HostingAccount) {
        guard let suggestion = Self.suggestion(from: account) else { return }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { name = suggestion.name ?? "" }
        if email.trimmingCharacters(in: .whitespaces).isEmpty { email = suggestion.email ?? "" }
    }

    /// 托管账号推荐的身份：显示名（没有时 login）+ 主邮箱（已验证优先），都没有时用 GitHub 的隐私邮箱。
    static func suggestion(from account: HostingAccount) -> GitIdentity? {
        let verified = account.emails.filter(\.isVerified)
        let email = verified.first(where: \.isPrimary)?.email
            ?? verified.first?.email
            ?? account.emails.first?.email
            ?? account.stealthEmailHost.map { "\(account.id)+\(account.login)@\($0)" }
        return GitIdentity(name: account.friendlyName, email: email)
    }

    func save() async {
        guard validationMessage == nil, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        let identity = GitIdentity(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                   email: email.trimmingCharacters(in: .whitespacesAndNewlines))
        let target = scope == .repository ? repository : nil
        do {
            try await client.setIdentity(identity, scope: repository == nil ? .global : scope, in: target)
            NotificationCenter.default.post(name: .gitIdentityDidChange, object: nil)
            // 写完再核一遍：仓库级配置里可能有空值覆盖（`user.name =`），或 includeIf 指向别处。
            if try await client.hasExplicitIdentity(in: repository) {
                finish(saved: true)
            } else {
                errorMessage = String(localized: "已写入，但 git 仍然读取不到身份：请检查仓库配置中是否有空的 user.name / user.email 将其覆盖。")
            }
        } catch {
            errorMessage = GitErrorPresentation.message(for: error)
        }
    }

    func cancel() {
        finish(saved: false)
    }

    private func finish(saved: Bool) {
        let callback = onFinish
        onFinish = nil
        callback?(saved)
    }
}

/// 提交前检查发现缺 git 身份、又没有窗口能弹身份弹窗时抛出（文案见 `GitErrorPresentation`）。
nonisolated struct GitIdentityMissing: Error, Equatable {}
