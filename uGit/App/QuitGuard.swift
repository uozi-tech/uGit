import AppKit
import Foundation

/// ⌘Q 时还有写操作在跑（push / pull / rebase / 提交 hook……）：先在那个窗口里确认，不直接把 git 进程组
/// 带走、留下 `index.lock` 或做了一半的操作（ux-lessons U11）。
///
/// `applicationShouldTerminate` 问 `shouldTerminate()`：没有操作在跑就立即退出；有就在每个忙着的窗口挂上
/// `WindowModel.quitConfirmation` 并返回 `.terminateLater`。用户确认后取消这些操作、等它们收尾（最多
/// `settleTimeout`）再答复 AppKit 退出；取消则答复不退出。草稿的同步写出在 `applicationWillTerminate`。
///
/// 自动更新（Sparkle「安装并重新启动」）先问 `postponeWhileBusy`：有写操作在跑（或命令行的清理审阅还开着，
/// `addUpdateHold`）就推迟重启，等全部收尾再放行；
/// 之后 Sparkle 的退出事件照样走 `shouldTerminate`。
final class QuitGuard {
    /// 窗口内确认框要显示的内容。
    struct Confirmation: Identifiable, Equatable {
        let id = UUID()
        /// 正在进行的操作（状态栏文案，如「正在推送…」）。
        var activities: [String]

        var title: String { String(localized: "退出 uGit？") }
        var message: String {
            let list = activities.formatted(.list(type: .and))
            return String(localized: "还有操作正在进行：\(list)尚未完成。退出会中断操作，可能留下不完整的状态（例如推送到一半、index.lock 未删除）。")
        }
    }

    private final class WeakWindow {
        weak var model: WindowModel?
        init(_ model: WindowModel) { self.model = model }
    }

    private var windows: [WeakWindow] = []
    /// 不挂在某个窗口仓库上的写操作（命令行审阅在没有窗口打开该仓库时的提交）：标题。
    private(set) var backgroundActivities: [UUID: String] = [:]
    private(set) var isAwaitingReply = false
    /// 答复 AppKit（测试里换成记录）。
    var reply: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// 把 App 带到前台，让确认框看得见（测试里换成空操作，不抢用户的前台）。
    var activate: @MainActor () -> Void = { NSApp.activate() }
    /// 确认退出后等操作收尾的上限。
    var settleTimeout: Duration = .seconds(3)
    /// 推迟的更新重启多久看一次操作是否收尾。
    var idlePollInterval: Duration = .milliseconds(250)
    /// 不能中途打断、要等它停在安全点的工作（清理分支与工作树：正在推送的那一批、正在删的工作树做完再停）。
    struct Drainable {
        /// 确认退出时调：让它在下一个安全点停下。
        var stop: @MainActor () -> Void
        /// 还没停下。
        var isDraining: @MainActor () -> Bool
    }
    private var drainables: [Drainable] = []
    /// 确认退出后等 `Drainable` 停下的上限（比 `settleTimeout` 长：一批推送、一个大工作树要几秒）。
    var drainTimeout: Duration = .seconds(30)

    func addDrainable(_ drainable: Drainable) {
        drainables.append(drainable)
    }

    private var isDraining: Bool { drainables.contains { $0.isDraining() } }

    /// 不算写操作、但装更新重启会打断的等待（命令行 `cleanup apply` 的审阅面板：用户还没点、或正在执行）。
    /// 只拦自动更新的重启（`postponeWhileBusy`），不拦用户自己 ⌘Q。重启会断开命令行的连接，客户端只能收到空响应。
    private var updateHolds: [@MainActor () -> Bool] = []

    func addUpdateHold(_ isHolding: @escaping @MainActor () -> Bool) {
        updateHolds.append(isHolding)
    }

    private var isHoldingUpdate: Bool { updateHolds.contains { $0() } }

    /// 当前还活着的窗口。
    var liveWindows: [WindowModel] {
        windows.removeAll { $0.model == nil }
        return windows.compactMap(\.model)
    }

    func register(_ window: WindowModel) {
        guard !liveWindows.contains(where: { $0 === window }) else { return }
        windows.append(WeakWindow(window))
    }

    private var busyWindows: [WindowModel] {
        liveWindows.filter { $0.repository?.activity != nil }
    }

    /// 登记一个后台写操作（结束时 `endBackground`）。窗口里打开着的仓库上的操作走 `RepositoryModel.activity`，不用这个。
    func beginBackground(_ title: String) -> UUID {
        let id = UUID()
        backgroundActivities[id] = title
        return id
    }

    func endBackground(_ id: UUID) {
        backgroundActivities[id] = nil
    }

    /// 有窗口里的写操作或后台写操作在跑：这时退出会中断它们。
    var isBusy: Bool { !busyWindows.isEmpty || !backgroundActivities.isEmpty }

    /// Sparkle 装更新要退出重启前问一次（`SPUUpdaterDelegate.updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`）。
    ///
    /// 空闲返回 false：Sparkle 立即发退出事件，`shouldTerminate` 直接放行。有写操作在跑返回 true，等全部收尾后调
    /// `resume`——不弹「中断操作」的确认：用户点的是「装更新」，让推送 / rebase 自然跑完比问要不要中断更稳妥。
    /// 等待没有上限（卡在凭据弹窗之类时就一直等）；这期间用户自己 ⌘Q 仍走原来的确认，Sparkle 的安装进程会
    /// 等 App 真正退出后再装。`resume` 之后若又有新操作开始，Sparkle 的退出事件照样由 `shouldTerminate` 确认。
    func postponeWhileBusy(_ resume: @escaping @MainActor () -> Void) -> Bool {
        guard isBusy || isHoldingUpdate else { return false }
        Task { [weak self] in
            while let self, self.isBusy || self.isHoldingUpdate {
                try? await Task.sleep(for: self.idlePollInterval)
            }
            resume()
        }
        return true
    }

    func shouldTerminate() -> NSApplication.TerminateReply {
        guard isBusy else { return .terminateNow }
        if isAwaitingReply { return .terminateLater }
        isAwaitingReply = true
        var busy = busyWindows
        if busy.isEmpty, let first = liveWindows.last {
            // 只有后台操作：在最前面的窗口里问。
            busy = [first]
        }
        guard !busy.isEmpty else {
            // 一扇窗口都没有（后台实例）：没处可问，等后台操作收尾（最多 settleTimeout）再退出，不中断它；
            // 清理停在下一个安全点（同确认退出），等它停下。
            for drainable in drainables { drainable.stop() }
            waitThenFinish()
            return .terminateLater
        }
        let background = backgroundActivities.values.sorted()
        for (index, window) in busy.enumerated() {
            let own = [window.repository?.activity?.title].compactMap { $0 }
            window.quitConfirmation = Confirmation(activities: own + (index == 0 ? background : []))
        }
        activate()
        return .terminateLater
    }

    /// 用户确认退出：取消所有操作，等它们收尾后答复退出。
    func confirmQuit() {
        guard isAwaitingReply else { return }
        for drainable in drainables { drainable.stop() }
        let windows = liveWindows
        for window in windows {
            window.quitConfirmation = nil
            window.repository?.cancelForQuit()
        }
        waitThenFinish()
    }

    /// 等全部操作收尾（最多 `settleTimeout`；有 `Drainable` 还没停下时最多 `drainTimeout`）后答复退出。
    private func waitThenFinish() {
        Task { [weak self] in
            guard let self else { return }
            let start = ContinuousClock.now
            while isBusy || isDraining {
                let elapsed = ContinuousClock.now - start
                if elapsed >= (isDraining ? drainTimeout : settleTimeout) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            finish(true)
        }
    }

    /// 用户取消退出。
    func cancelQuit() {
        guard isAwaitingReply else { return }
        for window in liveWindows { window.quitConfirmation = nil }
        finish(false)
    }

    private func finish(_ terminate: Bool) {
        isAwaitingReply = false
        reply(terminate)
    }
}
