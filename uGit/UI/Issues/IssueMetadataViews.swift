import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// Issue 的标签、负责人、里程碑从哪来、改了往哪写：详情里点一项就写回平台，新建表单里先记着、创建时一起发。
struct IssueMetadataSource {
    var labels: () -> [HostingLabel]
    var assignees: () -> [HostingUser]
    var milestone: () -> HostingMilestone?
    var toggleLabel: (HostingLabel) -> Void
    var toggleAssignee: (HostingUser) -> Void
    var setMilestone: (HostingMilestone?) -> Void
    /// 对仓库有写权限时（不知道时也给）每行右边才有按钮。
    var canEdit: () -> Bool
    /// 正在写回的那一项。
    var saving: () -> IssueDetailModel.MetadataField? = { nil }
    var error: (IssueDetailModel.MetadataField) -> String? = { _ in nil }
    var dismissError: () -> Void = {}
    /// 无障碍标识的前缀（`issue` / `create-issue`）。
    var identifier: String

    /// 有（按 `matching` 认）就去掉，没有就加到末尾。
    static func toggle<Element>(_ element: Element, in list: inout [Element], matching: (Element, Element) -> Bool) {
        if let index = list.firstIndex(where: { matching($0, element) }) { list.remove(at: index) } else { list.append(element) }
    }

    static func isSame(_ a: HostingLabel, _ b: HostingLabel) -> Bool { a.name.caseInsensitiveCompare(b.name) == .orderedSame }
    static func isSame(_ a: HostingUser, _ b: HostingUser) -> Bool { a.login.caseInsensitiveCompare(b.login) == .orderedSame }
}

/// 「标签 / 负责人 / 里程碑」三行，右边的按钮弹出选择面板（候选项由 `IssuesModel` 按需读一次）；写回中那一行转圈，
/// 没改成的原因写在那一行下面。自己观察；内容变了调 `onChange`（外面要重新量高度时用）。
final class IssueMetadataView: NSView {
    var onChange: () -> Void = {}
    private var observation: UDObservation?

    init(issues: IssuesModel, source: IssueMetadataSource, spacing: CGFloat = UD.Space.sm) {
        super.init(frame: .zero)
        let labels = HostingMetaRowView(title: String(localized: "标签"), editSymbol: "tag", editHelp: String(localized: "设置标签"), identifier: "\(source.identifier)-labels",
                                        spacing: UD.Space.xs, picker: { Self.labelPicker(issues, source) }, onOpen: { issues.loadLabels() }, onDismissError: source.dismissError)
        let assignees = HostingMetaRowView(title: String(localized: "负责人"), editSymbol: "person.badge.plus", editHelp: String(localized: "指派负责人"),
                                           identifier: "\(source.identifier)-assignees", picker: { Self.assigneePicker(issues, source) },
                                           onOpen: { issues.loadAssignees() }, onDismissError: source.dismissError)
        let milestone = HostingMetaRowView(title: String(localized: "里程碑"), editSymbol: "flag", editHelp: String(localized: "设置里程碑"),
                                           identifier: "\(source.identifier)-milestone", picker: { Self.milestonePicker(issues, source) },
                                           onOpen: { issues.loadMilestones() }, onDismissError: source.dismissError)
        pin(UDDialogStack.group([labels, assignees, milestone], spacing: spacing))
        observation = UDObservation { [weak self] in
            let canEdit = source.canEdit(), saving = source.saving()
            let labelValues = source.labels(), people = source.assignees(), goal = source.milestone()
            labels.show("\(labelValues)", values: {
                labelValues.isEmpty ? [HostingMetaRowView.placeholder(String(localized: "无"))] : labelValues.map { DetailCell.row([ChipView.issueLabel($0)], height: 22) }
            }, canEdit: canEdit, isBusy: saving == .labels, error: source.error(.labels).map { String(localized: "标签没有改成：\($0)") })
            assignees.show("\(people)", values: {
                people.isEmpty ? [HostingMetaRowView.placeholder(String(localized: "无人负责"))] : people.map { DetailCell.user($0, height: 22) }
            }, canEdit: canEdit, isBusy: saving == .assignees, error: source.error(.assignees).map { String(localized: "负责人没有改成：\($0)") })
            milestone.show("\(String(describing: goal))", values: { [goal.map(Self.milestoneValue) ?? HostingMetaRowView.placeholder(String(localized: "无"))] },
                           canEdit: canEdit, isBusy: saving == .milestone, error: source.error(.milestone).map { String(localized: "里程碑没有改成：\($0)") })
            self?.onChange()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func milestoneValue(_ milestone: HostingMilestone) -> NSView {
        let title = UDLabel(milestone.title, style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
        var views: [NSView] = [UDSymbolView("flag", size: 10.5, color: UDNSColor.text3), title]
        if let due = milestone.dueOn { views.append(UDLabel(String(localized: "· 截止 \(dueText(due))"), style: .note, color: UDNSColor.text3, lines: 1)) }
        return DetailCell.row(views, height: 22)
    }

    /// 截止日期只到天（「yyyy-MM-dd」）：截止多在将来，相对时间只会说「刚刚」。
    private static func dueText(_ date: Date) -> String { String(UFormat.dateTime(date).prefix(10)) }

    // MARK: - 选择面板

    private static func labelPicker(_ issues: IssuesModel, _ source: IssueMetadataSource) -> HostingPicker {
        HostingPicker(
            searchPlaceholder: String(localized: "搜索标签"),
            options: {
                let selected = source.labels()
                return issues.labelOptions.items.map { label in
                    .init(id: label.name, isSelected: selected.contains { IssueMetadataSource.isSame($0, label) }, spoken: label.name,
                          matches: { label.name.localizedStandardContains($0) },
                          label: [IssueRow.pill(label)] + (label.description.map { [HostingPickerLabel.note($0)] } ?? [])) { source.toggleLabel(label) }
                }
            },
            load: { issues.labelOptions.load },
            loadingText: String(localized: "正在读取标签…"),
            emptyText: String(localized: "仓库还没有标签"),
            failedText: { String(localized: "读取标签失败：\($0)") },
            isBusy: { source.saving() != nil },
            onRetry: { issues.loadLabels(force: true) }
        )
    }

    private static func assigneePicker(_ issues: IssuesModel, _ source: IssueMetadataSource) -> HostingPicker {
        HostingPicker(
            searchPlaceholder: String(localized: "搜索用户"),
            options: {
                let selected = source.assignees()
                return issues.assigneeOptions.items.map { user in
                    .init(id: user.login, isSelected: selected.contains { IssueMetadataSource.isSame($0, user) }, spoken: user.login,
                          matches: { HostingPickerLabel.matches(user, $0) }, label: HostingPickerLabel.user(user)) { source.toggleAssignee(user) }
                }
            },
            load: { issues.assigneeOptions.load },
            loadingText: String(localized: "正在读取可指派的人…"),
            emptyText: String(localized: "没有可指派的人"),
            failedText: { String(localized: "读取可指派的人失败：\($0)") },
            isBusy: { source.saving() != nil },
            onRetry: { issues.loadAssignees(force: true) }
        )
    }

    /// 单选：点一项就换成它（再点已选的那项是清掉），选完收起；最上面「无里程碑」清掉。
    private static func milestonePicker(_ issues: IssuesModel, _ source: IssueMetadataSource) -> HostingPicker {
        HostingPicker(
            searchPlaceholder: String(localized: "搜索里程碑"),
            options: {
                let selected = source.milestone()
                return issues.milestoneOptions.items.map { milestone in
                    .init(id: String(milestone.id), isSelected: milestone.id == selected?.id, spoken: milestone.title,
                          matches: { milestone.title.localizedStandardContains($0) },
                          label: [.symbol(.init(name: "flag", size: 11, color: NativeRowInk.text3, width: 14)), HostingPickerLabel.title(milestone.title)]
                              + (milestone.dueOn.map { [HostingPickerLabel.note(String(localized: "截止 \(dueText($0))"))] } ?? [])) {
                        source.setMilestone(milestone.id == selected?.id ? nil : milestone)
                    }
                }
            },
            load: { issues.milestoneOptions.load },
            loadingText: String(localized: "正在读取里程碑…"),
            emptyText: String(localized: "没有进行中的里程碑"),
            failedText: { String(localized: "读取里程碑失败：\($0)") },
            isBusy: { source.saving() != nil },
            onRetry: { issues.loadMilestones(force: true) },
            clear: {
                let title = String(localized: "无里程碑")
                return .init(id: "", isSelected: source.milestone() == nil, spoken: title, matches: { _ in false },
                             label: [.text(.init(string: title, font: HostingPickerLabel.font, color: NativeRowInk.text2))]) { source.setMilestone(nil) }
            }
        )
    }
}
