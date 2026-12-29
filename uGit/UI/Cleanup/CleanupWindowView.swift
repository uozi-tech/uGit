import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 「仓库 ▸ 清理分支与工作树…」窗口（docs/branch-cleanup.md §4），分区方案 v3.3，外壳同主窗口：
///
/// - 画布上是自绘标题栏（`WindowTitleBar`）：标题、扫描范围；右边扫描状态、扫描选项、重扫。
/// - 下面一张 `.udCard()`：还没扫完时整张卡是扫描状态；范围里没有仓库时是空状态；否则左边筛选 + 按仓库分组的列表、
///   右边证据详情，栏间只用 `UDPaneDivider`；底栏「清理所选」与 10 秒撤销。
///
/// 场景那边挂 `customWindowChrome(listsInWindowsMenu: true)` + `.windowStyle(.hiddenTitleBar)`（`UGitApp`）。
struct CleanupWindowView: View {
    let model: CleanupModel

    var body: some View {
        VStack(spacing: 0) {
            CleanupTitleBar(model: model)
            CleanupCard(model: model)
                .padding([.horizontal, .bottom], UD.Layout.cardInset)
        }
        .background(UD.pageBg)
        .foregroundStyle(UD.text)
        // 系统控件（光标、勾选等实心部位）的强调色；文字图标各自取 `accentInk`。
        .tint(UD.accent)
        .ignoresSafeArea()
        .frame(minWidth: 860, minHeight: 480)
        .overlay {
            if model.isConfirming {
                CleanupConfirmModal(model: model)
            }
        }
        // 从菜单 / 入口按钮打开时 `present(scope:)` 已经开扫：正在扫就别重来一遍；上一次首次扫描被取消了也不自动重来
        //（整卡停在「扫描已取消」，用户点「重新扫描」）。`hasScanned` 只在完整扫完一轮后才是 true。
        .task { if !model.hasScanned && !model.isScanning && !model.lastScanCancelled { model.scan() } }
    }
}

// MARK: - 标题栏

/// 标题栏：照主窗口「仓库下拉 + 右侧动作」的排法。左边窗口标题（纯展示，不接点击，双击落到下面缩放窗口）+
/// 扫描范围下拉；右边扫描状态文字、扫描选项下拉、重扫。
private struct CleanupTitleBar: View {
    let model: CleanupModel

    var body: some View {
        WindowTitleBar { CleanupTitleBarContent(model: model) }
    }
}

private struct CleanupTitleBarContent: View {
    let model: CleanupModel
    @Environment(\.titleBarIsActive) private var isActive

    var body: some View {
        let title = NSColor(TitleBarStyle.primary(isActive)), control = NSColor(TitleBarStyle.secondary(isActive))
        AppKitIntrinsic(make: { UDLabel(String(localized: "清理分支与工作树"), style: .emphasis, lines: 1) }, update: { $0.color = title })
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isHeader)
        AppKitIntrinsic(make: { CleanupScopePicker(model: model) }, update: { $0.trigger.titleColor = control })
        Spacer(minLength: UD.Space.lg)
        CleanupScanStateLabel(model: model)
        AppKitIntrinsic(make: { CleanupScanOptions(model: model) }, update: { $0.trigger.titleColor = control })
        AppKitIntrinsic { CleanupRescanButton(model: model) }
    }
}

private let cleanupTriggerStyle = UDTextStyle(size: 12, line: 17, weight: .medium)

/// 扫描范围：全部 / 分组 / 当前仓库。
final class CleanupScopePicker: NSView {
    let trigger = UDDropdownTriggerView(systemImage: "folder", style: cleanupTriggerStyle)
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let menu = UDDropdownMenu(width: 260, head: Self.menuTitle) { Self.items(model) }
        menu.onOpenChange = { [weak trigger] in trigger?.isOpen = $0 }
        trigger.onPress = { [weak trigger] in trigger.map(menu.toggle(from:)) }
        trigger.toolTip = Self.menuTitle
        trigger.setAccessibilityLabel(Self.menuTitle)
        trigger.setAccessibilityIdentifier("cleanup-scope")
        pin(trigger)
        observation = UDObservation { [weak self] in
            guard let trigger = self?.trigger else { return }
            trigger.title = model.title(for: model.scope)
            trigger.setAccessibilityValue(trigger.title)
            trigger.isEnabled = !model.isApplying
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static var menuTitle: String { String(localized: "扫描范围") }

    /// 菜单里的各项（画廊也直接画它）。
    static func items(_ model: CleanupModel) -> [UDMenuItem] {
        model.scopeChoices.map { scope in UDMenuItem(label: model.title(for: scope), active: model.scope == scope) { model.select(scope: scope) } }
    }
}

/// 扫描状态文字（纯展示）：整轮扫描时「正在扫描 3 / 12 个仓库」；单独重扫某个仓库时写它的名字；取消了写「扫描已取消」；
/// 否则「扫描于 …」。
private struct CleanupScanStateLabel: View {
    let model: CleanupModel

    var body: some View {
        let text = self.text
        AppKitIntrinsic(make: { () -> UDLabel in
            let label = UDLabel(style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text3, lines: 1, yieldsWidth: true)
            label.cell?.setAccessibilityIdentifier("cleanup-scan-state")
            return label
        }, update: { $0.text = text })
            .allowsHitTesting(false)
    }

    private var text: String {
        if let progress = model.scanProgress {
            return CleanupScanText.progressTitle(completed: progress.completed, total: progress.total, initial: progress.isInitial)
        }
        if model.isScanning { return Self.rescanningTitle(model.sections.filter(\.isScanning).map(\.target.title)) }
        if model.lastScanCancelled { return String(localized: "扫描已取消") }
        return model.scannedAt.map { String(localized: "扫描于 \(UFormat.relative($0))") } ?? ""
    }

    static func rescanningTitle(_ names: [String]) -> String {
        guard let first = names.first else { return String(localized: "正在重新扫描…") }
        return names.count == 1 ? String(localized: "正在重新扫描 \(first)…") : String(localized: "正在重新扫描 \(String(names.count)) 个仓库…")
    }
}

private final class CleanupRescanButton: NSView {
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let button = UDRefreshButtonView(side: 26, accessibilityName: String(localized: "重新扫描")) { model.scan() }
        button.toolTip = String(localized: "重新扫描")
        button.setAccessibilityIdentifier("cleanup-rescan")
        pin(button)
        observation = UDObservation {
            button.isRefreshing = model.isScanning
            button.isEnabled = !model.isScanning && !model.isApplying
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 扫描选项（「先获取远端」「包含远端分支」）：是扫描的参数，不是筛选，收进一个下拉；触发器上写着当前选了什么。
/// 改了就重扫（两项都影响扫出来的结果）。
final class CleanupScanOptions: NSView {
    let trigger = UDDropdownTriggerView(systemImage: "gearshape", style: cleanupTriggerStyle)
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let panel = UDDropdownPanel(width: 320, alignment: .trailing, becomesKey: false) { _ in CleanupScanOptionsPanel(model: model) }
        panel.onOpenChange = { [weak trigger] in trigger?.isOpen = $0 }
        trigger.onPress = { [weak trigger] in trigger.map(panel.toggle(from:)) }
        trigger.toolTip = String(localized: "扫描选项")
        trigger.setAccessibilityLabel(String(localized: "扫描选项"))
        trigger.setAccessibilityIdentifier("cleanup-scan-options")
        pin(trigger)
        observation = UDObservation { [weak self] in
            guard let trigger = self?.trigger else { return }
            trigger.title = Self.summary(fetchFirst: model.fetchFirst, includeRemote: model.includeRemote)
            trigger.setAccessibilityValue(trigger.title)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 触发器上的摘要：一眼看出这次扫描带了哪些选项。
    static func summary(fetchFirst: Bool, includeRemote: Bool) -> String {
        switch (fetchFirst, includeRemote) {
        case (false, false): String(localized: "仅本地")
        case (true, false): String(localized: "先获取远端")
        case (false, true): String(localized: "含远端分支")
        case (true, true): String(localized: "获取远端 · 含远端分支")
        }
    }
}

/// 扫描选项面板：每项一行（勾选框 + 名称 + 说明），整行可点。画廊也直接画它。
final class CleanupScanOptionsPanel: NSView {
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let heading = UDLabel(String(localized: "扫描选项"), style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: UDNSColor.text3, lines: 1)
        heading.markAsHeading()
        let fetch = OptionRow(String(localized: "先获取远端"),
                              detail: String(localized: "扫描前用 uGit 的账号凭据 fetch --all --prune，并参考托管平台上的 PR（已合并 / 还开着），按最新的远端主分支判断。"),
                              identifier: "cleanup-option-fetch") {
            model.fetchFirst.toggle()
            model.scan()
        }
        let remote = OptionRow(String(localized: "包含远端分支"),
                               detail: String(localized: "把远端分支也列出来。远端分支只清理「可清理」的，删除会影响其他协作者。"),
                               identifier: "cleanup-option-remote") { model.setIncludeRemote(!model.includeRemote) }
        let note = UDLabel(style: .label, color: UDNSColor.text3)
        pin(UDDialogStack.group([heading, fetch, remote, note], spacing: 10), vertical: 10, horizontal: 13)
        observation = UDObservation {
            let isLocked = model.isScanning || model.isApplying
            fetch.show(isOn: model.fetchFirst, isEnabled: !isLocked)
            remote.show(isOn: model.includeRemote, isEnabled: !isLocked)
            note.text = isLocked ? String(localized: "扫描或清理进行中，完成后才能改。") : String(localized: "改了选项会立即重新扫描。")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private final class OptionRow: NSView {
        private let checkbox = UDCheckboxView(boxSize: 14)
        private let press: PressableView
        private let toggle: () -> Void

        init(_ title: String, detail: String, identifier: String, toggle: @escaping () -> Void) {
            self.toggle = toggle
            let texts = UDDialogStack.group([UDLabel(title, style: UDTextStyle(size: 12.5, line: 17)), UDLabel(detail, style: .label, color: UDNSColor.text3)], spacing: 2)
            texts.setHuggingPriority(.init(1), for: .horizontal)
            let row = UDDialogStack.row([checkbox, texts], spacing: UD.Space.sm)
            row.alignment = .top
            press = PressableView(row, hoverOutset: 8)
            super.init(frame: .zero)
            press.setAccessibilityLabel("\(title)，\(detail)")
            press.setAccessibilityIdentifier(identifier)
            pin(press)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(isOn: Bool, isEnabled: Bool) {
            checkbox.isOn = isOn
            press.onPress = isEnabled ? toggle : nil
            press.setAccessibilityValue(isOn ? String(localized: "已开") : String(localized: "已关"))
            press.setAccessibilitySelected(isOn)
            press.setAccessibilityEnabled(isEnabled)
            alphaValue = isEnabled ? 1 : 0.5
        }
    }
}

// MARK: - 卡

/// 内容卡：还没有任何仓库的结果时整张卡是扫描状态 / 扫描已取消（不并排两个空栏）；扫完了范围里没有仓库是空状态；
/// 否则列表 | 详情 + 底栏（首次扫描中途到了的仓库就进列表，列表顶上写进度）。
private struct CleanupCard: View {
    let model: CleanupModel

    var body: some View {
        Group {
            switch CleanupCardState.of(hasSections: !model.sections.isEmpty, isScanning: model.isScanning,
                                       cancelled: model.lastScanCancelled, hasScanned: model.hasScanned) {
            case .scanning, .cancelled:
                AppKitPane { CleanupScanCard(model: model) }
            case .noRepositories:
                AppKitPane {
                    PlaceholderView(symbol: "tray", title: String(localized: "这个范围里没有仓库"), titleStyle: .emphasis, titleColor: UDNSColor.text2,
                                    detail: String(localized: "先在 uGit 的仓库列表里添加仓库，再回来扫描；或者在标题栏换一个扫描范围。"))
                }
            case .results:
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        AppKitPane { CleanupListColumn(model: model) }
                            .resizablePane(.cleanupList)
                        AppKitPane { CleanupDetail(model: model) }
                    }
                    UDPaneDivider(.horizontal)
                    AppKitPane { CleanupFooter(model: model) }
                        .frame(height: 48)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .udCard()
    }
}

/// 还没有任何仓库的结果时的整张卡：正在扫描（进度、取消）或扫描已取消（重新扫描）。
private final class CleanupScanCard: NSView {
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let status = CleanupScanStatusView(style: .prominent)
        pin(status)
        observation = UDObservation {
            if !model.isScanning, model.lastScanCancelled {
                status.show(.init(title: String(localized: "扫描已取消"), detail: String(localized: "还没有扫到任何仓库。"), isSpinning: false,
                                  action: (String(localized: "重新扫描"), { model.scan() })))
                return
            }
            let progress = model.scanProgress
            status.show(.init(
                title: progress.map { CleanupScanText.progressTitle(completed: $0.completed, total: $0.total, initial: true) } ?? String(localized: "正在扫描分支与工作树…"),
                detail: progress.flatMap { CleanupScanText.runningSummary($0.running) } ?? CleanupScanText.scopeDetail(scope: model.title(for: model.scope), fetchFirst: model.fetchFirst),
                progress: progress?.fraction, action: model.isScanning ? (String(localized: "取消扫描"), { model.cancelScan() }) : nil))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 内容卡显示什么（纯函数，可单测）。`hasScanned` 只在完整扫完一轮后才是 true（取消的不算）。
nonisolated enum CleanupCardState: Equatable {
    /// 还没有任何仓库的结果、正在扫（或马上要扫）。
    case scanning
    /// 首次扫描被取消，一个仓库都没扫到。
    case cancelled
    /// 扫完了，范围里没有仓库。
    case noRepositories
    /// 有结果（可能还在扫、可能是取消后留下的）。
    case results

    static func of(hasSections: Bool, isScanning: Bool, cancelled: Bool, hasScanned: Bool) -> CleanupCardState {
        if hasSections { return .results }
        if isScanning { return .scanning }
        if cancelled { return .cancelled }
        return hasScanned ? .noRepositories : .scanning
    }
}

// MARK: - 底栏

/// 底栏三种状态，一次只显示一种：
/// - 执行中：进度（几项 / 共几项、正在清理的仓库、正在做的一步、没删成的数）、进度条、「取消」（Esc / ⌘.）；
/// - 选择：左边已选几项 / 能腾出多少（扫描中说明扫完才能清理），右边「清理所选…」——有可清理的选择时才是红色危险按钮，
///   没选或正在扫描时是中性的禁用按钮（淡红色的禁用态像坏掉了）；
/// - 结果：清理完的结果与没删成的原因，右边「查看归档」「撤销」（10 秒内）「完成」。点「完成」回到选择。
final class CleanupFooter: NSView {
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let progress = CleanupApplyProgressView { model.cancelApply() }

        let result = CleanupRunResult()
        let archive = UDButtonView(String(localized: "查看归档"), style: .ghost, systemImage: "archivebox", height: 28) {
            if let path = model.lastRun?.archives.first { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        archive.setAccessibilityIdentifier("cleanup-reveal-archive")
        let undo = UDButtonView(String(localized: "撤销"), style: .secondary, systemImage: "arrow.uturn.backward", height: 28) { model.undo() }
        undo.setAccessibilityIdentifier("cleanup-undo")
        let done = UDButtonView(String(localized: "完成"), style: .secondary, height: 28) { model.dismissLastRun() }
        done.setAccessibilityIdentifier("cleanup-dismiss-result")
        let finished = UDDialogStack.row([result, archive, undo, done], spacing: UD.Space.sm)

        // 左边：已选几项、其中需确认几项、能腾出多少；扫描中、没选时说下一步。
        let count = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
        let review = UDLabel(style: .note, color: UDNSColor.warning, lines: 1, yieldsWidth: true)
        let reclaimable = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        reclaimable.cell?.setAccessibilityIdentifier("cleanup-reclaimable")
        let apply = UDButtonView(String(localized: "清理所选…"), style: .danger, systemImage: "trash", height: 28) { model.isConfirming = true }
        apply.setAccessibilityIdentifier("cleanup-apply")
        let choosing = UDDialogStack.row([count, review, reclaimable, UDDialogStack.spacer(), apply], spacing: UD.Space.xs)

        pin(UDDialogStack.group([progress, finished, choosing], spacing: 0), vertical: 6, horizontal: UD.Space.lg)
        // 执行中是两行字，三种状态同高，换来换去底栏不跳。
        for row in [progress, finished, choosing] { row.heightAnchor.constraint(equalToConstant: 36).isActive = true }

        observation = UDObservation {
            let running = model.isApplying ? model.applyProgress : nil, run = running == nil ? model.lastRun : nil
            progress.isHidden = running == nil
            finished.isHidden = run == nil
            choosing.isHidden = running != nil || run != nil
            if let running { progress.show(running) }
            if let run {
                result.show(run)
                archive.isHidden = run.archives.isEmpty
                undo.isHidden = !model.canUndo
                done.isEnabled = !model.isApplying
            }
            // 只读增量维护的汇总：勾一行不再遍历全部行（`CleanupListCostTests`）。
            let summary = model.selectionSummary, isIdle = !model.isScanning && !summary.isEmpty
            count.text = model.isScanning ? String(localized: "正在扫描，扫完后才能清理")
                : summary.isEmpty ? String(localized: "勾选要清理的分支、工作树或目录") : String(localized: "已选 \(summary.count) 项")
            count.color = isIdle ? UDNSColor.text : UDNSColor.text3
            review.isHidden = !isIdle || summary.review == 0
            review.text = String(localized: "其中 \(summary.review) 项需确认")
            reclaimable.isHidden = !isIdle || (summary.bytes == 0 && summary.measuring == 0)
            reclaimable.text = "· " + Self.reclaimableText((summary.bytes, summary.measuring > 0))
            let canApply = Self.canApply(hasSelection: !summary.isEmpty, isScanning: model.isScanning, isApplying: model.isApplying)
            apply.style = canApply || model.isApplying ? .danger : .secondary
            apply.isLoading = model.isApplying
            apply.isEnabled = canApply
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 「清理所选…」能不能点：勾了东西、没在扫描（结果可能要变）、没在执行。不能点时按钮是中性的禁用态。
    static func canApply(hasSelection: Bool, isScanning: Bool, isApplying: Bool) -> Bool {
        hasSelection && !isScanning && !isApplying
    }

    /// 「可释放约 X」：还有在量的时候注明，量完一个都没有时说正在计算。
    static func reclaimableText(_ reclaimable: (bytes: Int64, pending: Bool)) -> String {
        if reclaimable.bytes == 0 { return String(localized: "正在计算占用空间…") }
        let size = UFormat.bytes(reclaimable.bytes)
        return reclaimable.pending ? String(localized: "可释放约 \(size)（还在计算）") : String(localized: "可释放约 \(size)")
    }
}

/// 底栏左边（结果状态）：图标 + 一句结果；没删成的项在第二行（悬停看全部）。
final class CleanupRunResult: NSView {
    private let done = UDSymbolView("checkmark.circle.fill", size: 14, color: UDNSColor.success)
    private let warning = UDSymbolView("exclamationmark.circle.fill", size: 14, color: UDNSColor.warning)
    private let title = UDLabel(style: UDTextStyle(size: 12, line: 16, weight: .medium), lines: 1, yieldsWidth: true)
    private let problem = UDLabel(style: UDTextStyle(size: 11, line: 14), color: UDNSColor.warning, lines: 1, yieldsWidth: true)

    init() {
        super.init(frame: .zero)
        title.cell?.setAccessibilityIdentifier("cleanup-result")
        let texts = UDDialogStack.group([title, problem], spacing: 0)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        pin(UDDialogStack.row([done, warning, texts], spacing: UD.Space.sm))
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ run: CleanupModel.LastRun) {
        done.isHidden = !run.problems.isEmpty
        warning.isHidden = run.problems.isEmpty
        title.text = Self.headline(run)
        title.toolTip = title.text
        problem.isHidden = run.problems.isEmpty
        guard let first = run.problems.first else { return }
        problem.text = run.problems.count > 1
            ? String(localized: "\(first.name)：\(first.message)（另有 \(run.problems.count - 1) 项）")
            : String(localized: "\(first.name)：\(first.message)")
        problem.toolTip = run.problems.map { "\($0.name)：\($0.message)" }.joined(separator: "\n")
    }

    static func headline(_ run: CleanupModel.LastRun) -> String {
        if run.undone { return String(localized: "已撤销：恢复了 \(run.undoableEntries.count - run.problems.count) 个分支") }
        if run.cancelled {
            let headline = String(localized: "已取消：清理了 \(run.deleted) / \(run.total) 项")
            guard run.freedBytes > 0 else { return headline }
            return String(localized: "\(headline)，释放约 \(UFormat.bytes(run.freedBytes))")
        }
        let worktrees = run.deleted - run.branches - run.directories
        let headline = run.directories > 0
            ? String(localized: "已清理 \(run.deleted) 项（分支 \(run.branches)、工作树 \(worktrees)、目录 \(run.directories)）")
            : String(localized: "已清理 \(run.deleted) 项（分支 \(run.branches)、工作树 \(worktrees)）")
        guard run.freedBytes > 0 else { return headline }
        return String(localized: "\(headline)，释放约 \(UFormat.bytes(run.freedBytes))")
    }
}

/// 执行进度的文字（纯函数，可单测）。
nonisolated enum CleanupApplyText {
    /// 「正在清理 123 / 417 项 · insure-hub」；同时在清理几个仓库时写前两个与总数。
    static func title(_ progress: CleanupModel.ApplyProgress) -> String {
        let counts = String(localized: "正在清理 \(progress.completed) / \(progress.total) 项")
        switch progress.running.count {
        case 0: return counts
        case 1: return String(localized: "\(counts) · \(progress.running[0])")
        case 2: return String(localized: "\(counts) · \(progress.running[0])、\(progress.running[1])")
        default:
            return String(localized: "\(counts) · \(progress.running[0])、\(progress.running[1]) 等 \(progress.running.count) 个仓库")
        }
    }

    /// 正在做的一步；取消后说明在等什么。
    static func detail(_ progress: CleanupModel.ApplyProgress) -> String {
        if progress.isCancelling { return String(localized: "正在停止：等正在进行的这一步做完，之后的不再开始") }
        guard let step = progress.step else { return String(localized: "正在准备…") }
        return detail(step)
    }

    static func detail(_ step: CleanupModel.ApplyStep) -> String {
        switch step {
        case .verifying(let repository):
            return String(localized: "核对 \(repository) 的扫描结果")
        case .pruning(let repository):
            return String(localized: "整理 \(repository) 的工作树记录")
        case .deleting(let kind, let count, let name, _):
            switch kind {
            case .worktree:
                return String(localized: "删除工作树 \(name ?? "")")
            case .directory:
                return String(localized: "把 \(name ?? "") 移到废纸篓")
            case .branch:
                return count == 1 ? String(localized: "删除分支 \(name ?? "")") : String(localized: "删除 \(count) 个本地分支")
            case .remoteBranch(let remote):
                return count == 1 ? String(localized: "删除远端分支 \(name ?? "")") : String(localized: "从 \(remote) 删除 \(count) 个远端分支")
            }
        }
    }
}

// MARK: - 确认

private struct CleanupConfirmModal: View {
    let model: CleanupModel

    var body: some View {
        let rows = model.selectedRows
        let branches = rows.count { $0.item.kind == "branch" }
        let remotes = rows.count { $0.item.kind == "remote_branch" }
        let directories = rows.count { $0.item.kind == "directory" }
        let worktrees = rows.count - branches - remotes - directories
        let review = rows.count { $0.verdict == .review }
        let reclaimable = model.reclaimable(rows)
        var lines = [
            review > 0
                ? String(localized: "将删除 \(branches) 个分支、\(worktrees) 个工作树，其中 \(review) 项需确认。")
                : String(localized: "将删除 \(branches) 个分支、\(worktrees) 个工作树。"),
            String(localized: "删除的分支 10 秒内可以撤销，之后可以用清理记录恢复（ugitctl cleanup undo）。"),
        ]
        if remotes > 0 { lines.append(String(localized: "其中 \(remotes) 个是远端分支，会从远端删除，其他协作者也会看到。")) }
        if directories > 0 { lines.append(String(localized: "\(directories) 个不属于任何工作树的目录会移到废纸篓（倒掉废纸篓才真正腾出空间）。")) }
        if reclaimable.bytes > 0 { lines.append(String(localized: "\(CleanupFooter.reclaimableText(reclaimable))。")) }
        if worktrees > 0 {
            lines.append(String(localized: "工作树里没提交的改动和未跟踪的文件会先归档到 ~/Library/Application Support/uGit/Cleanup/，保留 30 天；忽略的文件（如 node_modules）一并删除。"))
        }
        lines.append(String(localized: "执行前会重新核对，扫描之后有变化的项会跳过。"))
        return AppKitConfirmModal(
            title: String(localized: "清理所选的 \(rows.count) 项？"),
            message: lines.joined(separator: "\n"),
            confirmTitle: String(localized: "清理"),
            width: 460,
            onCancel: { model.isConfirming = false },
            onConfirm: { model.apply() }
        )
    }
}
