import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 状态栏：直接画在画布上（不铺底色、不画上边线，同 uTable）。
///
/// 左侧依次显示：扫描进度 > 临时提示 > 刷新状态 / 错误；右侧是仓库路径与 git 版本。
/// 窄了先截路径，再截左边的提示；git 版本和「取消」一类的动作始终完整。
struct WindowStatusBar: View {
    let window: WindowModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitPane { StatusBarView(window: window, openSettings: { openSettings() }) }
            .frame(height: 26)
    }
}

final class StatusBarView: NSView {
    private let model: WindowModel
    private let openSettings: () -> Void

    private let spinner = NSProgressIndicator()
    private let bar = UDLinearBarView(height: 4)
    private let message = StatusItemView(compression: 480)
    private let action = UDButtonView("", style: .link)
    private let path = StatusItemView(compression: 470, truncation: .byTruncatingMiddle)
    private let git = StatusItemView(compression: 740)
    private var clock: Timer?
    private var observation: UDObservation?

    init(window: WindowModel, openSettings: @escaping () -> Void) {
        model = window
        self.openSettings = openSettings
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .mini
        bar.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let leading = UDDialogStack.row([spinner, bar, message, action], spacing: UD.Space.xs)
        let row = UDDialogStack.row([leading, UDDialogStack.spacer(), path, git], spacing: UD.Space.md)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.lg), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.lg),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { clock?.invalidate() }

    /// 「N 分钟前」半分钟重算一次；不在窗口里就停。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clock?.invalidate()
        clock = window == nil ? nil : .scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderLeading() }
        }
    }

    private func render() {
        renderLeading()
        let location = model.currentItem?.displayPath ?? model.repository.map { RepositoryListItem.abbreviatingHome($0.root.path) }
        path.isHidden = location == nil
        if let location { path.show("folder", location, color: UDNSColor.text3, help: location) }
        switch model.environment.health {
        case .checking: git.show("terminal", "git …", color: UDNSColor.text3)
        case .ready(let version):
            git.show("terminal", "git \(version.split(separator: " ").first.map(String.init) ?? version)", color: UDNSColor.text3)
        case .developerToolsMissing, .notFound, .failed:
            git.show("exclamationmark.triangle", String(localized: "git 不可用，点此设置"), color: UDNSColor.danger, onPress: openSettings)
        }
    }

    private func renderLeading() {
        let window = model
        var isSpinning = false
        var progress: Double?
        var button: (title: String, run: () -> Void)?
        message.isHidden = false
        if let scan = window.scan {
            isSpinning = true
            let root = RepositoryListItem.abbreviatingHome(scan.root.path)
            message.show("magnifyingglass", String(localized: "正在扫描 \(root)：已检查 \(scan.progress.directoriesVisited) 个目录，找到 \(scan.progress.repositoriesFound) 个仓库"),
                         color: UDNSColor.text2)
            button = (String(localized: "取消"), { window.cancelScan() })
        } else if let repository = window.repository, let activity = repository.activity {
            if let current = repository.activityProgress {
                progress = current.fraction
                message.show("arrow.triangle.2.circlepath", Self.text(activity, current), color: UDNSColor.text2)
            } else {
                isSpinning = true
                message.show("gearshape.2", activity.title, color: UDNSColor.text2)
            }
            if activity.cancellable { button = (String(localized: "取消"), { repository.cancelActivity() }) }
        } else if let notice = window.notice {
            message.show(Self.symbol(for: notice.kind), notice.text, color: NSColor(Self.color(for: notice.kind)))
            if let action = notice.action {
                button = (action.title, { [openSettings] in
                    if action == .openIntegrationSettings {
                        UserDefaults.standard.set(SettingsRoot.Tab.integrations.rawValue, forKey: SettingsRoot.tabKey)
                        openSettings()
                    }
                    window.performNoticeAction(action)
                })
            }
        } else if let repository = window.repository, let error = repository.errorMessage {
            // U23：状态栏只放得下一行，点开看完整报错（和写操作失败同一个提示框）。
            message.show("exclamationmark.triangle", error, color: UDNSColor.danger, help: String(localized: "查看详情")) {
                repository.alert = RepositoryAlert(title: String(localized: "刷新仓库失败"), message: error, detail: nil)
            }
        } else if let repository = window.repository, repository.refreshIndicator.isVisible, repository.refreshIndicator.isManualRun {
            // 只有手动刷新才写「正在刷新…」；后台刷新不改状态栏文字，不来回闪（U22）。
            message.show("arrow.triangle.2.circlepath", String(localized: "正在刷新…"), color: UDNSColor.text3)
        } else if let date = window.repository?.statusRefreshedAt {
            message.show("checkmark.circle", String(localized: "已刷新 \(UFormat.relative(date, now: Date()))"), color: UDNSColor.text3,
                         help: String(localized: "上次刷新：\(UFormat.time(date))"))
        } else {
            message.isHidden = true
        }
        spinner.isHidden = !isSpinning
        if isSpinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        bar.isHidden = progress == nil
        bar.progress = progress ?? 0
        action.isHidden = button == nil
        action.title = button?.title ?? ""
        action.onPress = button?.run
    }

    private static func text(_ activity: RepositoryActivity, _ progress: GitProgress) -> String {
        var text = activity.title + " " + ActivityPhaseNames.name(progress.line.phase)
        if let percent = progress.line.percent { text += " \(percent)%" }
        if !progress.line.detail.isEmpty { text += " · " + progress.line.detail }
        return text
    }

    static func symbol(for kind: WindowModel.Notice.Kind) -> String {
        switch kind {
        case .info: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        }
    }

    static func color(for kind: WindowModel.Notice.Kind) -> Color {
        switch kind {
        case .info: UD.text2
        case .success: UD.success
        case .warning: UD.caution
        }
    }
}

/// 状态栏的一项：小图标 + 一行等宽小字；给了 `onPress` 就能点。
private final class StatusItemView: NSView {
    private let icon = NSImageView()
    private let label: UDLabel
    private var symbol: String?
    private var onPress: (() -> Void)?

    init(compression: Float, truncation: NSLineBreakMode = .byTruncatingTail) {
        label = UDLabel(style: .metric, lines: 1, truncation: truncation)
        super.init(frame: .zero)
        label.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        label.cell?.setAccessibilityElement(false)
        pin(UDDialogStack.row([icon, label], spacing: UD.Space.xxs))
        setAccessibilityElement(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ symbol: String, _ text: String, color: NSColor, help: String? = nil, onPress: (() -> Void)? = nil) {
        if symbol != self.symbol {
            self.symbol = symbol
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        icon.contentTintColor = color
        label.text = text
        label.color = color
        toolTip = help
        self.onPress = onPress
        setAccessibilityRole(onPress == nil ? .staticText : .button)
        setAccessibilityLabel(text)
        setAccessibilityValue(onPress == nil ? text : nil)
    }

    override func mouseDown(with event: NSEvent) { if onPress == nil { super.mouseDown(with: event) } }

    override func mouseUp(with event: NSEvent) {
        guard let onPress else { return super.mouseUp(with: event) }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}

/// git 进度的英文阶段名翻成中文（认不出的原样显示）。
enum ActivityPhaseNames {
    static func name(_ phase: String) -> String {
        switch phase {
        case "Enumerating objects": String(localized: "枚举对象")
        case "Counting objects": String(localized: "计数对象")
        case "Compressing objects": String(localized: "压缩对象")
        case "Receiving objects": String(localized: "接收对象")
        case "Resolving deltas": String(localized: "处理增量")
        case "Writing objects": String(localized: "写入对象")
        case "Updating files": String(localized: "检出文件")
        case "Downloading LFS objects": String(localized: "下载 LFS 对象")
        case "Uploading LFS objects": String(localized: "上传 LFS 对象")
        case "Checking out LFS objects": String(localized: "检出 LFS 对象")
        default: phase
        }
    }
}
