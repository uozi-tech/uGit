import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 选分支对话框的候选（纯逻辑，可单测）：同标题栏分支下拉的分组（默认分支 / 最近 / 其他），去掉当前分支；
/// 从分支行发起时的目标即使被分组规则藏起来（例如有本地跟踪分支的远端分支）也放在「其他」最前面。
nonisolated enum ChooseBranchCandidates {
    static func make(
        branches: [GitBranch],
        recentNames: [String],
        defaultName: String?,
        preselected: GitBranch?,
        query: String
    ) -> BranchPickerFilter.Result {
        let candidates = branches.filter { !$0.isHead }
        var result = BranchPickerFilter.filter(candidates, recentNames: recentNames, defaultName: defaultName, query: query)
        if let preselected, !preselected.isHead, !contains(result, preselected), NameFilter(query).matches(preselected.displayName) {
            result.other.insert(preselected, at: 0)
        }
        return result
    }

    /// 打开时选中谁：发起的分支 → 默认分支（不是当前分支时）→ 不选。
    static func initialSelection(preselected: GitBranch?, result: BranchPickerFilter.Result) -> GitBranch? {
        if let preselected, !preselected.isHead { return preselected }
        return result.defaultBranch
    }

    static func contains(_ result: BranchPickerFilter.Result, _ branch: GitBranch) -> Bool {
        result.defaultBranch?.refName == branch.refName
            || result.recent.contains { $0.refName == branch.refName }
            || result.other.contains { $0.refName == branch.refName }
    }
}

/// 合并 / 压缩合并 / 变基前选分支的状态：过滤词、选中的分支、预览。换选中即取消上一次预览。
@Observable
final class ChooseBranchModel {
    enum PreviewState: Equatable {
        case idle
        case loading
        case loaded(GitBranchPreview)
        case failed(String)
    }

    let repository: RepositoryModel
    let operation: BranchOperation
    let preselected: GitBranch?
    var query = ""
    private(set) var selection: GitBranch?
    private(set) var preview: PreviewState = .idle

    @ObservationIgnored private let hostingDefault: () -> String?
    @ObservationIgnored private let memo = BodyMemo<BranchPickerQuery, BranchPickerFilter.Result>()
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(repository: RepositoryModel, operation: BranchOperation, preselected: GitBranch?, hostingDefault: @escaping () -> String?) {
        self.repository = repository
        self.operation = operation
        self.preselected = preselected
        self.hostingDefault = hostingDefault
        select(ChooseBranchCandidates.initialSelection(preselected: preselected, result: candidates))
    }

    isolated deinit { previewTask?.cancel() }

    var current: String { repository.currentBranchName ?? "HEAD" }

    var candidates: BranchPickerFilter.Result {
        let key = BranchPickerQuery(branches: repository.branches, recentNames: repository.recentBranchNames,
                                    remoteDefault: repository.remoteDefaultBranch, hostingDefault: hostingDefault(),
                                    preselected: preselected, query: query)
        return memo(key) {
            ChooseBranchCandidates.make(branches: key.branches, recentNames: key.recentNames, defaultName: key.defaultName,
                                        preselected: key.preselected, query: key.query)
        }
    }

    var summary: BranchOperationSummary? {
        guard case .loaded(let value) = preview, let selection else { return nil }
        return BranchOperationSummary.describe(operation, preview: value, current: current, target: selection.displayName)
    }

    /// 预览还没出来、读失败时也允许开始（预览只是参考，git 会给出真实结果）；预览判定不能开始时禁用。
    var canStart: Bool {
        guard selection != nil, !repository.isBusy else { return false }
        return summary?.canStart ?? true
    }

    func select(_ branch: GitBranch?) {
        guard branch?.refName != selection?.refName else { return }
        selection = branch
        previewTask?.cancel()
        guard let branch else {
            preview = .idle
            return
        }
        preview = .loading
        previewTask = Task { [weak self, repository, operation] in
            let result: PreviewState
            do {
                result = .loaded(try await repository.branchPreview(operation, target: branch))
            } catch is CancellationError {
                return
            } catch {
                result = .failed(GitErrorPresentation.message(for: error))
            }
            guard !Task.isCancelled else { return }
            self?.preview = result
        }
    }
}

extension BranchDialogs {
    /// 照 GitHub Desktop `choose-branch`：可过滤的分支列表 + 预览行（「将把 N 个提交合并进 当前」/「已是最新」/「会有冲突」）。
    func choose(for operation: BranchOperation, preselected: GitBranch?) -> NSView {
        let repository = repository
        let model = ChooseBranchModel(repository: repository, operation: operation, preselected: preselected, hostingDefault: hostingDefault)
        let search = UDSearchFieldView(placeholder: String(localized: "过滤分支"), showsHotkeyChip: false) { model.query = $0 }
        search.focus()
        let preview = BranchPreviewLine()
        return DialogFormView(
            title: operation.title(current: model.current), confirmTitle: String(localized: "选择一个分支"),
            rows: [UDDialogStack.group([search, HostedListView(height: 260, ChooseBranchList(model: model)), preview], spacing: UD.Space.sm)],
            onCancel: { repository.branchDialog = nil }
        ) { dialog in
            dialog.confirmTitle = model.selection.map { operation.confirmTitle(target: $0.displayName) } ?? String(localized: "选择一个分支")
            dialog.canConfirm = model.canStart
            preview.show(model)
        } onConfirm: {
            guard model.canStart, let selection = model.selection else { return }
            repository.branchDialog = nil
            repository.start(operation, with: selection)
        }
    }
}

private struct ChooseBranchList: View {
    let model: ChooseBranchModel

    private static let listStyle = BranchChoiceList.Style(
        rowHeight: 25, horizontalPadding: 8, dateColor: NativeRowInk.text4, identifierPrefix: "choose-branch-row:",
        metrics: NativeListMetrics(inset: 4, bottomPadding: 4))

    var body: some View {
        let result = model.candidates
        Group {
            if result.isEmpty {
                Text(model.repository.branches.count <= 1 ? String(localized: "没有其他分支") : String(localized: "没有匹配的分支"))
                    .udTextStyle(.label)
                    .foregroundStyle(UD.text3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                BranchChoiceList(sections: BranchChoiceList.sections(result, headerHeight: 22, leading: 8), style: Self.listStyle,
                                 selectedRef: model.selection?.refName) { model.select($0) }
                    .padding(.top, 4)
            }
        }
        .udWell()
    }
}

/// 列表下面那行预览：图标 + 一句话，读屏当成一句念。
private final class BranchPreviewLine: NSView {
    private let icon = NSStackView()
    private let label = UDLabel(style: .note, color: UDNSColor.text3)

    init() {
        super.init(frame: .zero)
        let row = UDDialogStack.row([icon, label], spacing: 6)
        row.alignment = .top
        pin(row)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier("choose-branch-preview")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ model: ChooseBranchModel) {
        switch model.preview {
        case .idle:
            set(Self.prompt(model.operation), color: UDNSColor.text3)
        case .loading:
            set(String(localized: "正在比较 \(model.current) 与 \(model.selection?.displayName ?? "")…"), color: UDNSColor.text3)
        case .failed(let message):
            set(message, symbol: ("exclamationmark.triangle", UDNSColor.warning))
        case .loaded:
            guard let summary = model.summary else { return }
            let symbol = switch summary.tone {
            case .neutral: ("info.circle", UDNSColor.text3)
            case .success: ("checkmark.circle", UDNSColor.success)
            case .warning: ("exclamationmark.triangle", UDNSColor.warning)
            }
            set(summary.text, symbol: symbol)
        }
    }

    private func set(_ text: String, symbol: (String, NSColor)? = nil, color: NSColor = UDNSColor.text2) {
        icon.setViews(symbol.map { [UDSymbolView($0.0, size: 12, color: $0.1)] } ?? [], in: .leading)
        icon.isHidden = symbol == nil
        label.text = text
        label.color = color
        setAccessibilityLabel(text)
        setAccessibilityValue(text)
    }

    override func accessibilityChildren() -> [Any]? { [] }

    /// 整句写全（不拼动词片段，别的语言语序不同）。
    private static func prompt(_ operation: BranchOperation) -> String {
        switch operation {
        case .merge: String(localized: "选择要合并的分支")
        case .squashMerge: String(localized: "选择要压缩合并的分支")
        case .rebase: String(localized: "选择要变基到的分支")
        }
    }
}
