import AgentProviders
import AgentRuntime
import AppKit
import OSLog
import SwiftData
import SwiftUI
import UDesignKit
import UAppKitBridge
import UControlKit

/// 进程入口：命令行客户端按需唤起（`--launch-source cli`）时先按用户设置把关，不放行就立刻退出
/// （客户端靠 `open -W` 看到退出后报错，见 `scripts/ugitctl`）。
@main
enum UGitEntryPoint {
    static func main() {
        if let refusal = BackgroundLaunchMode.cliLaunchRefusal(
            arguments: ProcessInfo.processInfo.arguments,
            defaults: .standard,
            controlEnabledKey: ControlProtocol.defaultsKeys.enabled,
            copy: .init(onDemandDisabled: "设置中没有允许 CLI 按需启动", controlDisabled: "命令行接口未启用")
        ) {
            Logger(subsystem: "com.uozi.uGit", category: "control").notice("refused cli launch: \(refusal, privacy: .public)")
            exit(0)
        }
        // 一次性开发工具（`make cloudkit-schema`）：建好 Development 环境的 schema 就退出，不起界面。
        if CloudKitSchemaInitializer.shouldRun(arguments: ProcessInfo.processInfo.arguments) {
            do {
                let types = try CloudKitSchemaInitializer.run()
                print("CloudKit schema initialized (Development): \(types.joined(separator: ", "))")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("CloudKit schema initialization failed: \(error)\n".utf8))
                exit(1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains(CloudKitSchemaInitializer.diagnoseArgument) {
            print(CloudKitSchemaInitializer.diagnose(containerID: ProcessInfo.processInfo.environment["UGIT_CLOUDKIT_CONTAINER"] ?? ProviderStoreContainer.sharedCloudKitContainerID))
            exit(0)
        }
        UGitApp.main()
    }
}

/// uGit 入口：主窗口（每个窗口一份 `WindowModel`）+ 设置窗口。
///
/// 仓库列表（SwiftData）与 git 环境全 App 共享；跑单元测试时（App 作为测试宿主）用内存库、
/// 不读登录 shell，避免碰用户数据。
struct UGitApp: App {
    @NSApplicationDelegateAdaptor(UGitAppDelegate.self) private var appDelegate
    @State private var services: AppServices

    init() {
        // 必须在创建任何窗口之前：跨屏拖窗口时不让 AppKit 按屏幕布局挪窗口（见 WindowMoveFix.swift）。
        WindowMoveBehavior.disableScreenLayoutAdjustment()
        // 同样要在任何窗口之前：滚动条全应用钉成 overlay（进程内参数域，不写用户偏好，见 OverlayScrollers）。
        OverlayScrollers.install()
        // 也要在任何窗口之前：不让系统按「偏好标签」把窗口合并成系统标签（标签栏会压在自绘标题栏下的内容上，
        // 见 WindowChromeConfigurator）。同 uTerm。
        NSWindow.allowsAutomaticWindowTabbing = false
        // 左侧导航轨的图标第一帧就要画：离开窗还有一百多毫秒，先在后台量好，主线程不用再光栅化。
        for symbol in WorkspaceSection.allCases.map(\.symbol.outline) + ["gearshape"] { USymbolMetrics.prepare(symbol) }
        _services = State(initialValue: AppServices())
    }

    var body: some Scene {
        WindowGroup(id: UGitApp.mainWindowID) {
            WindowRoot(services: services)
                .modelContainer(services.container)
                .environment(services.hosting)
                .onAppear { appDelegate.services = services }
        }
        // 自绘标题栏：不要系统标题栏（以及 macOS 26 的玻璃浮层），红绿灯浮在画布上（同 uTable）。
        .defaultSize(width: 1240, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            BackgroundLifecycleCommands(appName: "uGit")
            UGitCommands(cleanup: services.cleanup)
            BranchCommands(hosting: services.hosting)
            AboutCommands()
            UpdaterCommands(updater: services.updater)
        }

        // 清理分支与工作树（docs/branch-cleanup.md §4）：全 App 一个窗口，范围在窗口里切。
        // 与主窗口同一套自绘外壳（隐藏系统标题栏、红绿灯居中、标题栏拖动 / 双击缩放、失焦变灰）。
        // 单例 `Window` 默认不进窗口列表、改在「窗口」菜单放一条打开命令：这里反过来，窗口开着时进 Dock 菜单与
        // 「窗口」菜单的窗口列表（`listsInWindowsMenu`），去掉那条同名的打开命令（入口在「仓库」菜单）。
        Window(String(localized: "清理分支与工作树"), id: UGitApp.cleanupWindowID) {
            CleanupWindowView(model: services.cleanup)
                .customWindowChrome(listsInWindowsMenu: true)
        }
        .defaultSize(width: 1120, height: 720)
        .windowStyle(.hiddenTitleBar)
        .commandsRemoved()

        Settings {
            SettingsRoot(
                notifier: services.notifier,
                environment: services.environment,
                ai: services.ai,
                control: services.controlSettings,
                background: services.backgroundSettings,
                skills: services.skills,
                cleanup: services.cleanupSettings,
                updater: services.updater,
                externalApps: services.externalApps
            )
                .environment(services.hosting)
        }
    }

    static let mainWindowID = "main"
    static let cleanupWindowID = "cleanup"
}

/// App 级共享对象。
@Observable
final class AppServices {
    let environment: GitEnvironment
    let container: ModelContainer
    let library: RepositoryLibrary
    /// askpass 凭据代理（全 App 一个 socket 服务端）。
    let credentials: CredentialBroker
    /// 托管平台：账号、登录、头像、每个仓库的 PR / CI（M3）。
    let hosting: HostingServices
    /// M5：共享 AI provider、仓库级只读、外部审阅、助手会话。
    let hub: AgentHub
    var ai: AIServices { hub.ai }
    /// 打开着的窗口（命令行 `reveal` / `review` 用）。
    let windows = WindowRegistry()
    /// 本机 IPC（`ugitctl` / AI 技能）的门禁开关。默认全关。
    let controlSettings: ControlGateSettings
    let controlHandler: ControlHandler
    /// 清理的偏好（「允许命令行直接清理『可清理』项」），与门禁开关同一个 defaults。
    let cleanupSettings: CleanupSettings
    /// 清理窗口的状态（全 App 一份）。
    let cleanup: CleanupModel
    /// 开关 → socket 服务端起停（测试宿主里不起）。
    let controlService: ControlService
    /// 登录项与「允许 CLI 按需启动」。
    let backgroundSettings: BackgroundServiceSettings
    /// 「命令行与技能」页的技能安装状态。测试宿主里指向临时 home，不碰真实的 `~/.claude` 等目录。
    let skills: SkillManagerModel
    /// 各仓库没提交的提交说明草稿（U1）。
    let drafts: CommitDraftStore
    /// ⌘Q 时有写操作在跑先确认（U11）；也是全 App 的窗口登记处。
    let quitGuard = QuitGuard()
    /// 系统通知（M6）。测试宿主里换成只记录的发送层，不请求系统授权。
    let notifier: AppNotifier
    /// Sparkle 自动更新（M7 / Q14）。Debug 构建与测试宿主里不启动。
    let updater: SoftwareUpdater
    /// 外部编辑器 / 终端（设置 › 集成）。测试宿主里什么都找不到、什么都不启动。
    let externalApps: ExternalAppIntegration

    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        environment = GitEnvironment()
        let container: ModelContainer
        do {
            container = try RepositoryLibrary.makeContainer(inMemory: Self.isRunningTests)
        } catch {
            // 本地库打不开（磁盘满 / 文件损坏）时退回内存库，至少能用；仓库列表这次不会保存。
            container = try! RepositoryLibrary.makeContainer(inMemory: true)
        }
        self.container = container
        library = RepositoryLibrary(context: container.mainContext, environment: environment)
        // 测试宿主里不碰钥匙串。
        credentials = Self.isRunningTests ? CredentialBroker(store: InMemoryCredentialStore()) : CredentialBroker()
        hosting = HostingServices.live(isRunningTests: Self.isRunningTests)
        // 测试宿主里不碰用户的偏好域。
        drafts = CommitDraftStore(defaults: Self.isRunningTests
            ? UserDefaults(suiteName: "uGitTests.drafts.\(UUID().uuidString)") ?? .standard
            : .standard)
        let notificationSender: any NotificationSending = Self.isRunningTests ? RecordingNotificationSender() : UserNotificationSender()
        notifier = AppNotifier(sender: notificationSender, defaults: Self.isRunningTests
            ? UserDefaults(suiteName: "uGitTests.notifications.\(UUID().uuidString)") ?? .standard
            : .standard)
        hosting.notifier = notifier
        // 托管账号给 git 的凭据排在钥匙串之前；有账号的主机，网络命令跳过用户的 credential helper。
        credentials.register(AccountCredentialProvider(store: hosting.accounts))

        let tests = Self.isRunningTests
        let environmentForReviews = environment
        let reviews = ReviewCenter(client: { environmentForReviews.client })
        let access = tests ? RepositoryAccess(defaults: UserDefaults(suiteName: "uGitTests.access.\(UUID().uuidString)")!) : RepositoryAccess()
        hub = AgentHub(
            ai: AIServices.live(isRunningTests: tests),
            access: access,
            reviews: reviews,
            hosting: hosting,
            chats: AgentHub.makeChatContainer(inMemory: tests),
            auditLog: tests ? nil : AgentHub.auditLogURL().map(AgentAuditLog.init(url:))
        )
        let controlDefaults = tests ? UserDefaults(suiteName: "uGitTests.control.\(UUID().uuidString)")! : UserDefaults.standard
        controlSettings = ControlGateSettings(keys: ControlProtocol.defaultsKeys, defaults: controlDefaults)
        let handler = ControlHandler(settings: controlSettings)
        let cleanupSettings = CleanupSettings(defaults: controlDefaults)
        self.cleanupSettings = cleanupSettings
        let cleanups = CleanupCenter()
        hub.cleanups = cleanups
        let cleanupStore = tests
            ? CleanupStore(directory: FileManager.default.temporaryDirectory.appending(path: "uGitTests-cleanup-\(UUID().uuidString)"),
                           trashDirectory: FileManager.default.temporaryDirectory.appending(path: "uGitTests-trash-\(UUID().uuidString)"))
            : CleanupStore.live()
        controlHandler = handler
        controlService = ControlService(
            settings: controlSettings,
            server: ControlSocketServer<ControlRequest, ControlResponse>(
                socketURL: ControlProtocol.socketURL,
                appName: "uGit",
                limits: ControlProtocol.serverLimits,
                handler: { request in await handler.handle(request) }
            )
        )
        backgroundSettings = BackgroundServiceSettings(
            loginItemIdentifier: "com.uozi.uGit.BackgroundLauncher",
            defaults: controlDefaults,
            loginItemService: tests ? InertLoginItemService() : nil
        )

        skills = tests
            ? SkillManagerModel(installers: UGitSkills.catalog.installers(
                homeDirectoryURL: FileManager.default.temporaryDirectory.appending(path: "uGitTests-home-\(UUID().uuidString)")))
            : SkillManagerModel(catalog: UGitSkills.catalog)

        let windows = windows
        if tests { windows.showGUI = {} }
        let hostingForRoutes = hosting
        (notificationSender as? UserNotificationSender)?.onActivate = { route in
            windows.present(preferring: route.repositoryPath) { $0.openFromNotification(route, hosting: hostingForRoutes) }
        }
        reviews.onRequest = { request in
            windows.present(preferring: request.repositoryPath) { $0.open(path: request.repositoryPath) }
        }
        reviews.quitGuard = quitGuard
        let quitGuard = quitGuard
        reviews.repositoryModel = { path in
            let key = RepositoryAccess.normalized(path)
            return quitGuard.liveWindows.lazy.compactMap(\.repository)
                .first { RepositoryAccess.normalized($0.root.path) == key }
        }
        let cleanupModel = CleanupModel(library: library, environment: environment, credentials: credentials,
                                        store: cleanupStore, center: cleanups)
        cleanupModel.openRepositories = { windows.openRepositoryPaths }
        cleanupModel.hosting = hosting
        cleanup = cleanupModel
        cleanups.onRequest = { request in
            windows.present(preferring: request.items.first?.repositoryPath) { cleanups.assign(request.id, to: $0.id) }
        }
        cleanups.quitGuard = quitGuard
        cleanups.repositoryModel = reviews.repositoryModel
        reviews.onCommitted = { path in
            let key = RepositoryAccess.normalized(path)
            for window in windows.windows where window.repository.map({ RepositoryAccess.normalized($0.root.path) }) == key {
                window.repository?.refreshAfterWrite()
            }
        }
        handler.attach(ControlHandler.Dependencies(
            library: library,
            environment: environment,
            hosting: hosting,
            ai: hub.ai,
            access: access,
            reviews: reviews,
            openRepositories: { windows.openRepositoryPaths },
            reveal: { target in windows.present(preferring: target.repositoryPath) { $0.reveal(target) } },
            credentials: credentials,
            cleanups: cleanups,
            cleanupStore: cleanupStore,
            cleanupAutoApplySafe: { cleanupSettings.autoApplySafe }
        ))
        controlService.activate()
        updater = SoftwareUpdater.live(quitGuard: quitGuard)
        externalApps = tests
            ? .inert(defaults: UserDefaults(suiteName: "uGitTests.integrations.\(UUID().uuidString)") ?? .standard)
            : ExternalAppIntegration()

        if !tests {
            let environment = environment, indicators = library.indicators
            Task {
                await environment.bootstrap()
                // 仓库列表的改动 / 领先落后指示器：git 环境就绪后马上在后台查一轮，之后前台时每 5 分钟一轮
                //（测试宿主里不轮询，按需刷新照常）。
                indicators.startPeriodicRefresh()
            }
            // 技能链接直接指向 app 包内：升级 / 搬家后启动时改指过来。只有装在 /Applications 的那一份才动链接。
            SkillReconciler.onLaunch(catalog: UGitSkills.catalog, log: SkillReconciler.osLog(subsystem: "com.uozi.uGit"))
        }
    }
}

/// 测试宿主里的登录项桩：不碰 `SMAppService`。
private final class InertLoginItemService: BackgroundServiceSettings.LoginItemServicing {
    var status: BackgroundServiceSettings.LoginItemStatus = .notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}

/// 每个窗口一份状态：`@State` 随窗口生灭，多开窗口互不影响。
///
/// `@SceneStorage` 记下本窗口的仓库和功能页：系统恢复多个窗口时各自回到自己的仓库（U16）。
private struct WindowRoot: View {
    let services: AppServices
    @State private var window: WindowModel?
    @Environment(\.openWindow) private var openWindow
    @SceneStorage(DefaultsKey.sceneRepositoryPath) private var scenePath = ""
    @SceneStorage(DefaultsKey.sceneSection) private var sceneSection = ""

    var body: some View {
        Group {
            if let window {
                MainWindowView(window: window)
                    .focusedSceneValue(\.windowModel, window)
                    .onDisappear {
                        window.credentials.cancelPrompts(for: window.id)
                        services.windows.unregister(window)
                        // 关窗：草稿同步写出（编辑时是攒 300ms 再写）。
                        window.drafts?.flush()
                        // 退出确认框还挂在这个窗口上就被关掉了：当作「不退出」答复，别让 AppKit 一直等。
                        if window.quitConfirmation != nil { window.quitGuard?.cancelQuit() }
                        // 身份弹窗还开着：当作「稍后」，别让等它的提交 / 新建仓库流程一直挂着。
                        window.identityPrompt?.cancel()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        window.repository?.refreshOnActivation()
                    }
                    .onChange(of: window.repository?.root.path) { _, path in scenePath = path ?? "" }
                    .onChange(of: window.section) { _, section in sceneSection = section.rawValue }
            } else {
                Color.clear
            }
        }
        .environment(\.openCleanup, OpenCleanupAction { scope in
            services.cleanup.present(scope: scope)
            openWindow(id: UGitApp.cleanupWindowID)
        })
        // 必须在所有铺满窗口的 .background 外层：把系统标题栏带从拖动区摘掉，只让自绘标题栏的
        // WindowDragGesture 移窗（见 WindowMoveFix.swift）。
        .customWindowChrome()
        .task {
            guard window == nil else { return }
            let model = WindowModel(library: services.library, environment: services.environment,
                                    credentials: services.credentials, drafts: services.drafts, hub: services.hub,
                                    notifier: services.notifier)
            model.quitGuard = services.quitGuard
            model.externalApps = services.externalApps
            let isFirstWindow = services.quitGuard.liveWindows.isEmpty
            services.quitGuard.register(model)
            window = model
            BackgroundWindowController.shared.openPrimaryWindow = { openWindow(id: UGitApp.mainWindowID) }
            guard !AppServices.isRunningTests else { return }
            defer { services.windows.register(model) }
#if DEBUG
            // 冒烟测试入口：`uGit -UGitOpenRepository <路径>` 启动即打开该仓库（只在 Debug 构建里有）。
            // `-UGitInitialSection history|branches|stashes|pullRequests|issues|graph|worktrees|config` 直接进入对应页。
            // 只打开、不加进仓库列表：冒烟用的临时仓库不该留在真实的仓库库里（曾经留下过 scratchpad 里的 m3-smoke-*）。
            if let path = UserDefaults.standard.string(forKey: DefaultsKey.launchOpenRepository) {
                model.open(path: URL(fileURLWithPath: path).standardizedFileURL.path)
                if let raw = UserDefaults.standard.string(forKey: DefaultsKey.launchInitialSection),
                   let section = WorkspaceSection(rawValue: raw) {
                    model.selectSection(section)
                }
                return
            }
#endif
            model.restore(.plan(scenePath: scenePath, sceneSection: sceneSection, isFirstWindow: isFirstWindow),
                          isFirstWindow: isFirstWindow)
            // 首次使用：用户级没有 git 身份时提示设置（只在第一个窗口查一次；弹窗会一直等用户，不挡住窗口登记）。
            if isFirstWindow { Task { await model.checkIdentityOnLaunch() } }
        }
    }
}

// MARK: - 菜单命令

extension FocusedValues {
    @Entry var windowModel: WindowModel?
}

private struct UGitCommands: Commands {
    let cleanup: CleanupModel
    @FocusedValue(\.windowModel) private var window
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(String(localized: "添加仓库…")) { window?.presentAddPanel() }
                .keyboardShortcut("o")
                .disabled(window == nil)
            // 克隆 ⇧⌘O 同 GitHub Desktop；扫描工作区是 uGit 独有，用 ⌥⌘O（docs/desktop-parity.md §1.14）。
            Button(String(localized: "克隆仓库…")) { window?.presentClone() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(window == nil)
            Button(String(localized: "扫描工作区…")) { window?.presentScanPanel() }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(window == nil)
            Button(String(localized: "新建仓库…")) { window?.presentNewRepository() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(window == nil)
            Divider()
            Button(String(localized: "快速打开…")) { window?.isSwitcherPresented = true }
                .keyboardShortcut("k")
                .disabled(window == nil)
        }
        CommandMenu(String(localized: "仓库")) {
            Button(String(localized: "刷新")) { window?.repository?.refreshNow() }
                .keyboardShortcut("r")
                .disabled(window?.repository == nil)
            Divider()
            ForEach(WorkspaceSection.allCases) { section in
                Button(section.title) { window?.selectSection(section) }
                    .keyboardShortcut(KeyEquivalent(section.shortcut))
                    .disabled(window?.repository == nil)
            }
            Divider()
            Button(String(localized: "获取")) { window?.repository?.fetch() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(window?.repository?.remotes.isEmpty ?? true)
            Button(String(localized: "拉取")) { window?.repository?.pull() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(window?.repository?.upstreamTarget == nil)
            Button(String(localized: "推送")) { window?.repository?.push(force: false) }
                .keyboardShortcut("p")
                .disabled(window?.repository?.currentBranchName == nil || (window?.repository?.remotes.isEmpty ?? true))
            // 「新建分支…」⇧⌘N 在「分支」菜单（BranchCommands）。
            Divider()
            Button(String(localized: "清理分支与工作树…")) {
                cleanup.present(scope: window?.repository.map { .repository($0.root.path) } ?? .all)
                openWindow(id: UGitApp.cleanupWindowID)
            }
            Divider()
            // 更改页：过滤（⌘L）与撤销上一次提交（不占 ⌘Z，那是文本撤销）。
            Button(String(localized: "过滤更改")) {
                if let repository = window?.repository {
                    window?.selectSection(.changes)
                    repository.changes.requestFilterFocus()
                }
            }
            .keyboardShortcut("l")
            .disabled(window?.repository == nil)
            Button(String(localized: "撤销上一次提交")) {
                window?.selectSection(.changes)
                window?.repository?.undoLastCommit()
            }
            .disabled(window?.repository?.undoableCommit == nil || window?.repository?.isBusy == true)
            Divider()
            // ⇧⌘F 同 GitHub Desktop；⇧⌘R 让给「分支 ▸ 重命名…」。
            Button(String(localized: "在 Finder 中显示")) {
                if let item = window?.currentItem { window?.reveal(item) }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(window?.currentItem == nil)
            Button(String(localized: "重命名…")) {
                if let item = window?.currentItem { window?.aliasEditing = item }
            }
            .disabled(window?.currentItem == nil)
            Button(String(localized: "从列表移除…")) {
                if let item = window?.currentItem { window?.removalCandidate = item }
            }
            .disabled(window?.currentItem == nil)
            Divider()
            ExternalOpenMenuItems(window: window)
            Divider()
            Button {
                window?.assistant?.isPresented.toggle()
            } label: {
                Label(window?.assistant?.isPresented == true ? String(localized: "隐藏助手") : String(localized: "显示助手"),
                      systemImage: AssistantSymbol.outline)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(window?.assistant == nil)
            Button { window?.assistant?.askAboutSelectedDiff() } label: {
                Label(String(localized: "让助手查看选中的改动"), systemImage: AssistantSymbol.outline)
            }
                .disabled(window?.repository?.changes.selectedItem == nil || window?.assistant == nil)
            Divider()
            // M3：PR 页同时承载「发布到 GitHub / Gitea」（仓库还没有 remote 时）。
            Button(String(localized: "PR 与发布…")) { window?.selectSection(.pullRequests) }
                .disabled(window?.repository == nil)
        }
    }
}
