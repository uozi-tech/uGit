import AppKit
import GitKit
import UDesignKit

/// 子模块 diff 上的两个动作（不传时只读展示，如储藏页）。
struct SubmoduleDiffActions {
    var open: (String) -> Void
    var update: (String) -> Void

    static func repository(_ repository: RepositoryModel) -> SubmoduleDiffActions {
        SubmoduleDiffActions(
            open: { [weak repository] path in repository?.openSubmodule(path: path) },
            update: { [weak repository] path in repository?.updateSubmodules(paths: [path]) }
        )
    }
}

/// `DiffContent.submodule` 的展示（`DiffSubmoduleClassifier` 认出来的）：旧 → 新提交、dirty 说明，
/// 有动作时给「打开子模块」「更新到记录的提交」。
enum DiffSubmodulePlaceholder {
    static func make(_ change: GitSubmoduleChange, actions: SubmoduleDiffActions?) -> PlaceholderView {
        let revision = UDTextStyle(size: 12, line: 18, isMonospaced: true)
        func sha(_ value: String?, none: String) -> UDLabel {
            let label = UDLabel(value.map { String($0.prefix(10)) } ?? none, style: revision, color: UDNSColor.text2, lines: 1)
            label.isSelectable = true
            return label
        }
        let summary = UDLabel(Self.summary(change), style: .label, color: change.isDirty ? UDNSColor.caution : UDNSColor.text3)
        summary.alignment = .center
        var extras: [NSView] = [
            UDDialogStack.row([sha(change.oldSHA, none: String(localized: "（新增）")), UDSymbolView("arrow.right", size: 10, color: UDNSColor.text2),
                               sha(change.newSHA, none: String(localized: "（删除）"))], spacing: UD.Space.sm),
            summary,
        ]
        if let actions, change.newSHA != nil {
            extras.append(UDDialogStack.row([
                UDButtonView(String(localized: "打开子模块"), style: .secondary, height: 28) { actions.open(change.path) },
                UDButtonView(String(localized: "更新到记录的提交"), style: .secondary, height: 28) { actions.update(change.path) },
            ], spacing: UD.Space.sm))
        }
        return PlaceholderView(symbol: "shippingbox", title: String(localized: "子模块 \(change.path)"), titleColor: UDNSColor.text, extras: extras)
    }

    static func summary(_ change: GitSubmoduleChange) -> String {
        var parts: [String] = []
        switch (change.oldSHA, change.newSHA) {
        case (nil, _): parts.append(String(localized: "新增了这个子模块。"))
        case (_, nil): parts.append(String(localized: "删除了这个子模块。"))
        case let (old?, new?) where old == new: parts.append(String(localized: "指向的提交未改变。"))
        default: parts.append(String(localized: "子模块指向的提交已改变。"))
        }
        if change.isDirty { parts.append(String(localized: "子模块的工作区中有未提交的改动（-dirty），需要在子模块中提交或丢弃。")) }
        return parts.joined(separator: " ")
    }
}
