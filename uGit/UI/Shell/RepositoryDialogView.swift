import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 图谱 / 工作树页的对话框（`RepositoryModel.dialog`）。内容都是 `DialogFormView`。
struct RepositoryDialogView: View {
    let window: WindowModel
    let repository: RepositoryModel
    let dialog: RepositoryDialog

    var body: some View {
        AppKitModal(id: dialog.id, width: width, onDismiss: { repository.dialog = nil }) {
            let dialogs = RepositoryDialogs(window: window, repository: repository)
            return switch dialog {
            case .createBranch(let commit): dialogs.createBranch(at: commit)
            case .createTag(let commit): dialogs.createTag(at: commit)
            case .addWorktree(let draft): dialogs.addWorktree(draft)
            case .removeWorktree(let worktree): dialogs.removeWorktree(worktree)
            case .lockWorktree(let worktree): dialogs.lockWorktree(worktree)
            case .moveWorktree(let worktree): dialogs.moveWorktree(worktree)
            case .reword(let commit): dialogs.reword(commit)
            case .squash(let commits, let message): dialogs.squash(commits, message: message)
            case .cherryPickTo(let commits): dialogs.cherryPick(commits)
            case .deleteTag(let tag): dialogs.deleteTag(tag)
            case .stash(let draft): StashComposerDialog.content(repository: repository, draft: draft)
            }
        }
    }

    private var width: CGFloat {
        switch dialog {
        case .moveWorktree, .stash: 480
        default: 420
        }
    }
}

/// tag 名的本地预校验（最终以 `git check-ref-format` 为准）。
enum TagNameValidation {
    static func message(for name: String, existing: [GitTag]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        if trimmed.contains(" ") { return String(localized: "tag 名不能包含空格") }
        let forbidden = ["..", "~", "^", ":", "?", "*", "[", "\\", "@{"]
        if forbidden.contains(where: trimmed.contains) || trimmed.hasPrefix("-") || trimmed.hasSuffix("/")
            || trimmed.hasSuffix(".lock") || trimmed.hasSuffix(".") || trimmed.hasPrefix("/") {
            return String(localized: "tag 名不合法")
        }
        if existing.contains(where: { $0.name == trimmed }) {
            return String(localized: "已有同名 tag")
        }
        return nil
    }
}

/// 各对话框的内容。
struct RepositoryDialogs {
    let window: WindowModel
    let repository: RepositoryModel

    private func close() { repository.dialog = nil }

    func createBranch(at commit: GitCommit) -> NSView {
        let repository = repository
        let name = UDTextFieldView(placeholder: String(localized: "分支名，如 fix/crash"), monospaced: true)
        let checkout = UDCheckboxView(String(localized: "创建后切换到该分支"), isOn: true)
        name.focus()
        return DialogFormView(
            title: String(localized: "基于提交新建分支"),
            message: String(localized: "起点 \(commit.shortSHA)「\(commit.subject)」"),
            confirmTitle: String(localized: "创建"), rows: [name, DialogFormView.row(checkout)], onCancel: close
        ) { dialog in
            name.errorMessage = BranchNameValidation.message(for: name.text, existing: repository.branches)
            dialog.canConfirm = !name.text.trimmingCharacters(in: .whitespaces).isEmpty && name.errorMessage == nil
        } onConfirm: {
            repository.dialog = nil
            repository.createBranch(name.text.trimmingCharacters(in: .whitespaces), at: commit, checkout: checkout.isOn)
        }
    }

    func createTag(at commit: GitCommit) -> NSView {
        let repository = repository
        let name = UDTextFieldView(placeholder: String(localized: "tag 名，如 v1.2.0"), monospaced: true)
        let note = UDTextAreaView(placeholder: String(localized: "说明（可选）"), minHeight: 60, maxHeight: 120)
        name.focus()
        return DialogFormView(
            title: String(localized: "打 tag"),
            message: String(localized: "在 \(commit.shortSHA)「\(commit.subject)」上创建。填写说明则创建附注 tag，否则创建轻量 tag；tag 只保存在本地，推送时再一并带上。"),
            confirmTitle: String(localized: "创建"), rows: [name, note], onCancel: close
        ) { dialog in
            name.errorMessage = TagNameValidation.message(for: name.text, existing: repository.tags)
            dialog.canConfirm = !name.text.trimmingCharacters(in: .whitespaces).isEmpty && name.errorMessage == nil
        } onConfirm: {
            repository.dialog = nil
            repository.createTag(name.text.trimmingCharacters(in: .whitespaces), at: commit, message: note.text)
        }
    }

    // MARK: 工作树

    func addWorktree(_ initial: WorktreeDraft) -> NSView {
        let window = window, repository = repository
        let state = DialogState(initial)
        let mode = UDSegmentedView(selection: initial.mode, options: [
            (WorktreeDraft.Mode.newBranch, String(localized: "新分支")),
            (WorktreeDraft.Mode.existingBranch, String(localized: "已有分支")),
            (WorktreeDraft.Mode.detached, String(localized: "分离检出")),
        ])
        mode.onChange = { state.value.mode = $0 }

        func setBranch(_ name: String) {
            state.value.branch = name
            if !state.value.pathEdited { state.value.path = repository.defaultWorktreePath(for: name) }
        }
        let branch = UDTextFieldView(label: String(localized: "分支名"), placeholder: String(localized: "如 feature/login"), monospaced: true)
        branch.onChange = { setBranch($0) }
        let start = UDTextFieldView(placeholder: "HEAD", monospaced: true)
        start.onChange = { state.value.startPoint = $0 }
        let path = UDTextFieldView(label: String(localized: "目录"), placeholder: String(localized: "工作树所在目录"), monospaced: true)
        path.onChange = {
            state.value.path = $0
            state.value.pathEdited = true
        }
        path.trailingButton = UDButtonView(String(localized: "选择…"), style: .secondary, height: 34) {
            let urls = window.pickDirectories(WindowModel.DirectoryPanelRequest(
                allowsMultipleSelection: false,
                prompt: String(localized: "选择"),
                message: String(localized: "选择存放工作树的目录（会在其中新建子目录）")
            ))
            guard let parent = urls.first else { return }
            let name = (state.value.path as NSString).lastPathComponent
            state.value.path = parent.appendingPathComponent(name.isEmpty ? repository.name : name).path
            state.value.pathEdited = true
        }
        let existing = UDPickerView<String>(selection: initial.branch, options: [], placeholder: String(localized: "选择本地分支"), menuWidth: 360,
                                            height: 34, fillsWidth: true, accessibilityName: String(localized: "分支")) { setBranch($0) }
        let noBranches = UDLabel(String(localized: "没有可用的本地分支（都已在某个工作树里检出）"), style: .note, color: UDNSColor.text3)
        let existingRow = UDDialogStack.group([UDLabel(String(localized: "分支"), style: .label, color: UDNSColor.text3), existing, noBranches])
        let open = UDCheckboxView(String(localized: "创建后在本窗口打开（加入仓库列表）"), isOn: initial.openAfterCreate)
        open.onChange = { state.value.openAfterCreate = $0 }
        branch.focus()

        return DialogFormView(
            title: String(localized: "新建工作树"),
            message: String(localized: "在另一个目录检出分支，与当前工作区互不影响（git worktree add）。"),
            confirmTitle: String(localized: "创建"),
            rows: [UDDialogStack.row([mode, UDDialogStack.spacer()]), branch, existingRow, start, path, DialogFormView.row(open)], onCancel: close
        ) { dialog in
            let draft = state.value
            branch.isHidden = draft.mode != .newBranch
            existingRow.isHidden = draft.mode != .existingBranch
            start.isHidden = draft.mode == .existingBranch
            start.label = draft.mode == .newBranch ? String(localized: "起点（留空为当前 HEAD）") : String(localized: "提交或引用（留空为当前 HEAD）")
            start.placeholder = draft.mode == .newBranch ? repository.branchLabel ?? "HEAD" : "HEAD"
            branch.text = draft.branch
            start.text = draft.startPoint
            path.text = draft.path

            // 已在某个工作树里检出的分支不能再检出（git 会拒绝），列表里不给。
            let checkedOut = Set(repository.worktreesPage.worktrees.compactMap(\.branchName))
            let available = repository.branches.filter { !$0.isRemote && !checkedOut.contains($0.name) }.map(\.name)
            if existing.options.map(\.value) != available { existing.options = available.map { ($0, $0) } }
            existing.selection = draft.branch
            existing.isEnabled = !available.isEmpty
            noBranches.isHidden = !available.isEmpty

            branch.errorMessage = draft.mode == .newBranch ? BranchNameValidation.message(for: draft.branch, existing: repository.branches) : nil
            let hasBranch = draft.mode == .detached || !draft.branch.trimmingCharacters(in: .whitespaces).isEmpty
            dialog.canConfirm = hasBranch && !draft.path.trimmingCharacters(in: .whitespaces).isEmpty && branch.errorMessage == nil
        } onConfirm: {
            repository.dialog = nil
            repository.addWorktree(state.value) { path in
                Task { await window.openDirectory(URL(fileURLWithPath: path, isDirectory: true)) }
            }
        }
    }

    func removeWorktree(_ worktree: GitWorktree) -> NSView {
        let window = window, repository = repository
        let force = UDCheckboxView(worktree.isLocked
            ? String(localized: "工作树已锁定，仍然删除（--force --force）")
            : String(localized: "即使有未提交的改动也删除（--force）"))
        return DialogFormView(
            title: String(localized: "删除工作树「\((worktree.path as NSString).lastPathComponent)」？"),
            message: String(localized: "会删除目录 \(RepositoryListItem.abbreviatingHome(worktree.path)) 及 git 中的工作树记录，分支保留。目录中未提交的改动和未跟踪文件会一并删除，无法撤销。"),
            confirmTitle: String(localized: "删除"), confirmStyle: .danger, rows: [DialogFormView.row(force)], onCancel: close
        ) {
            repository.dialog = nil
            repository.removeWorktree(worktree, force: force.isOn) { path in
                window.forgetRepository(path: path)
            }
        }
    }

    /// 锁定工作树：原因可选（会显示在列表与概览里）。锁住后 `prune` 不清它，删除要强制两次。
    func lockWorktree(_ worktree: GitWorktree) -> NSView {
        let repository = repository
        let reason = UDTextFieldView(label: String(localized: "原因"), placeholder: String(localized: "可选，如：放在移动硬盘上"))
        reason.focus()
        return DialogFormView(
            title: String(localized: "锁定工作树「\(worktree.displayName)」"),
            message: String(localized: "锁定后，「清理」（git worktree prune）不会删除它的记录，删除时要额外确认。适合放在移动硬盘、网络盘上的工作树。"),
            confirmTitle: String(localized: "锁定"), rows: [reason], onCancel: close
        ) {
            repository.dialog = nil
            repository.lockWorktree(worktree, reason: reason.text)
        }
    }

    /// 移动工作树到新目录（`git worktree move`）。新目录不能已存在；锁定或含子模块时 git 会拒绝，原样显示它的输出。
    func moveWorktree(_ worktree: GitWorktree) -> NSView {
        let window = window, repository = repository
        let path = UDTextFieldView(label: String(localized: "新目录"), placeholder: String(localized: "新的工作树目录"),
                                   text: worktree.suggestedMovePath, monospaced: true)
        func target() -> String { (path.text.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }
        path.focus()
        let dialog = DialogFormView(
            title: String(localized: "移动工作树「\(worktree.displayName)」"),
            message: String(localized: "目录连同其中的改动整体移走，分支与提交不受影响。它在仓库列表里的话会换成新路径。"),
            confirmTitle: String(localized: "移动"), rows: [path], onCancel: close
        ) { dialog in
            path.errorMessage = Self.moveProblem(target(), from: worktree)
            dialog.canConfirm = path.errorMessage == nil
        } onConfirm: {
            let target = target()
            // 填完到点确认之间目录可能刚被建出来，再核一次。
            guard Self.moveProblem(target, from: worktree) == nil else { return }
            repository.dialog = nil
            repository.moveWorktree(worktree, to: target) { from, to in
                Task { await window.relocateRepository(from: from, to: to) }
            }
        }
        path.trailingButton = UDButtonView(String(localized: "选择…"), style: .secondary, height: 34) { [weak dialog] in
            let urls = window.pickDirectories(WindowModel.DirectoryPanelRequest(
                allowsMultipleSelection: false,
                prompt: String(localized: "选择"),
                message: String(localized: "选择新的父目录（会在其中新建同名子目录）")
            ))
            guard let parent = urls.first else { return }
            path.text = parent.appendingPathComponent(worktree.displayName).path
            dialog?.refresh()
        }
        return dialog
    }

    /// 空、和原目录相同、已存在：不让提交（已存在时 git 也会拒绝，这里先说清楚）。
    private static func moveProblem(_ target: String, from worktree: GitWorktree) -> String? {
        if target.isEmpty { return String(localized: "请填写新目录") }
        if WorktreesModel.canonicalPath(target) == WorktreesModel.canonicalPath(worktree.path) { return String(localized: "和原目录相同") }
        if FileManager.default.fileExists(atPath: target) { return String(localized: "这个目录已存在") }
        return nil
    }

    // MARK: 改写历史 / 拣选 / tag

    /// 编辑提交说明（reword）：预填原说明，标题必填。
    func reword(_ commit: GitCommit) -> NSView {
        let repository = repository
        let summary = UDTextFieldView(label: String(localized: "标题"), placeholder: String(localized: "提交标题"), text: commit.subject)
        let details = UDTextAreaView(label: String(localized: "详细说明"), placeholder: String(localized: "可选"), text: commit.body, minHeight: 80, maxHeight: 200)
        summary.focus()
        return DialogFormView(
            title: String(localized: "编辑提交说明"),
            message: String(localized: "\(commit.shortSHA) 及之后的提交会被重写（SHA 改变，内容不变）。10 秒内可在状态栏撤销。"),
            confirmTitle: String(localized: "保存"), rows: [summary, details], onCancel: close
        ) { dialog in
            let unchanged = summary.text == commit.subject && details.text == commit.body
            dialog.canConfirm = !summary.text.trimmingCharacters(in: .whitespaces).isEmpty && !unchanged
        } onConfirm: {
            repository.dialog = nil
            repository.reword(commit, message: GitCommitMessage.compose(summary: summary.text.trimmingCharacters(in: .whitespaces),
                                                                        description: details.text))
        }
    }

    /// 压缩：列出参与的提交，说明预填为各提交说明从旧到新拼起来。
    func squash(_ commits: [GitCommit], message: String) -> NSView {
        let repository = repository
        let list = UDDialogStack.group(commits.reversed().map {
            UDLabel("\($0.shortSHA)  \($0.subject)", style: .metric, color: UDNSColor.text2, lines: 1)
        }, spacing: 2)
        let text = UDTextAreaView(label: String(localized: "压缩后的提交说明"), placeholder: String(localized: "第一行是标题"), text: message,
                                  minHeight: 120, maxHeight: 260)
        text.focus()
        return DialogFormView(
            title: String(localized: "把 \(commits.count) 个提交压缩成一个"),
            message: String(localized: "按从旧到新的顺序压缩，结果放在最旧提交的位置；之后的提交会被重写。10 秒内可在状态栏撤销。"),
            confirmTitle: String(localized: "压缩"), rows: [list, text], onCancel: close
        ) { dialog in
            dialog.canConfirm = !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } onConfirm: {
            repository.dialog = nil
            repository.squash(commits, message: text.text)
        }
    }

    /// 「拣选到其他分支…」：选一个本地分支。
    func cherryPick(_ commits: [GitCommit]) -> NSView {
        let repository = repository
        let selection = DialogState("")
        let list = CherryPickTargetList(repository: repository, selection: selection)
        return DialogFormView(
            title: commits.count == 1
                ? String(localized: "把 \(commits[0].shortSHA) 拣选到…")
                : String(localized: "把 \(commits.count) 个提交拣选到…"),
            message: String(localized: "选择目标分支。若不是当前分支，会先切换过去（工作区需保持干净），拣选后停留在该分支。也可以直接把提交拖到「分支」页的分支上。"),
            confirmTitle: String(localized: "下一步"),
            rows: [HostedListView(height: min(list.contentHeight, 240), list)], onCancel: close
        ) { dialog in
            dialog.canConfirm = !selection.value.isEmpty
        } onConfirm: {
            repository.dialog = nil
            repository.requestCherryPick(commits, onto: selection.value)
        }
    }

    /// 删除 tag：本地，可选同时删远端（要联网，先确认）。
    func deleteTag(_ tag: GitTag) -> NSView {
        let repository = repository
        let alsoRemote = repository.defaultRemote.map {
            UDCheckboxView(String(localized: "同时删除 \($0) 上的此 tag（他人已获取的副本不受影响）"))
        }
        return DialogFormView(
            title: String(localized: "删除 tag「\(tag.name)」？"),
            message: String(localized: "tag 指向的提交不受影响；删除的本地 tag 可在同一提交上重新创建。"),
            confirmTitle: String(localized: "删除"), confirmStyle: .danger, rows: alsoRemote.map { [$0] } ?? [], onCancel: close
        ) {
            repository.dialog = nil
            repository.deleteTag(tag, alsoRemote: alsoRemote?.isOn ?? false)
        }
    }
}

private struct CherryPickTargetList: View {
    let repository: RepositoryModel
    let selection: DialogState<String>
    @State private var candidates = BodyMemo<[GitBranch], [GitBranch]>()

    private static func candidates(_ branches: [GitBranch]) -> [GitBranch] {
        branches.filter { !$0.isRemote }
            .sorted { ($0.isHead ? 0 : 1, $0.name) < ($1.isHead ? 0 : 1, $1.name) }
    }

    private static let listStyle = BranchChoiceList.Style(rowHeight: 28, horizontalPadding: UD.Space.sm, headSymbol: true)

    private func list(_ rows: [GitBranch]) -> BranchChoiceList {
        let selected = selection.value
        return BranchChoiceList(sections: [NativeListSection(rows: rows)], style: Self.listStyle,
                                selectedRef: selected.isEmpty ? nil : "refs/heads/\(selected)") { selection.value = $0.name }
    }

    var contentHeight: CGFloat { list(Self.candidates(repository.branches)).contentHeight }

    var body: some View {
        list(candidates(repository.branches) { Self.candidates(repository.branches) })
    }
}
