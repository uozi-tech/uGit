import Foundation
import Testing
import GitKit
@testable import uGit

@Suite("M2 写操作的 App 层逻辑")
@MainActor
struct WriteFlowTests {
    private func entry(_ path: String, _ index: GitStatusCode, _ worktree: GitStatusCode) -> GitStatusEntry {
        GitStatusEntry(kind: .ordinary, path: path, index: index, worktree: worktree)
    }

    @Test("文件勾选框：全部暂存 / 部分暂存 / 未暂存")
    func stagingState() {
        #expect(ChangesModel.stagingState(of: entry("a", .modified, .unmodified)) == .on)
        #expect(ChangesModel.stagingState(of: entry("a", .modified, .modified)) == .part)
        #expect(ChangesModel.stagingState(of: entry("a", .unmodified, .modified)) == .off)
        #expect(ChangesModel.stagingState(of: GitStatusEntry(kind: .untracked, path: "n", index: .untracked, worktree: .untracked)) == .off)
    }

    @Test("整文件暂存后换了分区：选中跟着同一路径走，优先未暂存")
    func selectionFollowsPath() {
        let sections = ChangesModel.sections(for: [
            entry("a.txt", .modified, .unmodified),
            entry("b.txt", .modified, .modified),
        ])
        #expect(ChangesModel.item(forPath: "a.txt", in: sections)?.section == .staged)
        #expect(ChangesModel.item(forPath: "b.txt", in: sections)?.section == .unstaged)
        #expect(ChangesModel.item(forPath: "zzz", in: sections) == nil)
    }

    @Test("diff 选择 → 改动行：hunk 头选中整块，上下文行忽略；hunk 行范围")
    func layoutLineIDs() throws {
        let file = try #require(try GitDiffParser.parse("""
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,2 +1,2 @@
         a
        -b
        +B
        @@ -10,2 +10,3 @@
         x
        +y
         z

        """).first)
        let layout = DiffLayout(file: file)
        // 行：0 头，1 ' a'，2 '-b'，3 '+B'，4 头，5 ' x'，6 '+y'，7 ' z'
        #expect(layout.lineIDs(forRows: IndexSet([1, 3])) == [GitDiffLineID(hunk: 0, line: 2)])
        #expect(layout.lineIDs(forRows: IndexSet([4])) == [GitDiffLineID(hunk: 1, line: 1)])
        #expect(layout.lineIDs(forRows: IndexSet([0, 99])) == [GitDiffLineID(hunk: 0, line: 1), GitDiffLineID(hunk: 0, line: 2)])
        #expect(layout.rowRange(ofHunkAt: 5) == 4...7)
        #expect(layout.rowRange(ofHunkAt: 0) == 0...3)
        #expect(layout.copyText(rows: IndexSet([2, 3])) == "-b\n+B\n")

        let selection = DiffSelection()
        selection.set(IndexSet([6]), layoutID: layout.id)
        #expect(selection.lineIDs(in: layout) == [GitDiffLineID(hunk: 1, line: 1)])
        // 换了版式（重载后）旧选择作废。
        #expect(selection.lineIDs(in: DiffLayout(file: file)).isEmpty)
    }

    @Test("克隆：从 URL 推出文件夹名")
    func cloneFolderName() {
        #expect(CloneModel.suggestedFolderName(for: "git@github.com:uozi/uGit.git") == "uGit")
        #expect(CloneModel.suggestedFolderName(for: "https://git.example.com:3000/org/sub/repo") == "repo")
        #expect(CloneModel.suggestedFolderName(for: "/Users/me/src/local.git") == "local")
        #expect(CloneModel.suggestedFolderName(for: "  ") == "")
    }

    @Test("合并停下时编辑区填入 MERGE_MSG（去掉注释行），结束后清掉；不覆盖已有草稿")
    func mergeMessagePrefill() {
        let changes = ChangesModel()
        changes.operationStateDidChange(.merge(GitMergeInfo(head: "abc", message: "Merge branch 'feature' into main\n\n# Conflicts:\n#\ta.txt\n")))
        #expect(changes.draft.summary == "Merge branch 'feature' into main")
        #expect(changes.draft.body.isEmpty)
        changes.operationStateDidChange(nil)
        #expect(changes.draft.isEmpty)

        changes.draft.summary = "我自己写的"
        changes.operationStateDidChange(.merge(GitMergeInfo(head: "abc", message: "Merge x")))
        #expect(changes.draft.summary == "我自己写的")
        changes.operationStateDidChange(nil)
        #expect(changes.draft.summary == "我自己写的")
    }

    @Test("新增失败原因的中文提示")
    func errorMessages() {
        func message(_ stderr: String) -> String {
            GitErrorPresentation.message(for: GitCommandFailure(arguments: [], exitCode: 1, stderr: stderr))
        }
        #expect(message("error: The branch 'x' is not fully merged.").contains("强制删除"))
        #expect(message(" ! [rejected] main -> main (fetch first)").contains("先拉取"))
        #expect(message("nothing to commit, working tree clean") == "没有可提交的内容")
    }

    @Test("分支名本地预校验")
    func branchNames() {
        let existing = [GitBranch(refName: "refs/heads/main", name: "main", kind: .local, sha: "")]
        #expect(BranchNameValidation.message(for: "", existing: existing) == nil)
        #expect(BranchNameValidation.message(for: "feature/ok", existing: existing) == nil)
        #expect(BranchNameValidation.message(for: "main", existing: existing) != nil)
        #expect(BranchNameValidation.message(for: "has space", existing: existing) != nil)
        #expect(BranchNameValidation.message(for: "a..b", existing: existing) != nil)
        #expect(BranchNameValidation.message(for: "x.lock", existing: existing) != nil)
    }

    @Test("后台获取设置的默认值")
    func backgroundFetchDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "uGitTests-\(UUID().uuidString)"))
        #expect(BackgroundFetchSettings.isEnabled(defaults))
        #expect(BackgroundFetchSettings.interval(defaults) == .seconds(600))
        defaults.set(false, forKey: BackgroundFetchSettings.enabledKey)
        defaults.set(5, forKey: BackgroundFetchSettings.intervalKey)
        #expect(!BackgroundFetchSettings.isEnabled(defaults))
        #expect(BackgroundFetchSettings.interval(defaults) == .seconds(300))
    }
}
