import Foundation
import Testing
import GitKit
@testable import uGit

/// App 层的纯逻辑测试。git 引擎本身的测试在 `Packages/GitKit`（`make test-gitkit`）。
@Suite("变更分区与 diff 目标")
struct RepositoryModelTests {
    @Test("diff 目标：未跟踪看整份内容，未暂存看工作区，已暂存看暂存区，冲突看工作区")
    func diffTarget() {
        let untracked = ChangeItem(section: .untracked, entry: GitStatusEntry(kind: .untracked, path: "new.txt", index: .untracked, worktree: .untracked))
        #expect(untracked.diffTarget == .untracked(path: "new.txt"))
        #expect(untracked.diffPaths.isEmpty)
        #expect(untracked.code == "?")

        let modified = GitStatusEntry(kind: .ordinary, path: "a.txt", index: .modified, worktree: .modified)
        #expect(ChangeItem(section: .unstaged, entry: modified).diffTarget == .workingTree)
        #expect(ChangeItem(section: .staged, entry: modified).diffTarget == .staged)

        let conflict = ChangeItem(section: .conflicted, entry: GitStatusEntry(kind: .unmerged(.bothModified), path: "c.txt", index: .updatedButUnmerged, worktree: .updatedButUnmerged))
        #expect(conflict.diffTarget == .workingTree)
        #expect(conflict.code == "U")
    }

    @Test("暂存区里的重命名：diff 同时带上原路径")
    func renamePaths() {
        let renamed = GitStatusEntry(kind: .renamed(similarity: 100), path: "new.txt", originalPath: "old.txt", index: .renamed, worktree: .unmodified)
        let item = ChangeItem(section: .staged, entry: renamed)
        #expect(item.diffPaths == ["old.txt", "new.txt"])
        #expect(item.diffTarget == .staged)
        #expect(item.code == "R")
    }

    @Test("分区：暂存后又改过的文件同时出现在已暂存与未暂存；忽略的不显示；分区内按路径排序")
    func sections() {
        let entries = [
            GitStatusEntry(kind: .ordinary, path: "z.txt", index: .modified, worktree: .modified),
            GitStatusEntry(kind: .ordinary, path: "a.txt", index: .unmodified, worktree: .deleted),
            GitStatusEntry(kind: .ordinary, path: "b.txt", index: .added, worktree: .unmodified),
            GitStatusEntry(kind: .untracked, path: "new.txt", index: .untracked, worktree: .untracked),
            GitStatusEntry(kind: .ignored, path: "build/", index: .ignored, worktree: .ignored),
            GitStatusEntry(kind: .unmerged(.bothModified), path: "c.txt", index: .updatedButUnmerged, worktree: .updatedButUnmerged),
        ]
        let sections = ChangesModel.sections(for: entries)
        #expect(sections.map(\.kind) == [.conflicted, .staged, .unstaged, .untracked])
        #expect(sections[1].items.map(\.path) == ["b.txt", "z.txt"])
        #expect(sections[2].items.map(\.path) == ["a.txt", "z.txt"])
        #expect(sections[2].items.map(\.code) == ["D", "M"])
        #expect(sections[3].items.map(\.path) == ["new.txt"])
    }

    @Test("错误文案按失败原因映射")
    func errorMessages() {
        let lock = GitCommandFailure(arguments: ["commit"], exitCode: 128, stderr: "fatal: Unable to create '/r/.git/index.lock': File exists.")
        #expect(GitErrorPresentation.message(for: GitError.commandFailed(lock)).contains("index.lock"))

        let generic = GitCommandFailure(arguments: ["x"], exitCode: 1, stderr: "  something odd \n")
        #expect(GitErrorPresentation.message(for: generic) == "something odd")

        let shim = GitCommandFailure(arguments: ["--version"], exitCode: 1, stderr: "xcrun: error: invalid active developer path (/Library/Developer/CommandLineTools)")
        #expect(GitErrorPresentation.message(for: shim).contains("xcode-select --install"))
    }

    @Test("分支多选：⌘ 增减、⇧ 从锚点连选、过滤与刷新后去掉不在的")
    func branchSelection() {
        let branches = ["a", "b", "c", "d"].map { GitBranch(refName: $0, name: $0, kind: .local, sha: "", isHead: false) }
        let page = BranchesModel()
        let root = URL(fileURLWithPath: "/nonexistent"), client = GitClient(runner: GitRunner())
        func click(_ index: Int, _ kind: ChangeClick) {
            page.click(branches[index], kind, visible: { branches.map(\.refName) }, repository: root, client: client, remoteNames: [])
        }
        click(1, .plain)
        #expect(page.selectedRef == "b")
        click(3, .toggle)
        #expect(page.selectedRefs == ["b", "d"] && page.selectedRef == nil && !page.isLoadingCommits)
        click(3, .toggle)
        #expect(page.selectedRef == "b")
        // 锚点是最后 ⌘ 点的那行；再次连选以同一个锚点重算。
        click(1, .extend)
        #expect(page.selectedRefs == ["b", "c", "d"])
        click(2, .extend)
        #expect(page.selectedRefs == ["c", "d"])
        click(0, .extend)
        page.limitMultiSelection(to: ["a", "b", "c"], repository: root, client: client, remoteNames: [])
        #expect(page.selectedRefs == ["a", "b", "c"])
        page.update(branches: [branches[0], branches[3]], repository: root, client: client, remoteNames: [])
        #expect(page.selectedRef == "a")
        // 单选不受过滤影响。
        page.limitMultiSelection(to: [], repository: root, client: client, remoteNames: [])
        #expect(page.selectedRef == "a")
        click(0, .toggle)
        #expect(page.selectedRefs.isEmpty)
        page.reset()
    }

    @Test("分支分区：当前 / 本地（按时间倒序）/ 远程，过滤不区分大小写")
    func branchSections() {
        func branch(_ name: String, _ kind: GitBranch.Kind = .local, head: Bool = false, date: Double = 0) -> GitBranch {
            GitBranch(refName: "refs/x/\(name)", name: name, kind: kind, sha: "", isHead: head, committerDate: Date(timeIntervalSince1970: date))
        }
        let branches = [
            branch("main", head: true, date: 5),
            branch("old", date: 1),
            branch("Feature/New", date: 9),
            branch("main", .remote("origin")),
            branch("dev", .remote("origin")),
        ]
        let sections = BranchesModel.sections(for: branches, filter: "")
        #expect(sections.map(\.kind) == [.current, .local, .remote])
        #expect(sections[1].branches.map(\.name) == ["Feature/New", "old"])
        #expect(sections[2].branches.map(\.displayName) == ["origin/dev", "origin/main"])

        let filtered = BranchesModel.sections(for: branches, filter: "FEAT")
        #expect(filtered.map(\.kind) == [.local])

        // 界面用的缓存版：结果与纯函数一致；分支或过滤词变了才重算。
        let page = BranchesModel()
        #expect(page.sections(branches: branches, filter: "") == sections)
        #expect(page.sections(branches: branches, filter: "FEAT") == filtered)
        let renamed = branches.dropLast() + [branch("release", .remote("origin"))]
        #expect(page.sections(branches: Array(renamed), filter: "") == BranchesModel.sections(for: Array(renamed), filter: ""))
    }
}
