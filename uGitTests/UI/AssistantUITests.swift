import AgentKit
import AgentProviders
import AgentRuntime
import AgentRuntimeUI
import AppKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 助手面板：输入区的模型 / 思考深度下拉、标题与入口的图标。AI 配置在内存库 + 私有 defaults，
    /// 模型列表用本地桩（不发网络请求）。
    @Suite("助手面板")
    struct AssistantPanelUI {
        private let size = NSSize(width: 380, height: 620)

        private struct Setup {
            let fixture: UIFixture
            let ai: AIServices
            let provider: UUID
            let model: RepositoryModel
            let assistant: AssistantModel
        }

        private func makeSetup(model selected: String, replies: [[LLMEvent]] = []) async throws -> Setup {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            let ai = AIServices.inMemory(defaults: fixture.defaults)
            let entry = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "sk-test")
            ai.modelSource = { provider in
                AgentModelCatalog.Source(providerID: provider.id, endpoint: provider.endpoint.catalogIdentity) {
                    ["qwen3-coder-plus", "gpt-5"]
                }
            }
            ai.select(providerID: entry.id, model: selected)
            let environment = fixture.environment
            let hub = AgentHub(ai: ai, access: RepositoryAccess(defaults: fixture.defaults),
                               reviews: ReviewCenter(client: { environment.client }), hosting: nil,
                               chats: AgentHub.makeChatContainer(inMemory: true))
            hub.makeProvider = { _ in ScriptedAssistantProvider(replies) }
            let model = RepositoryModel(root: url, environment: environment, credentials: fixture.credentials)
            let assistant = AssistantModel(hub: hub)
            assistant.repositoryDidChange(model)
            return Setup(fixture: fixture, ai: ai, provider: entry.id, model: model, assistant: assistant)
        }

        /// 模型下拉的触发器（AX 标签「模型」、值是模型名）。
        private func modelTrigger(in window: NSWindow, showing model: String) async -> UIProbe.Node? {
            await UIProbe.waitForNode(in: window) {
                $0.isButton && $0.label == "模型" && (UIProbe.value("accessibilityValue", of: $0.object) as? String) == model
            }
        }

        private func mount(_ setup: Setup) async -> NSWindow {
            await UIProbe.mount(AssistantPanel(assistant: setup.assistant), size: size)
        }

        /// 按下触发器，等子面板出来，返回面板的内容视图。
        private func open(_ trigger: UIProbe.Node, in window: NSWindow) async throws -> NSView {
            #expect(trigger.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            return try #require(window.childWindows?.first?.contentView)
        }

        private func node(in panel: NSView, _ predicate: @escaping (UIProbe.Node) -> Bool) async -> UIProbe.Node? {
            var found: UIProbe.Node?
            await UIProbe.waitUntil(timeout: .seconds(5)) {
                found = UIProbe.nodes(in: panel).first(where: predicate)
                return found != nil
            }
            return found
        }

        @Test("输入区左下是模型下拉：点开列出服务的可用模型，选中写回本地选择；模型名与输入框文字左对齐")
        func modelMenu() async throws {
            let setup = try await makeSetup(model: "qwen3-coder-plus")
            let window = await mount(setup)
            defer { setup.model.stop(); UIProbe.close(window); _ = setup.fixture }

            let trigger = try #require(await modelTrigger(in: window, showing: "qwen3-coder-plus"), "输入区没有模型下拉")
            #expect(UIProbe.nodes(in: window).first { $0.label == "思考深度" } == nil,
                    "qwen3-coder-plus 不支持思考深度，不该出现")

            // 对齐：模型名（下拉触发器内缩 6pt 的文字）与输入框文字（文本视图的左缘）起点在同一条竖线上。
            // 原先是一段贴着卡片内边的裸文字，比占位文字靠左 6pt。
            let content = try #require(window.contentView)
            let field = try #require(UIProbe.views(of: NSTextView.self, in: content).first { $0.isEditable })
            let fieldTextX = field.convert(field.bounds, to: nil).minX + (field.textContainer?.lineFragmentPadding ?? 0)
            let triggerFrame = try #require(UIProbe.windowFrame(of: trigger, in: window))
            #expect(abs(triggerFrame.minX + 6 - fieldTextX) <= 1.5,
                    "模型名没和输入框文字对齐：触发器 \(triggerFrame)，输入框文字起点 \(fieldTextX)")

            // 输入区一出现就刷新模型列表（浮层内容在展开那一刻定格，等点开再拉就只看到「加载中」）。
            #expect(await UIProbe.waitUntil { setup.ai.catalog.entry(for: setup.provider)?.models == ["qwen3-coder-plus", "gpt-5"] })
            let panel = try await open(trigger, in: window)
            let row = try #require(await node(in: panel) { $0.isButton && $0.label == "gpt-5" }, "模型列表里没有 gpt-5")
            #expect(row.press())
            #expect(await UIProbe.waitUntil { setup.ai.activeModel == "gpt-5" })
            #expect(setup.fixture.defaults.string(forKey: AIServices.Keys.model) == "gpt-5")
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty }, "选中后下拉应收起")
            #expect(await UIProbe.waitUntil { setup.assistant.session != nil && setup.assistant.desiredKey.contains("gpt-5") })
            // 会话按新模型重建（面板的 onChange(desiredKey)）。
            #expect(await modelTrigger(in: window, showing: "gpt-5") != nil)
        }

        @Test("助手回复按块级 Markdown 排：标题、列表不原样露出 `##` / `-`")
        func blockMarkdownReply() async throws {
            let reply = """
            近一周共有 **21** 个提交。

            ## 按人看

            **0xJacky（14 个）**
            - **安全**：新增 `internal/config/secret_reference.go`
            - **集群同步**：新引入异步批次任务
            """
            let setup = try await makeSetup(model: "gpt-5", replies: [[.text(reply)]])
            let window = await mount(setup)
            defer { setup.model.stop(); UIProbe.close(window); _ = setup.fixture }

            let session = try #require(setup.assistant.session)
            await session.send(userMessage: "最近一周谁改了什么？")
            let content = try #require(window.contentView)

            // 段落、列表项排在只读 NSTextView 里，标题是单独一块文字。
            func renderedTexts() -> [String] {
                UIProbe.views(of: NSTextView.self, in: content).filter { !$0.isEditable }.map(\.string)
                    + UIProbe.nodes(in: window).compactMap(\.label)
            }
            #expect(await UIProbe.waitUntil { renderedTexts().contains { $0.contains("新引入异步批次任务") } },
                    "回复没画出来")
            let texts = renderedTexts()
            #expect(texts.contains("按人看"), "标题没有单独成块：\(texts)")
            #expect(!texts.contains { $0.contains("## ") }, "标题标记原样露出：\(texts)")
            #expect(!texts.contains { $0.hasPrefix("- ") || $0.contains("\n- ") }, "列表标记原样露出：\(texts)")
            #expect(!texts.contains { $0.contains("**") }, "加粗标记原样露出：\(texts)")
        }

        @Test("空状态图标与标题栏开关一致（消息气泡）")
        func emptyStateSymbol() {
            #expect(AssistantPanel.text.emptySystemImage == AssistantSymbol.outline)
        }

        @Test("历史对话下拉：落影只有一层（.anchoredPanel 给的），内容不再自带一层叠上去")
        func historyDropdownShadow() async throws {
            let setup = try await makeSetup(model: "qwen3-coder-plus")
            let window = await mount(setup)
            defer { setup.model.stop(); UIProbe.close(window); _ = setup.fixture }

            let trigger = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "历史对话" })
            let content = try await open(trigger, in: window)
            #expect(await node(in: content) { $0.isButton && $0.label.contains("新建对话") } != nil)
            await UIProbe.settle(200)
            let rep = await UIProbe.render(content, appearance: .aqua)
            // 每行最深的 alpha；浮层卡片本身不透明，卡片下沿以下是落影。
            let rows = (0..<rep.pixelsHigh).map { y in
                stride(from: 0, to: rep.pixelsWide, by: 2).reduce(CGFloat(0)) { max($0, rep.colorAt(x: $1, y: y)?.alphaComponent ?? 0) }
            }
            let cardBottom = try #require(rows.lastIndex { $0 > 0.99 }, "没渲染出浮层卡片")
            let shadow = rows[(cardBottom + 1)...].max() ?? 0
            // 一层 md 落影（浅色 0.12）在卡片下方实测 ≈ 0.027；两层叠加（uAppKit 1.21.3 的历史下拉）≈ 0.055，
            // 屏幕上外层把内层阴影再往下推，在浮层 24pt 透明边的外沿被窗口截断，成了下拉下方一块发灰的「空白」。
            #expect(shadow < 0.04, "历史下拉的落影叠了两层：卡片下方 alpha \(shadow)")
            #expect(rows.last ?? 1 < 0.01, "落影没在透明边里散尽")
        }

        @Test("思考深度：模型支持时才出现在模型旁边；选一档记到本机，选「默认」清掉")
        func effortMenu() async throws {
            let setup = try await makeSetup(model: "gpt-5")
            let window = await mount(setup)
            defer { setup.model.stop(); UIProbe.close(window); _ = setup.fixture }

            let trigger = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "思考深度" },
                                       "gpt-5 支持思考深度，输入区应有这个下拉")
            var panel = try await open(trigger, in: window)
            let medium = try #require(await node(in: panel) { $0.isButton && $0.label == "中" })
            #expect(medium.press())
            #expect(await UIProbe.waitUntil { setup.ai.reasoningEffort == .medium })
            #expect(setup.fixture.defaults.dictionary(forKey: DefaultsKey.agentReasoningEffort) as? [String: String]
                    == ["\(setup.provider.uuidString)|gpt-5": "medium"])
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })

            let again = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "思考深度" })
            panel = try await open(again, in: window)
            let reset = try #require(await node(in: panel) { $0.isButton && $0.label == "默认" })
            #expect(reset.press())
            #expect(await UIProbe.waitUntil { setup.ai.reasoningEffort == nil })
        }
    }
}
