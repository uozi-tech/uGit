import Foundation
import HostingKit
import Observation

/// 托管仓库选择器选中的结果：交给克隆页填地址。
struct HostedRepositorySelection: Equatable {
    var repository: HostingRepository
    var account: HostingAccount
    /// HTTPS 克隆地址（账号令牌经凭据提供者自动认证）。
    var cloneURL: URL
    /// SSH 地址（平台给了才有）。
    var sshURL: String?
}

/// 选择器里的一组仓库（按 owner 分组）。
struct HostedRepositoryGroup: Equatable, Identifiable {
    var title: String
    /// 账号自己名下的仓库组。
    var isOwn: Bool
    var repositories: [HostingRepository]
    var id: String { (isOwn ? "#own:" : "") + title }
}

/// 过滤与分组（纯逻辑）：`owner/name` 包含关键词（不区分大小写，空格分隔的多个词都要命中）；
/// 账号自己的仓库排第一组（标题「我的仓库」由界面给），其余按 owner 字母序；组内按最近推送倒序。
enum HostedRepositoryFilter {
    static func groups(_ repositories: [HostingRepository], login: String, query: String) -> [HostedRepositoryGroup] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let matched = repositories.filter { repository in
            let haystack = repository.fullName.lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
        // owner 不区分大小写（同一个 owner 在不同接口里大小写可能不一致）。
        let byOwner = Dictionary(grouping: matched) { $0.owner.login.lowercased() }
        let own = login.lowercased()
        return byOwner
            .map { owner, repositories in
                HostedRepositoryGroup(
                    title: repositories[0].owner.login,
                    isOwn: owner == own,
                    repositories: repositories.sorted {
                        ($0.pushedAt ?? .distantPast, $1.fullName.lowercased()) > ($1.pushedAt ?? .distantPast, $0.fullName.lowercased())
                    }
                )
            }
            .sorted { lhs, rhs in
                if lhs.isOwn != rhs.isOwn { return lhs.isOwn }
                return lhs.title.lowercased() < rhs.title.lowercased()
            }
    }
}

/// 某个账号能访问的仓库列表（边加载边显示）。结果按账号缓存在 `HostingServices` 生命周期内。
@Observable
final class HostedRepositoryListModel {
    private(set) var repositories: [HostingRepository] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var loadedAccountID: String?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cache: [String: [HostingRepository]] = [:]

    func load(account: HostingAccount, client: any HostingClient, force: Bool = false) {
        if !force, loadedAccountID == account.identifier, !isLoading, errorMessage == nil { return }
        task?.cancel()
        loadedAccountID = account.identifier
        errorMessage = nil
        if !force, let cached = cache[account.identifier] {
            repositories = cached
            return
        }
        repositories = []
        isLoading = true
        let id = account.identifier
        task = Task { [weak self] in
            do {
                for try await page in client.userRepositories() {
                    guard let self, self.loadedAccountID == id else { return }
                    self.repositories.append(contentsOf: page)
                }
                guard let self, self.loadedAccountID == id else { return }
                self.cache[id] = self.repositories
                self.isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.loadedAccountID == id else { return }
                self.errorMessage = HostingErrorPresentation.message(for: error)
                self.isLoading = false
            }
        }
    }
}
