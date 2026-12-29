import AgentKit
import AgentProviders
import CoreData
import Foundation
import Observation
import Security
import SwiftData

/// 三个 app 共享的 AI provider（uAppKit `AgentProviders`，计划 D11），加上 uGit 本地的选择。
///
/// - provider 存在共享 CloudKit 容器 `iCloud.com.uozi.shared` 镜像的 SwiftData 库里，store 文件在
///   `~/Library/Application Support/uGit/providers.store`；API Key 在共享钥匙串组 `<Team>.com.uozi.shared`。
/// - **当前选中的 provider / 模型只存在 uGit 本地**（`UserDefaults`），不写回共享记录：否则在 uGit 里
///   切模型会悄悄改掉 uTerm / uTable 的选择。
/// - 测试宿主用内存库（`cloudKitDatabase: .none`）+ 内存钥匙串 + 私有 defaults，不启动同步（U33）。
///   没签进 iCloud / 钥匙串 entitlement 的构建（`make build` 的不签名 Debug）自动退回只存本机。
///
/// 视图只读 `providers`（`ProviderSnapshot` 值，按值判等），不直接观察 `@Model`：iCloud 合并时
/// 不会整列表逐行重算（ux-lessons A4 / U33）。
@Observable
final class AIServices {
    /// 本地偏好键（`DefaultsKey` 表的别名）。
    enum Keys {
        static let providerID = DefaultsKey.aiSelectedProviderID
        static let model = DefaultsKey.aiSelectedModel
        static let commitPrompt = DefaultsKey.aiCommitMessagePrompt
    }

    let store: ProviderStore
    let catalog: AgentModelCatalog
    /// 每个「provider + 模型」挑的思考深度（AgentKit，键 `DefaultsKey.agentReasoningEffort`），与 uTerm / uTable
    /// 同一套取值与存法；存在 uGit 自己的 defaults 里，测试用私有 defaults。
    let reasoning: AgentReasoningPreferences
    /// 实际生效的同步方式（没有 entitlement / 建库失败时是 `.none`）。
    let sync: ProviderStoreContainer.Sync
    /// 建共享库失败、退回本机库时的原因（设置页显示）。
    let syncFallbackReason: String?
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// 拉一个 provider 模型列表的方式。App 里请求端点的 `/models`；测试 / 预览（`inMemory`）换成本地桩，
    /// 不发网络请求。
    @ObservationIgnored var modelSource: (ProviderSnapshot) -> AgentModelCatalog.Source

    private(set) var providers: [ProviderSnapshot] = []

    /// API Key 存在钥匙串里，不在 `providers` 快照中：保存 / 删除 Key 之后加一，拿着旧配置的地方（助手会话）
    /// 靠它知道要重取。只是「可能变了」的信号，是否真的要重建由使用方比较配置决定。
    private(set) var credentialRevision = 0

    /// 每个 provider 有没有存 Key（`reload` / `credentialsDidChange` 时从钥匙串查一遍）。界面只读这张表：
    /// 查钥匙串会把密钥本身读出来（`kSecReturnData`），不能放在 `body` 里每次重绘都跑。
    private(set) var keyPresence: [UUID: Bool] = [:]

    /// Key 写进（或移出）钥匙串之后调用。
    func credentialsDidChange() {
        credentialRevision += 1
        refreshKeyPresence()
    }

    /// 重新查一遍各 provider 有没有 Key（设置页打开时也调：别的 app 可能经 iCloud 钥匙串改过）。
    func refreshKeyPresence() {
        let presence = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, store.hasKey(for: $0.id)) })
        if presence != keyPresence { keyPresence = presence }
    }

    var selectedProviderID: UUID? {
        didSet { defaults.set(selectedProviderID?.uuidString, forKey: Keys.providerID) }
    }

    var selectedModel: String {
        didSet { defaults.set(selectedModel, forKey: Keys.model) }
    }

    /// 自定义提交信息提示词（空 = 用 CommitMessageKit 的默认提示词）。
    var commitPrompt: String {
        didSet { defaults.set(commitPrompt, forKey: Keys.commitPrompt) }
    }

    init(container: ModelContainer, secrets: any ProviderSecretStore, defaults: UserDefaults,
         sync: ProviderStoreContainer.Sync, syncFallbackReason: String? = nil) {
        self.container = container
        self.store = ProviderStore(context: container.mainContext, secrets: secrets)
        self.catalog = AgentModelCatalog(defaults: defaults, describe: ProviderModelCatalog.describe)
        self.reasoning = AgentReasoningPreferences(defaults: defaults)
        self.modelSource = { ProviderModelCatalog.source(for: $0, secrets: secrets) }
        self.sync = sync
        self.syncFallbackReason = syncFallbackReason
        self.defaults = defaults
        selectedProviderID = defaults.string(forKey: Keys.providerID).flatMap(UUID.init(uuidString:))
        selectedModel = defaults.string(forKey: Keys.model) ?? ""
        commitPrompt = defaults.string(forKey: Keys.commitPrompt) ?? ""
        reload()
        // CloudKit 导入后（别的 app / 设备改了 provider）重读一次快照。
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        })
    }

    /// 测试 / 预览：内存库、内存钥匙串、给定 defaults。
    static func inMemory(defaults: UserDefaults, secrets: any ProviderSecretStore = InMemoryProviderSecretStore()) -> AIServices {
        let container = try! ProviderStoreContainer.makeInMemory()
        let services = AIServices(container: container, secrets: secrets, defaults: defaults, sync: .none)
        services.modelSource = { provider in
            AgentModelCatalog.Source(providerID: provider.id, endpoint: provider.endpoint.catalogIdentity) { [] }
        }
        return services
    }

    /// App 用：共享 CloudKit 容器 + 共享钥匙串组。测试宿主走 `inMemory`。
    static func live(isRunningTests: Bool) -> AIServices {
        if isRunningTests {
            let defaults = UserDefaults(suiteName: "uGitTests.ai.\(UUID().uuidString)") ?? .standard
            return inMemory(defaults: defaults)
        }
        let entitlements = AIEntitlements.current
        let secrets = ProviderKeychain(accessGroup: entitlements.sharedKeychainGroup)
        var sync: ProviderStoreContainer.Sync = entitlements.hasSharedContainer ? .shared : .none
        var fallback: String? = entitlements.hasSharedContainer
            ? nil : String(localized: "此构建不含 iCloud 权限，模型服务仅保存在本机。")
        let container: ModelContainer
        do {
            let directory = try ProviderStoreContainer.applicationSupportDirectory(appDirectoryName: "uGit")
            do {
                container = try ProviderStoreContainer.make(directory: directory, sync: sync)
            } catch where sync != .none {
                fallback = String(localized: "连接 iCloud 失败，模型服务暂时只保存在本机：\(error.localizedDescription)")
                sync = .none
                container = try ProviderStoreContainer.make(directory: directory, sync: .none)
            }
        } catch {
            fallback = String(localized: "无法打开模型服务库，本次仅保存在内存中：\(error.localizedDescription)")
            sync = .none
            container = try! ProviderStoreContainer.makeInMemory()
        }
        return AIServices(container: container, secrets: secrets, defaults: .standard, sync: sync, syncFallbackReason: fallback)
    }

    // MARK: - provider

    func reload() {
        let snapshots = store.snapshots()
        if snapshots != providers { providers = snapshots }
        refreshKeyPresence()
    }

    func provider(id: UUID) -> ProviderSnapshot? {
        providers.first { $0.id == id }
    }

    /// 当前生效的 provider：本地选中的，被删了就退回排第一的。
    var activeProvider: ProviderSnapshot? {
        if let selectedProviderID, let match = provider(id: selectedProviderID) { return match }
        return providers.first
    }

    /// 当前生效的模型：本地选中的；没选时用 provider 的模型提示。
    var activeModel: String {
        let trimmed = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return activeProvider?.defaultModel ?? ""
    }

    func select(providerID: UUID, model: String) {
        selectedProviderID = providerID
        selectedModel = model
    }

    @discardableResult
    func add(_ draft: ProviderDraft, id: UUID = UUID(), apiKey: String? = nil) throws -> ProviderSnapshot {
        let provider = store.add(name: draft.name, kind: draft.kind, baseURL: draft.baseURL, id: id)
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try store.saveKey(apiKey, for: provider.id)
            credentialsDidChange()
        }
        reload()
        if selectedProviderID == nil { selectedProviderID = provider.id }
        return provider.snapshot
    }

    func update(_ id: UUID, with draft: ProviderDraft) {
        guard let provider = store.provider(id: id) else { return }
        store.update(provider, name: draft.name, kind: draft.kind, baseURL: draft.baseURL)
        reload()
    }

    /// 删除（连同钥匙串里的 Key）。返回 Key 删除失败的原因（行已经删掉）。
    @discardableResult
    func delete(_ id: UUID) -> String? {
        guard let provider = store.provider(id: id) else { return nil }
        let error = store.delete(provider)
        credentialsDidChange()
        if selectedProviderID == id {
            selectedProviderID = nil
            selectedModel = ""
        }
        reload()
        return error.map(LLMServiceError.describe)
    }

    /// 按缓存的 `keyPresence` 答，不碰钥匙串。
    func hasKey(for id: UUID) -> Bool { keyPresence[id] ?? false }

    /// 现在的配置缺什么（同 `configuration()` 的判断，但 Key 只看 `keyPresence`、不把密钥读出来）；够用时为 nil。
    var configurationIssue: AIConfigurationError? {
        guard let provider = activeProvider else { return .noProvider }
        guard !activeModel.isEmpty else { return .noModel(provider.name) }
        if !hasKey(for: provider.id), !AIConfiguration.isLocal(provider.endpoint) { return .missingKey(provider.name) }
        return nil
    }

    /// 打开模型下拉时调：清掉已删除 provider 的列表，刷新过期 / 出错 / 换了端点的；`force` 全部重拉。
    func refreshModels(force: Bool = false) {
        catalog.retainOnly(Set(providers.map(\.id)))
        catalog.refresh(providers.map(modelSource), force: force)
    }

    // MARK: - 思考深度

    /// 当前模型支持的思考深度（按 provider 协议与模型家族判定）；认不出 = nil，输入区不显示、请求也不带。
    var reasoningSupport: AgentReasoningSupport? {
        guard let provider = activeProvider else { return nil }
        let model = activeModel
        guard !model.isEmpty else { return nil }
        return AgentReasoningSupport.resolve(protocol: provider.kind.wireProtocol, modelID: model)
    }

    /// 当前模型选中的档位；nil = 默认。存着的档位这个模型不支持（换过模型族）也当默认。
    var reasoningEffort: AgentReasoningEffort? {
        guard let support = reasoningSupport, let provider = activeProvider,
              let effort = reasoning.effort(providerID: provider.id, model: activeModel),
              support.levels.contains(effort) else { return nil }
        return effort
    }

    /// 给当前模型记下档位（nil = 回到默认）；模型不支持思考深度或不支持这一档时不记。下一次请求就生效，不必重建会话。
    func setReasoningEffort(_ effort: AgentReasoningEffort?) {
        guard let provider = activeProvider, let support = reasoningSupport else { return }
        if let effort, !support.levels.contains(effort) { return }
        reasoning.setEffort(effort, providerID: provider.id, model: activeModel)
    }

    /// 这次请求该带的思考参数（没选 / 模型不支持都是 nil）。
    func reasoningRequest(for configuration: AIConfiguration) -> AgentReasoningRequest? {
        reasoning.request(providerID: configuration.provider.id, protocol: configuration.provider.kind.wireProtocol,
                          model: configuration.model)
    }

    // MARK: - 请求配置

    /// 给提交信息生成与内置助手用的配置。没配好时抛出说明原因的错误。
    func configuration() throws(AIConfigurationError) -> AIConfiguration {
        guard let provider = activeProvider else { throw .noProvider }
        let model = activeModel
        guard !model.isEmpty else { throw .noModel(provider.name) }
        let key = store.apiKey(for: provider.id)
        if key == nil, !AIConfiguration.isLocal(provider.endpoint) { throw .missingKey(provider.name) }
        return AIConfiguration(provider: provider, model: model, apiKey: key)
    }
}

/// 一次 AI 请求要用的东西（值类型，可以跨 actor 传）。
nonisolated struct AIConfiguration: Sendable, Equatable {
    var provider: ProviderSnapshot
    var model: String
    /// nil = 不带鉴权头（本机 Ollama / LM Studio）。
    var apiKey: String?

    static func isLocal(_ endpoint: ProviderEndpoint) -> Bool {
        guard let host = URLComponents(string: endpoint.baseURL)?.host else { return false }
        return AgentEndpointPolicy.isLoopback(host)
    }
}

nonisolated enum AIConfigurationError: Error, Equatable, CustomStringConvertible {
    case noProvider
    case noModel(String)
    case missingKey(String)

    var description: String {
        switch self {
        case .noProvider:
            String(localized: "还没有配置模型服务：请在「设置 › AI」中添加")
        case .noModel(let name):
            String(localized: "还没有为「\(name)」选择模型：请在「设置 › AI」中选择")
        case .missingKey(let name):
            String(localized: "「\(name)」还没有保存 API Key：请在「设置 › AI」中填写")
        }
    }
}

/// 进程自己签进去的 entitlement（不签名的开发构建一项都没有）。
nonisolated struct AIEntitlements: Equatable {
    var hasSharedContainer: Bool
    /// 完整的共享钥匙串组（`<Team>.com.uozi.shared`）；没有时为 nil（落到默认组，不共享）。
    var sharedKeychainGroup: String?

    static var current: AIEntitlements {
        guard let task = SecTaskCreateFromSelf(nil) else { return AIEntitlements(hasSharedContainer: false, sharedKeychainGroup: nil) }
        let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String] ?? []
        let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String] ?? []
        return parse(containers: containers, keychainGroups: groups)
    }

    static func parse(containers: [String], keychainGroups: [String]) -> AIEntitlements {
        AIEntitlements(
            hasSharedContainer: containers.contains(ProviderStoreContainer.sharedCloudKitContainerID),
            sharedKeychainGroup: keychainGroups.first { $0.hasSuffix("." + ProviderKeychain.accessGroupSuffix) }
        )
    }
}
