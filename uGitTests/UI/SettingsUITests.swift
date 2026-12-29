import AgentProviders
import AppKit
import Foundation
import SwiftUI
import Testing
import UDesignKit
import UControlKit
@testable import uGit

extension UITests {
    /// 设置窗口：git 路径的手动指定、校验与恢复自动检测，全部经真实文本框 / 按钮操作；
    /// 外层侧栏（U28）的页签切换与记忆。
    @Suite("设置")
    struct Settings {
        private let size = NSSize(width: 640, height: 560)

        /// 只认 `--version` 的假 git。
        private func makeFakeGit(in fixture: UIFixture) throws -> URL {
            let url = try fixture.makeDirectory("fake-bin").appendingPathComponent("git")
            try "#!/bin/sh\necho 'git version 9.9.9'\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        /// 设置页直接展示 `GitEnvironment`；这里从空白（自动检测）开始。只跑 `git --version`，不读配置。
        private func makeEnvironment() throws -> (UIFixture, GitEnvironment) {
            let fixture = try UIFixture()
            fixture.environment.customExecutablePath = ""
            return (fixture, fixture.environment)
        }

        @Test("输入假 git 的路径后 ↩：保存路径并校验出它的版本")
        func customPathByReturn() async throws {
            let (fixture, environment) = try makeEnvironment()
            let fake = try makeFakeGit(in: fixture)
            let window = await UIProbe.mount(GitSettingsView(environment: environment), size: size)
            defer { UIProbe.close(window) }

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type(fake.path, into: field, in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(await UIProbe.waitUntil { environment.health == .ready(version: "9.9.9") })
            #expect(environment.customExecutablePath == fake.path)
            #expect(fixture.defaults.string(forKey: GitEnvironment.customPathKey) == fake.path)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("git 9.9.9") } != nil)
        }

        @Test("不存在的路径：按「应用并校验」后提示找不到")
        func missingPathByButton() async throws {
            let (fixture, environment) = try makeEnvironment()
            let missing = fixture.scratch.appendingPathComponent("no-such-git").path
            let window = await UIProbe.mount(GitSettingsView(environment: environment), size: size)
            defer { UIProbe.close(window) }

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type(missing, into: field, in: window)
            let apply = try #require(UIProbe.button("应用并校验", in: window))
            #expect(apply.press())

            #expect(await UIProbe.waitUntil { environment.health == .notFound(path: missing) })
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("找不到可执行的 git") } != nil)
        }

        @Test("已保存的路径回填进输入框；「恢复自动检测」清空它并改回自动检测")
        func restoreAutomaticDetection() async throws {
            let (fixture, environment) = try makeEnvironment()
            let fake = try makeFakeGit(in: fixture)
            environment.customExecutablePath = fake.path
            await environment.validate()
            #expect(environment.health == .ready(version: "9.9.9"))

            let window = await UIProbe.mount(GitSettingsView(environment: environment), size: size)
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            #expect(field.stringValue == fake.path)

            let restore = try #require(UIProbe.button("恢复自动检测", in: window))
            #expect(restore.press())

            #expect(await UIProbe.waitUntil { field.stringValue.isEmpty })
            #expect(environment.customExecutablePath.isEmpty)
            #expect(fixture.defaults.string(forKey: GitEnvironment.customPathKey) == "")
            // 校验结果取决于本机装没装 git，这里只要求它确实重新校验了自动检测到的那个路径。
            #expect(await UIProbe.waitUntil {
                environment.health != .checking && environment.health != .ready(version: "9.9.9")
            })
            #expect(environment.executablePath == environment.detectedExecutablePath ?? GitExecutableLocator.systemGit)
        }

        /// 整个设置窗口（侧栏 + 页面）。全部依赖都是私有实例：AI 用内存 store、命令行开关与页签记忆用私有
        /// `UserDefaults` suite（`.defaultAppStorage`），技能安装器指向临时 home，登录项用桩。
        @MainActor
        private func makeRoot(_ fixture: UIFixture, page: SettingsRoot.Tab? = nil) -> some View {
            let control = ControlGateSettings(keys: ControlProtocol.defaultsKeys, defaults: fixture.defaults)
            let home = fixture.scratch.appendingPathComponent("home", isDirectory: true)
            let root = SettingsRoot(
                environment: fixture.environment,
                ai: AIServices.inMemory(defaults: fixture.defaults),
                control: control,
                background: BackgroundServiceSettings(
                    loginItemIdentifier: "com.uozi.uGit.BackgroundLauncher",
                    defaults: fixture.defaults,
                    loginItemService: StubLoginItemService()
                ),
                skills: SkillManagerModel(installers: UGitSkills.catalog.installers(homeDirectoryURL: home))
            )
            return Group { if page == nil { root } else { root.page } }
            .environment(HostingServices.live(isRunningTests: true))
            .defaultAppStorage(fixture.defaults)
        }

        @Test("七个设置页在宽窄窗口里都不越界、按钮完整", arguments: [1100, 460])
        func pagesAdapt(width: CGFloat) async throws {
            let fixture = try UIFixture()
            for tab in SettingsRoot.Tab.allCases {
                fixture.defaults.set(tab.rawValue, forKey: SettingsRoot.tabKey)
                let page = await UIProbe.mount(makeRoot(fixture, page: tab), size: NSSize(width: width, height: 620))
                defer { UIProbe.close(page) }
                let content = try #require(page.contentView)
                #expect(await UIProbe.waitUntil { UIProbe.views(of: SettingsPageView.self, in: content).first.map { $0.frame.width > 0 } ?? false }, "\(tab) 没有出现")
                let root = try #require(UIProbe.views(of: SettingsPageView.self, in: content).first)
                let document = try #require(UIProbe.views(of: NSScrollView.self, in: root).first?.documentView)
                #expect(await UIProbe.waitUntil { LayoutAssertions.problems(in: document).isEmpty },
                        "\(tab)：\(LayoutAssertions.problems(in: document).joined(separator: "\n"))")
                #expect(abs(root.frame.width - width) < 1, "\(tab) 没有跟着窗口走：\(root.frame.width)")
                #expect(document.frame.width <= width + 1, "\(tab) 比窗口还宽：\(document.frame.width)")
            }
        }

        @Test("设置窗口只留关闭按钮：最小化 / 缩放按钮藏起来")
        func onlyCloseButton() async throws {
            let fixture = try UIFixture()
            let window = UIProbe.makeWindow(size: NSSize(width: 860, height: 620),
                                            styleMask: [.titled, .closable, .miniaturizable, .resizable])
            window.contentView = NSHostingView(rootView: makeRoot(fixture))
            window.makeKeyAndOrderFront(nil)
            defer { UIProbe.close(window) }
            #expect(window.standardWindowButton(.miniaturizeButton) != nil, "测试窗口要有最小化按钮，才判得出被藏起来")
            #expect(await UIProbe.waitUntil {
                window.standardWindowButton(.miniaturizeButton)?.isHidden == true
                    && window.standardWindowButton(.zoomButton)?.isHidden == true
            })
            #expect(window.standardWindowButton(.closeButton)?.isHidden == false)
        }

        @Test("侧栏七个页签；点「AI」切页并记住，点「命令行与技能」看到接口开关，点「关于」看到版本")
        func sidebarTabs() async throws {
            let fixture = try UIFixture()
            let window = await UIProbe.mount(makeRoot(fixture), size: NSSize(width: 860, height: 620))
            defer { UIProbe.close(window) }

            for title in ["通用", "Git", "集成", "账号", "AI", "命令行与技能", "关于"] {
                #expect(UIProbe.button(title, in: window) != nil, "侧栏缺少「\(title)」")
            }
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("后台自动获取") } != nil)

            let ai = try #require(UIProbe.button("AI", in: window))
            #expect(ai.press())
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("添加服务") } != nil)
            #expect(fixture.defaults.string(forKey: SettingsRoot.tabKey) == SettingsRoot.Tab.ai.rawValue)

            let cli = try #require(UIProbe.button("命令行与技能", in: window))
            #expect(cli.press())
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("启用命令行接口") } != nil)
            // 页面上的开关只认注入的私有 suite。
            #expect(fixture.defaults.object(forKey: ControlProtocol.defaultsKeys.enabled) == nil)

            let about = try #require(UIProbe.button("关于", in: window))
            #expect(about.press())
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("柚子星云") } != nil)
            #expect(fixture.defaults.string(forKey: SettingsRoot.tabKey) == SettingsRoot.Tab.about.rawValue)
        }

        @Test("页签记忆：私有 suite 里写了 git，打开就落在 Git 页")
        func restoresTab() async throws {
            let fixture = try UIFixture()
            fixture.defaults.set(SettingsRoot.Tab.git.rawValue, forKey: SettingsRoot.tabKey)
            let window = await UIProbe.mount(makeRoot(fixture), size: NSSize(width: 860, height: 620))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("应用并校验") } != nil)
        }

        @Test("AI 页的提交信息提示词：输入框不再套设置卡片（与分组标题左对齐，不缩进卡片内边）；输入写回、「恢复默认」清空")
        func commitPromptField() async throws {
            let fixture = try UIFixture()
            let ai = AIServices.inMemory(defaults: fixture.defaults)
            let window = await UIProbe.mount(AISettingsView(ai: ai), size: NSSize(width: 700, height: 900))
            defer { UIProbe.close(window) }

            let title = try #require(await UIProbe.waitForNode(in: window) { $0.label == "提交说明" })
            let content = try #require(window.contentView)
            var editor: NSTextView?
            await UIProbe.waitUntil {
                editor = UIProbe.views(of: NSTextView.self, in: content).first { $0.isEditable && !$0.isFieldEditor }
                return editor != nil
            }
            let textView = try #require(editor)
            let scroll = try #require(textView.enclosingScrollView)
            let titleFrame = try #require(UIProbe.windowFrame(of: title, in: window))
            let fieldFrame = scroll.convert(scroll.bounds, to: nil)
            // 输入框的填充底与卡片同宽（左缘 = 标题左缘 − 2），文字区再内缩约 9pt；原先套在卡片里时整个输入框还要
            // 多缩一个卡片行内边距（16pt）。
            #expect(fieldFrame.minX < titleFrame.minX + UDSettingsMetrics.rowInset - 2,
                    "提示词输入框还缩在卡片里：文字区 \(fieldFrame)，标题 \(titleFrame)")
            #expect(fieldFrame.minX > titleFrame.minX, "文字区贴到输入框边上了：\(fieldFrame)")

            window.makeFirstResponder(textView)
            textView.insertText("用英文写", replacementRange: textView.selectedRange())
            #expect(await UIProbe.waitUntil { ai.commitPrompt == "用英文写" })
            let reset = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "恢复默认" })
            #expect(reset.press())
            #expect(await UIProbe.waitUntil { ai.commitPrompt.isEmpty })
        }

        @Test("集成页：自动显示检测到的第一个；「选择应用…」把自选的 .app 写进私有 suite")
        func integrations() async throws {
            let fixture = try UIFixture()
            let installed = ["dev.zed.Zed": URL(fileURLWithPath: "/Applications/Zed.app", isDirectory: true),
                             "com.googlecode.iterm2": URL(fileURLWithPath: "/Applications/iTerm.app", isDirectory: true)]
            let integration = ExternalAppIntegration(lookup: { installed[$0] }, fileExists: { _ in true },
                                                     launcher: { _, _ in }, defaults: fixture.defaults)
            let picked = URL(fileURLWithPath: "/Applications/My Editor.app", isDirectory: true)
            let view = IntegrationsSettingsView(integration: integration, pickApplication: { role in role == .editor ? picked : nil })
                .defaultAppStorage(fixture.defaults)
            let window = await UIProbe.mount(view, size: NSSize(width: 640, height: 620))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("Zed") } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("iTerm") } != nil)

            let choose = try #require(UIProbe.button("选择应用…", in: window))
            #expect(choose.press())
            #expect(await UIProbe.waitUntil {
                fixture.defaults.string(forKey: DefaultsKey.integrationEditor) == ExternalAppChoice.custom(path: picked.path).rawValue
            })
            #expect(integration.resolvedApp(.editor)?.name == "My Editor")
            #expect(fixture.defaults.object(forKey: DefaultsKey.integrationTerminal) == nil)
        }
    }
}

/// 登录项桩：不碰 `SMAppService`。
final class StubLoginItemService: BackgroundServiceSettings.LoginItemServicing {
    var status: BackgroundServiceSettings.LoginItemStatus = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}
