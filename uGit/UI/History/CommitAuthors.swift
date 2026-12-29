import AppKit
import GitKit
import HostingKit

/// 提交的署名：作者在前，`Co-authored-by` 的共同作者在后（GitKit 已去掉与作者同邮箱的、重复的）。
/// 历史表格、提交详情、图谱共用。
enum CommitAuthors {
    /// 「A」/「A 和 B」/「A 和另外 N 人」（同 GitHub Desktop 的 CommitAttribution）。
    static func attribution(_ commit: GitCommit) -> String {
        attribution(author: commit.author.name, coAuthors: commit.coAuthors.map(\.name))
    }

    static func attribution(author: String, coAuthors: [String]) -> String {
        switch coAuthors.count {
        case 0: author
        case 1: String(localized: "\(author) 和 \(coAuthors[0])")
        default: String(localized: "\(author) 和另外 \(coAuthors.count) 人")
        }
    }

    /// 悬停 / 无障碍里列全：每人一行「名字 <邮箱>」。
    static func fullList(_ commit: GitCommit) -> String {
        ([GitCoAuthor(name: commit.author.name, email: commit.author.email)] + commit.coAuthors)
            .map { "\($0.name) <\($0.email)>" }
            .joined(separator: "\n")
    }

    /// 头像占位的首字母。
    static func initial(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    /// 作者在前、共同作者在后的头像身份。
    static func identities(for commit: GitCommit, endpoint: HostingEndpoint?) -> [AvatarIdentity] {
        [AvatarIdentity(name: commit.author.name, email: commit.author.email, endpoint: endpoint)]
            + commit.coAuthors.map { AvatarIdentity(name: $0.name, email: $0.email, endpoint: endpoint) }
    }

    /// 仓库托管端点：已解析到托管仓库用它的端点，否则按 remote 推断（未登录也能取 GitHub / Gravatar 邮箱头像）。
    static func endpoint(_ model: RepositoryHostingModel?) -> HostingEndpoint? {
        guard let model else { return nil }
        if let context = model.context { return context.endpoint }
        guard let repository = model.repository else { return nil }
        return HostedRepositoryResolver.resolve(remotes: repository.remotes, accounts: [])?.inferredEndpoint
    }
}

/// 提交行的头像（作者 + 第一位共同作者）：从 `AvatarImageStore` 取图、为可见行发请求。历史表格与图谱共用。
final class CommitAvatarProvider {
    private weak var store: AvatarImageStore?
    private weak var model: RepositoryHostingModel?

    func bind(store: AvatarImageStore, model: RepositoryHostingModel?) {
        self.store = store
        self.model = model
    }

    private var endpoint: HostingEndpoint? { CommitAuthors.endpoint(model) }

    func author(of commit: GitCommit) -> NSImage? {
        store?.image(for: AvatarIdentity(name: commit.author.name, email: commit.author.email, endpoint: endpoint))
    }

    func coAuthor(of commit: GitCommit) -> NSImage? {
        guard let first = commit.coAuthors.first else { return nil }
        return store?.image(for: AvatarIdentity(name: first.name, email: first.email, endpoint: endpoint))
    }

    /// 为这些行请求作者与第一位共同作者的头像（替换掉尚未开始的旧队列）。
    func request(_ commits: [GitCommit]) {
        let endpoint = endpoint
        store?.request(commits.flatMap { CommitAuthors.identities(for: $0, endpoint: endpoint).prefix(2) })
    }
}
