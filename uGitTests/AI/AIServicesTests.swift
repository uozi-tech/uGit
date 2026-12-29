import AgentKit
import AgentProviders
import Foundation
import Testing
import UDesignKit
@testable import uGit

/// 共享 AI provider + 本地选择（计划 D11）。全部在内存库、内存钥匙串、私有 defaults 上跑（U33）。
@Suite("AI 服务")
@MainActor
struct AIServicesTests {
    private final class Defaults {
        let suite = "uGitTests.ai.\(UUID().uuidString)"
        let defaults: UserDefaults
        init() { defaults = UserDefaults(suiteName: suite)! }
        deinit { UserDefaults().removePersistentDomain(forName: suite) }
    }

    @Test("测试宿主里的 AIServices 是内存库、不同步")
    func liveInTestsIsInMemory() {
        let services = AIServices.live(isRunningTests: true)
        #expect(services.sync == .none)
        #expect(services.providers.isEmpty)
    }

    @Test("配置缺什么报什么：没有 provider / 没选模型 / 缺 Key；本机服务不要 Key")
    func configurationErrors() throws {
        let store = Defaults()
        let ai = AIServices.inMemory(defaults: store.defaults)
        #expect(throws: AIConfigurationError.noProvider) { try ai.configuration() }

        let remote = try ai.add(ProviderDraft(name: "Remote", kind: .openai, baseURL: "https://api.example.com/v1"))
        #expect(throws: AIConfigurationError.noModel("Remote")) { try ai.configuration() }
        ai.select(providerID: remote.id, model: "gpt-x")
        #expect(throws: AIConfigurationError.missingKey("Remote")) { try ai.configuration() }
        #expect(ai.configurationIssue == .missingKey("Remote"), "设置页的提示与 configuration() 同一个判断（不读密钥）")

        let local = try ai.add(ProviderDraft(name: "Ollama", kind: .openai, baseURL: "http://localhost:11434/v1"))
        ai.select(providerID: local.id, model: "llama")
        let configuration = try ai.configuration()
        #expect(configuration.apiKey == nil)
        #expect(configuration.model == "llama")
        #expect(ai.configurationIssue == nil)
    }

    @Test("选择只存本地 defaults；删掉选中的 provider 后退回第一个")
    func localSelection() throws {
        let store = Defaults()
        let ai = AIServices.inMemory(defaults: store.defaults)
        let first = try ai.add(ProviderDraft(name: "A", kind: .anthropic), apiKey: "k1")
        let second = try ai.add(ProviderDraft(name: "B", kind: .openai, baseURL: "https://b.example.com/v1"), apiKey: "k2")
        #expect(ai.activeProvider?.id == first.id, "第一次添加的自动选中")
        ai.select(providerID: second.id, model: "b-model")
        #expect(store.defaults.string(forKey: AIServices.Keys.providerID) == second.id.uuidString)
        #expect(store.defaults.string(forKey: AIServices.Keys.model) == "b-model")
        #expect(try ai.configuration().apiKey == "k2")

        // 同一份 defaults 重建：选择还在。
        let reopened = AIServices.inMemory(defaults: store.defaults)
        #expect(reopened.selectedProviderID == second.id)
        #expect(reopened.selectedModel == "b-model")

        ai.delete(second.id)
        #expect(ai.selectedProviderID == nil)
        #expect(ai.activeProvider?.id == first.id)
        #expect(!ai.hasKey(for: second.id))
        #expect(ai.hasKey(for: first.id))
    }

    @Test("思考深度：只在模型支持时有；按「服务 + 模型」记在本机 defaults，换模型再换回来还在；不支持的档位当默认")
    func reasoningEffort() throws {
        let store = Defaults()
        let ai = AIServices.inMemory(defaults: store.defaults)
        let openai = try ai.add(ProviderDraft(name: "OpenAI", kind: .openai, baseURL: "https://api.example.com/v1"), apiKey: "k")
        let claude = try ai.add(ProviderDraft(name: "Claude", kind: .anthropic), apiKey: "k")

        ai.select(providerID: openai.id, model: "qwen3-coder-plus")
        #expect(ai.reasoningSupport == nil, "认不出的模型不给思考深度")
        ai.setReasoningEffort(.high)
        #expect(ai.reasoningEffort == nil)
        #expect(ai.reasoningRequest(for: try ai.configuration()) == nil)

        ai.select(providerID: openai.id, model: "gpt-5")
        #expect(ai.reasoningSupport?.levels == [.off, .low, .medium, .high])
        #expect(ai.reasoningEffort == nil, "没选过 = 默认")
        ai.setReasoningEffort(.low)
        #expect(ai.reasoningEffort == .low)
        #expect(ai.reasoningRequest(for: try ai.configuration())?.openAIBody["reasoning_effort"] as? String == "low")
        #expect(store.defaults.dictionary(forKey: DefaultsKey.agentReasoningEffort) as? [String: String]
                == ["\(openai.id.uuidString)|gpt-5": "low"], "存在 uGit 自己的 defaults、键与兄弟 App 相同")

        ai.select(providerID: claude.id, model: "claude-opus-4-7")
        #expect(ai.reasoningEffort == nil, "按模型分开记")
        ai.setReasoningEffort(.max)
        #expect(ai.reasoningRequest(for: try ai.configuration())?.effort == .max)

        ai.select(providerID: openai.id, model: "gpt-5")
        #expect(ai.reasoningEffort == .low, "换回来原先的选择还在")
        ai.setReasoningEffort(nil)
        #expect(ai.reasoningEffort == nil)

        // 记着的档位这个模型不支持（gpt-5 没有 max，比如换过同名不同族的模型）：当默认，请求里也不带。
        ai.reasoning.setEffort(.max, providerID: openai.id, model: "gpt-5")
        #expect(ai.reasoningEffort == nil)
        #expect(ai.reasoningRequest(for: try ai.configuration()) == nil)
        ai.setReasoningEffort(.max)
        #expect(ai.reasoning.effort(providerID: openai.id, model: "gpt-5") == .max, "不支持的档位不往里写（原值不动）")
    }

    @Test("模型下拉：每个服务一组，当前选中但不在拉到的列表里的排最前并标注；选中写回本地选择")
    func modelMenu() async throws {
        let store = Defaults()
        let ai = AIServices.inMemory(defaults: store.defaults)
        let a = try ai.add(ProviderDraft(name: "A", kind: .openai, baseURL: "https://a.example.com/v1"), apiKey: "k")
        let b = try ai.add(ProviderDraft(name: "", kind: .anthropic), apiKey: "k")
        ai.modelSource = { provider in
            AgentModelCatalog.Source(providerID: provider.id, endpoint: provider.endpoint.catalogIdentity) {
                provider.kind == .openai ? ["a-1", "a-2"] : ["claude-x"]
            }
        }
        ai.select(providerID: a.id, model: "a-old")
        #expect(AIModelMenu.label(ai) == "a-old")
        #expect(AIModelMenu.selection(ai) == AIModelMenu.itemID(providerID: a.id, model: "a-old"))

        ai.refreshModels()
        await ai.catalog.waitUntilSettled()
        let groups = AIModelMenu.groups(ai)
        #expect(groups.map(\.title) == ["A", "Anthropic"], "没名字的服务用类型名")
        #expect(groups.map(\.status) == [.ready, .ready])
        #expect(groups[0].items.map(\.title) == ["a-old", "a-1", "a-2"])
        #expect(groups[0].items.map(\.detail) == ["不在列表中", nil, nil])
        #expect(groups[1].items.map(\.title) == ["claude-x"])

        AIModelMenu.select(groups[1].items[0], in: ai)
        #expect(ai.activeProvider?.id == b.id)
        #expect(ai.activeModel == "claude-x")
        #expect(store.defaults.string(forKey: AIServices.Keys.model) == "claude-x")
        #expect(AIModelMenu.effortOptions(AgentReasoningSupport(style: .anthropicBudget, levels: [.off, .low])).map(\.label)
                == ["默认", "关闭", "低"])

        // 删掉的服务从目录里清掉。
        ai.delete(a.id)
        ai.refreshModels()
        #expect(ai.catalog.entry(for: a.id) == nil)
    }

    @Test("测试 / 预览用的 AIServices 拉模型列表不发网络请求")
    func inMemoryModelSourceIsOffline() async throws {
        let store = Defaults()
        let ai = AIServices.inMemory(defaults: store.defaults)
        let provider = try ai.add(ProviderDraft(name: "R", kind: .openai, baseURL: "https://unreachable.example.invalid/v1"), apiKey: "k")
        ai.refreshModels(force: true)
        await ai.catalog.waitUntilSettled()
        let entry = try #require(ai.catalog.entry(for: provider.id))
        #expect(entry.error == nil)
        #expect(entry.models.isEmpty)
    }

    @Test("签名 entitlement 解析：共享容器与共享钥匙串组")
    func entitlementParsing() {
        let signed = AIEntitlements.parse(
            containers: ["iCloud.com.uozi.shared"],
            keychainGroups: ["B4MSBHVSCA.com.uozi.uGit", "B4MSBHVSCA.com.uozi.shared"])
        #expect(signed.hasSharedContainer)
        #expect(signed.sharedKeychainGroup == "B4MSBHVSCA.com.uozi.shared")

        let unsigned = AIEntitlements.parse(containers: [], keychainGroups: [])
        #expect(!unsigned.hasSharedContainer)
        #expect(unsigned.sharedKeychainGroup == nil)
    }
}

/// 签名 entitlement 的约束（AgentProviders 的要求）：共享 iCloud 容器、共享钥匙串组**不能排第一**
/// （排第一会成为默认组，uGit 自己的托管令牌就跑进共享组了）。登录项 launcher 必须沙盒。
@Suite("签名 entitlement")
struct EntitlementTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.root.appending(path: path))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test("App：共享容器、CloudKit、共享钥匙串组在自己的组之后")
    func appEntitlements() throws {
        let app = try plist("uGit/uGit.entitlements")
        #expect(app["com.apple.developer.icloud-container-identifiers"] as? [String] == [ProviderStoreContainer.sharedCloudKitContainerID])
        #expect(app["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"])
        #expect(app["com.apple.developer.icloud-container-environment"] as? String == "Production")
        let groups = try #require(app["keychain-access-groups"] as? [String])
        #expect(groups.first == "$(AppIdentifierPrefix)com.uozi.uGit", "第一个组是默认组，必须是 uGit 自己的")
        #expect(groups.contains("$(AppIdentifierPrefix)\(ProviderKeychain.accessGroupSuffix)"))
        #expect(app["com.apple.security.app-sandbox"] == nil, "uGit 主程序不开沙盒（计划 D3）")
    }

    @Test("登录项 launcher 开沙盒")
    func launcherEntitlements() throws {
        let launcher = try plist("uGitBackgroundLauncher/uGitBackgroundLauncher.entitlements")
        #expect(launcher["com.apple.security.app-sandbox"] as? Bool == true)
    }
}
