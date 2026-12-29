import Foundation
import HostingKit
import Observation

/// 托管平台相关的 App 级共享对象：账号、登录流程、API 客户端配置、头像缓存，以及每个打开仓库的托管状态。
///
/// 经 SwiftUI 环境注入（`.environment(services.hosting)`），视图用 `@Environment(HostingServices.self)` 取。
@Observable
final class HostingServices {
    let accounts: AccountStore
    let signIn: SignInCoordinator
    let avatars: AvatarImageStore
    /// 托管仓库选择器的数据（按账号缓存，克隆页反复打开不重拉）。
    let repositoryList = HostedRepositoryListModel()
    @ObservationIgnored let clientConfiguration: HostingClientConfiguration
    /// 系统通知（M6：PR 的 CI 跑完）；`AppServices` 接上，测试里可以是 nil。
    @ObservationIgnored var notifier: AppNotifier?
    @ObservationIgnored private var repositoryModels: [ObjectIdentifier: RepositoryHostingModel] = [:]

    /// `loadAvatarData`：头像下载，默认走网络；离线渲染（宣传片素材）换成本地图片。
    init(accounts: AccountStore, clientConfiguration: HostingClientConfiguration, oauthInfo: [String: Any]?,
         loadAvatarData: @escaping AvatarImageStore.LoadData = AvatarImageStore.download) {
        self.accounts = accounts
        // Gitea 浏览器登录的 token 会过期：账号里登记续期器，客户端按账号向它取 token。
        let refreshConfiguration = clientConfiguration
        accounts.enableTokenRefresh { endpoint, refreshToken in
            try await GiteaOAuthFlow(clientConfiguration: refreshConfiguration).refresh(endpoint: endpoint, refreshToken: refreshToken)
        }
        var configuration = clientConfiguration
        let sources = accounts.tokenSources
        configuration.tokenSource = { sources.source(for: $0) }
        self.clientConfiguration = configuration
        signIn = SignInCoordinator(
            store: accounts,
            clientConfiguration: configuration,
            gitHubOAuth: GitHubOAuthSettings.configuration(infoDictionary: oauthInfo)
        )
        let avatars = AvatarImageStore(resolver: AvatarResolver(accounts: accounts.usableAccounts, configuration: configuration),
                                       loadData: loadAvatarData)
        self.avatars = avatars
        accounts.onChange = { [weak accounts, weak avatars] in
            guard let accounts, let avatars else { return }
            avatars.updateAccounts(accounts.usableAccounts)
        }
    }

    /// App 用：钥匙串 + 标准 UserDefaults；作为测试宿主运行时用内存实现，不碰用户数据。
    static func live(isRunningTests: Bool) -> HostingServices {
#if DEBUG
        let isDevelopmentBuild = true
#else
        let isDevelopmentBuild = false
#endif
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4"
        let store: AccountStore
        if isRunningTests {
            let defaults = UserDefaults(suiteName: "uGitTests.hosting.\(UUID().uuidString)") ?? .standard
            store = AccountStore(defaults: defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        } else {
            store = AccountStore(defaults: .standard, tokens: KeychainTokenStore(), isDevelopmentBuild: isDevelopmentBuild)
        }
        return HostingServices(
            accounts: store,
            clientConfiguration: HostingClientConfiguration(appVersion: version),
            oauthInfo: Bundle.main.infoDictionary
        )
    }

    func client(for account: HostingAccount) -> any HostingClient {
        HostingClients.client(for: account, configuration: clientConfiguration)
    }

    /// `account` 发的请求失败时，错误旁给的一键修复（组织还没批准 uGit 等，见 `HostingErrorPresentation.fix`）。
    func errorFix(for error: any Error, account: HostingAccount) -> HostingErrorFix? {
        HostingErrorPresentation.fix(for: error, account: account, gitHubClientID: signIn.gitHubOAuth?.clientID)
    }

    /// 某个打开仓库的托管状态（PR、CI、发布）。同一个 `RepositoryModel` 返回同一个对象；
    /// 仓库被关闭（模型释放）后对应条目在下次调用时清掉。
    func model(for repository: RepositoryModel) -> RepositoryHostingModel {
        repositoryModels = repositoryModels.filter { $0.value.repository != nil }
        let key = ObjectIdentifier(repository)
        if let existing = repositoryModels[key], existing.repository === repository { return existing }
        let model = RepositoryHostingModel(repository: repository, services: self)
        repositoryModels[key] = model
        return model
    }
}
