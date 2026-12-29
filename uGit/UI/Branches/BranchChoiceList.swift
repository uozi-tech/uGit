import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 选一个分支的列表（标题栏分支下拉、选分支对话框、拣选到…）：原生表格 + 自绘行，几千个远端分支也只建可见行。
struct BranchChoiceList: View {
    struct Style {
        var rowHeight: CGFloat
        var horizontalPadding: CGFloat
        /// 当前分支打勾、点了没反应（分支下拉）；否则当前分支和别的一样能选。
        var headIsCurrent = false
        /// 当前分支用绿色实心勾标出来，但照样能选（拣选的目标可以就是它）。
        var headSymbol = false
        /// 行尾的提交时间；nil 不显示。
        var dateColor: NSColor?
        var identifierPrefix: String?
        var metrics = NativeListMetrics(inset: 0, bottomPadding: 0)
    }

    let sections: [NativeListSection<GitBranch>]
    let style: Style
    var selectedRef: String?
    var isDisabled = false
    let onPick: (GitBranch) -> Void

    var body: some View {
        NativeList(
            sections: sections,
            metrics: metrics,
            row: { branch, _ in row(branch) },
            onClick: { branch, _ in
                if canPick(branch) { onPick(branch) }
            },
            accessibilityLabel: String(localized: "分支")
        )
    }

    private var metrics: NativeListMetrics {
        var metrics = style.metrics
        metrics.rowHeight = style.rowHeight
        return metrics
    }

    /// 全部内容的高度（弹层按它定高）。
    var contentHeight: CGFloat { metrics.height(of: sections) }

    private func isCurrent(_ branch: GitBranch) -> Bool { style.headIsCurrent && branch.isHead }
    private func canPick(_ branch: GitBranch) -> Bool { !isDisabled && !isCurrent(branch) }

    private static let nameFont = DrawFont.mono(12)
    private static let dateFont = DrawFont.system(10.5)

    private func row(_ branch: GitBranch) -> NativeRow {
        let selected = branch.refName == selectedRef
        let current = isCurrent(branch)
        let date = style.dateColor == nil ? nil : branch.committerDate.map { UFormat.relative($0) }
        var items: [NativeRow.Item] = [
            .symbol(symbol(branch, current: current)),
            .text(.init(string: branch.displayName, font: Self.nameFont, color: current || (selected && style.headSymbol) ? NativeRowInk.accent : NativeRowInk.text,
                        truncation: .byTruncatingMiddle)),
            .spacer(min: 0),
        ]
        if let date, let color = style.dateColor {
            items.append(.text(.init(string: date, font: Self.dateFont, color: color, priority: 1)))
        }
        return NativeRow(
            items: items, spacing: 8, leading: style.horizontalPadding, trailing: style.horizontalPadding, isSelected: selected,
            opacity: isDisabled && !current ? 0.5 : 1, highlightsOnHover: canPick(branch), toolTip: branch.displayName,
            accessibility: .init(label: [branch.displayName, date].compactMap { $0 }.joined(separator: "，"),
                                 identifier: style.identifierPrefix.map { $0 + branch.refName }, isSelected: selected || current))
    }

    private func symbol(_ branch: GitBranch, current: Bool) -> NativeRowSymbol {
        if current { return .init(name: "checkmark", size: 11, weight: .semibold, color: NativeRowInk.accent, width: 14) }
        if style.headSymbol, branch.isHead { return .init(name: "checkmark.circle.fill", size: 11, color: NativeRowInk.success, width: 14) }
        return .init(name: branch.isRemote ? "cloud" : "arrow.triangle.branch", size: 11, color: NativeRowInk.text3, width: 14)
    }

    /// 组标题（默认分支 / 最近 / 其他）。
    static func header(_ title: String, height: CGFloat, leading: CGFloat) -> NativeListSection<GitBranch>.Header {
        .init(height: height, view: { ListCaptionHeader(title, inset: leading, bottomInset: 2) }, token: title)
    }

    /// 过滤结果 → 分组（空的组不出现）。
    static func sections(_ result: BranchPickerFilter.Result, headerHeight: CGFloat, leading: CGFloat) -> [NativeListSection<GitBranch>] {
        [
            (String(localized: "默认分支"), result.defaultBranch.map { [$0] } ?? []),
            (String(localized: "最近"), result.recent),
            (String(localized: "其他"), result.other),
        ].filter { !$0.1.isEmpty }.map { title, branches in
            NativeListSection(header: header(title, height: headerHeight, leading: leading), rows: branches)
        }
    }
}

/// 一次计算的结果，输入没变就直接用上次的（放在 `@State` 里）。body 里按过滤词筛几千个分支要几毫秒，
/// 而 body 会因为选中、预览到达、`isBusy` 变化反复重跑；数组没换时 `==` 只比缓冲区，是 O(1)。
final class BodyMemo<Key: Equatable, Value> {
    private var last: (key: Key, value: Value)?

    func callAsFunction(_ key: Key, _ compute: () -> Value) -> Value {
        if let last, last.key == key { return last.value }
        let value = compute()
        last = (key, value)
        return value
    }
}

/// `BranchPickerFilter` 的输入（`BodyMemo` 的键）。
struct BranchPickerQuery: Equatable {
    var branches: [GitBranch]
    var recentNames: [String]
    var remoteDefault: String?
    var hostingDefault: String?
    var preselected: GitBranch?
    var query: String

    var defaultName: String? {
        BranchPickerFilter.defaultBranchName(remoteDefault: remoteDefault, hostingDefault: hostingDefault, branches: branches)
    }
}
