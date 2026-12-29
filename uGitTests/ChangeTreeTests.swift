import Foundation
import Testing
import GitKit
@testable import uGit

/// 更改列表的目录树：排序、单子目录链压缩、折叠展开、目录勾选三态，以及 `ChangesModel` 上的树形选择
/// （←/→、回车、折叠后的选中、选目录、刷新后跟随）。纯逻辑，不跑 git。
@Suite("更改列表：目录树")
struct ChangeTreeTests {
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-tree-\(UUID().uuidString)")
    private static let client = GitClient()

    static func untracked(_ path: String) -> GitStatusEntry {
        GitStatusEntry(kind: .untracked, path: path, index: .untracked, worktree: .untracked)
    }

    static func modified(_ path: String, staged: Bool = false, partly: Bool = false) -> GitStatusEntry {
        GitStatusEntry(kind: .ordinary, path: path, index: staged || partly ? .modified : .unmodified,
                       worktree: staged && !partly ? .unmodified : .modified)
    }

    static func items(_ paths: [String], section: ChangeSection = .untracked) -> [ChangeItem] {
        ChangeTree.treeOrder(paths.map { ChangeItem(section: section, entry: untracked($0)) })
    }

    /// 行的简写：目录 `▸name@depth`（折叠）/ `▾name@depth`，文件 `path@depth`。
    static func describe(_ rows: [ChangeTreeRow]) -> [String] {
        rows.map { row in
            switch row {
            case .folder(let folder, let collapsed): "\(collapsed ? "▸" : "▾")\(folder.name)@\(folder.depth)"
            case .file(let item, let depth): "\(item.path)@\(depth)"
            }
        }
    }

    static let screenshotPaths = [
        "Packages/HostingKit/Sources/HostingKit/Clients/GiteaClient.swift",
        "docs/ui-catalog.md",
        "Packages/GitKit/Sources/GitKit/Operations/GitOperationState.swift",
        "Packages/GitKit/Package.swift",
        "README.md",
        "Packages/HostingKit/Sources/HostingKit/HostingAccount.swift",
    ]

    // MARK: 纯值

    @Test("排序：同一层目录在前、文件在后，再按名字（自然序）")
    func treeOrder() {
        let paths = Self.items(["b.txt", "a/z.txt", "file10.txt", "file2.txt", "A.md", "a/b/c.txt", "c/x"]).map(\.path)
        #expect(paths == ["a/b/c.txt", "a/z.txt", "c/x", "A.md", "b.txt", "file2.txt", "file10.txt"])
    }

    @Test("单子目录链压成一行；目录有文件或多个子目录时链断开")
    func compressesSingleChildChains() {
        let tree = ChangeTree(section: .untracked, items: Self.items(Self.screenshotPaths))
        #expect(Self.describe(tree.rows(collapsed: [])) == [
            "▾docs@0",
            "docs/ui-catalog.md@1",
            "▾Packages@0",
            "▾GitKit@1",
            "▾Sources/GitKit/Operations@2",
            "Packages/GitKit/Sources/GitKit/Operations/GitOperationState.swift@3",
            "Packages/GitKit/Package.swift@2",
            "▾HostingKit/Sources/HostingKit@1",
            "▾Clients@2",
            "Packages/HostingKit/Sources/HostingKit/Clients/GiteaClient.swift@3",
            "Packages/HostingKit/Sources/HostingKit/HostingAccount.swift@2",
            "README.md@0",
        ])
        #expect(tree.hasFolders)
        // 压缩链用最深一层的路径当身份。
        let chain = tree.folder(id: ChangeTree.folderID(section: .untracked, path: "Packages/HostingKit/Sources/HostingKit"))
        #expect(chain?.name == "HostingKit/Sources/HostingKit")
        #expect(chain?.fileCount == 2)
        #expect(chain?.parentID == ChangeTree.folderID(section: .untracked, path: "Packages"))
        // 整条链只有一个文件：一路压到文件所在目录。
        let lone = ChangeTree(section: .untracked, items: Self.items(["a/b/c/d.txt"]))
        #expect(Self.describe(lone.rows(collapsed: [])) == ["▾a/b/c@0", "a/b/c/d.txt@1"])
    }

    @Test("根目录下只有文件：没有目录行，行序不变")
    func flatSection() {
        let tree = ChangeTree(section: .untracked, items: Self.items(["b.txt", "a.txt"]))
        #expect(!tree.hasFolders)
        #expect(Self.describe(tree.rows(collapsed: [])) == ["a.txt@0", "b.txt@0"])
    }

    @Test("折叠：目录只出自己那一行，子树整段跳过；祖先按由近到远")
    func collapse() {
        let tree = ChangeTree(section: .untracked, items: Self.items(Self.screenshotPaths))
        let packages = ChangeTree.folderID(section: .untracked, path: "Packages")
        let gitKit = ChangeTree.folderID(section: .untracked, path: "Packages/GitKit")
        #expect(Self.describe(tree.rows(collapsed: [packages])) == ["▾docs@0", "docs/ui-catalog.md@1", "▸Packages@0", "README.md@0"])
        let rows = Self.describe(tree.rows(collapsed: [gitKit]))
        #expect(rows.contains("▸GitKit@1") && !rows.contains { $0.contains("GitOperationState") })
        #expect(rows.contains("Packages/HostingKit/Sources/HostingKit/HostingAccount.swift@2"))

        let file = "\(ChangeSection.untracked.rawValue):Packages/GitKit/Sources/GitKit/Operations/GitOperationState.swift"
        #expect(tree.ancestors(of: file) == [
            ChangeTree.folderID(section: .untracked, path: "Packages/GitKit/Sources/GitKit/Operations"), gitKit, packages,
        ])
        #expect(tree.ancestors(of: "\(ChangeSection.untracked.rawValue):README.md").isEmpty)
    }

    @Test("目录的文件区间与勾选三态：全部暂存 / 全部未暂存 / 其余算部分")
    func folderStaging() throws {
        let entries = [
            Self.modified("src/a.swift", staged: true),
            Self.modified("src/b.swift", staged: true),
            Self.modified("lib/c.swift"),
            Self.modified("lib/d.swift", partly: true),
            Self.modified("doc/e.md"),
        ]
        let staged = ChangeTree(section: .staged, items: ChangeTree.treeOrder(entries.prefix(2).map { ChangeItem(section: .staged, entry: $0) }))
        let src = try #require(staged.folder(id: ChangeTree.folderID(section: .staged, path: "src")))
        #expect(src.staging == .on)
        #expect(staged.files(in: src).map(\.path) == ["src/a.swift", "src/b.swift"])

        let unstaged = ChangeTree(section: .unstaged, items: ChangeTree.treeOrder(entries.dropFirst(2).map { ChangeItem(section: .unstaged, entry: $0) }))
        #expect(unstaged.folder(id: ChangeTree.folderID(section: .unstaged, path: "lib"))?.staging == .part)
        #expect(unstaged.folder(id: ChangeTree.folderID(section: .unstaged, path: "doc"))?.staging == .off)
    }

    @Test("建树线性：2 万个文件的分区建树 + 展开不比 2 千个的 10 倍贵太多")
    func linearBuild() {
        func paths(_ count: Int) -> [ChangeItem] {
            Self.items((0..<count).map { String(format: "src/module-%05d/file-%05d.swift", $0 / 100, $0) })
        }
        let small = paths(2_000), large = paths(20_000)
        // 取 3 次里最快的一次（与其他套件并行跑，单次会被抢）；10 倍文件、线性约 10 倍，平方级会到 100。
        func time(_ items: [ChangeItem]) -> Double {
            (0..<3).map { _ in
                let start = Date()
                _ = ChangeTree(section: .untracked, items: items).rows(collapsed: [])
                return Date().timeIntervalSince(start)
            }.min() ?? 0
        }
        _ = time(small)
        let ratio = time(large) / max(time(small), 0.0001)
        #expect(ratio < 40, "建树 20000 / 2000 耗时比 \(ratio)")
        #expect(ChangeTree(section: .untracked, items: large).rows(collapsed: []).count == 20_000 + 200 + 1)
    }

    // MARK: ChangesModel

    static func makeModel(_ paths: [String] = screenshotPaths) -> ChangesModel {
        let model = ChangesModel()
        model.update(entries: paths.map(untracked), repository: root, client: client)
        return model
    }

    static func rowID(_ path: String) -> String { "\(ChangeSection.untracked.rawValue):\(path)" }
    static func folderID(_ path: String) -> String { ChangeTree.folderID(section: .untracked, path: path) }

    static func move(_ model: ChangesModel, _ offset: Int, extend: Bool = false) {
        model.moveSelection(by: offset, extend: extend, repository: root, client: client)
    }

    static func horizontal(_ model: ChangesModel, left: Bool) -> Bool {
        model.moveHorizontally(left: left, repository: root, client: client)
    }

    @Test("↑↓ 走过目录行；选中目录时 diff 区没有单文件、批量操作作用于它下面的全部文件")
    func keyboardVisitsFolders() {
        let model = Self.makeModel()
        Self.move(model, 1)
        #expect(model.selectedIDs == [Self.folderID("docs")])
        #expect(model.selectedItem == nil)
        #expect(model.selectedFolder?.path == "docs")
        #expect(model.selectedItems.map(\.path) == ["docs/ui-catalog.md"])
        Self.move(model, 1)
        #expect(model.selectedItem?.path == "docs/ui-catalog.md")
        Self.move(model, 1)
        #expect(model.selectedFolder?.path == "Packages")
        #expect(model.selectedItems.count == 4)
        #expect(model.keyboardScrollTarget?.id == Self.folderID("Packages"), "移到目录行也滚动跟随")
    }

    @Test("⇧↓ 只在文件行之间走，连选里没有目录")
    func extendSkipsFolders() throws {
        let model = Self.makeModel()
        let doc = try #require(model.sections.first?.items.first { $0.path == "docs/ui-catalog.md" })
        model.click(doc, .plain, repository: Self.root, client: Self.client)
        Self.move(model, 1, extend: true)
        Self.move(model, 1, extend: true)
        #expect(model.selectedItems.map(\.path) == [
            "docs/ui-catalog.md",
            "Packages/GitKit/Sources/GitKit/Operations/GitOperationState.swift",
            "Packages/GitKit/Package.swift",
        ])
        #expect(!model.selectedIDs.contains { ChangeTree.isFolderID($0) })
    }

    @Test("← 折叠 / 跳到所在目录，→ 展开 / 跳到第一个子行；回车折叠展开")
    func horizontalKeys() throws {
        let model = Self.makeModel()
        let state = try #require(model.sections.first?.items.first { $0.path.hasSuffix("GitOperationState.swift") })
        model.click(state, .plain, repository: Self.root, client: Self.client)
        #expect(!Self.horizontal(model, left: false), "文件行上 → 不处理")

        #expect(Self.horizontal(model, left: true))
        #expect(model.selectedIDs == [Self.folderID("Packages/GitKit/Sources/GitKit/Operations")])
        #expect(Self.horizontal(model, left: true))
        #expect(model.isCollapsed(Self.folderID("Packages/GitKit/Sources/GitKit/Operations")))
        #expect(Self.horizontal(model, left: true))
        #expect(model.selectedIDs == [Self.folderID("Packages/GitKit")], "已折叠的目录上 ← 跳到上级")

        #expect(Self.horizontal(model, left: true))
        #expect(model.isCollapsed(Self.folderID("Packages/GitKit")))
        #expect(Self.horizontal(model, left: false))
        #expect(!model.isCollapsed(Self.folderID("Packages/GitKit")))
        #expect(Self.horizontal(model, left: false))
        #expect(model.selectedIDs == [Self.folderID("Packages/GitKit/Sources/GitKit/Operations")], "已展开的目录上 → 到第一个子行")

        #expect(model.toggleCursorFolder())
        #expect(!model.isCollapsed(Self.folderID("Packages/GitKit/Sources/GitKit/Operations")))
        Self.move(model, 1)
        #expect(!model.toggleCursorFolder(), "文件行上回车不处理")
    }

    @Test("折叠含选中文件的目录：选中落到这个目录；⌘A 不选折叠里的文件")
    func collapseMovesSelection() throws {
        let model = Self.makeModel()
        let account = try #require(model.sections.first?.items.first { $0.path.hasSuffix("HostingAccount.swift") })
        let readme = try #require(model.sections.first?.items.first { $0.path == "README.md" })
        model.click(account, .plain, repository: Self.root, client: Self.client)
        model.click(readme, .toggle, repository: Self.root, client: Self.client)
        model.setFolder(Self.folderID("Packages"), collapsed: true)
        #expect(model.selectedItems.map(\.path) == ["README.md"], "看不见的选中行移出选中")

        model.click(readme, .plain, repository: Self.root, client: Self.client)
        model.setFolder(Self.folderID("Packages"), collapsed: false)
        model.click(account, .plain, repository: Self.root, client: Self.client)
        model.setFolder(Self.folderID("Packages/HostingKit/Sources/HostingKit"), collapsed: true)
        #expect(model.selectedIDs == [Self.folderID("Packages/HostingKit/Sources/HostingKit")], "全都看不见了：选中折起来的目录")

        model.selectAll(repository: Self.root, client: Self.client)
        #expect(model.selectedItems.map(\.path) == [
            "docs/ui-catalog.md",
            "Packages/GitKit/Sources/GitKit/Operations/GitOperationState.swift",
            "Packages/GitKit/Package.swift",
            "README.md",
        ])

        // 一次折叠全部：选中落到各自最近的可见目录。
        model.click(readme, .plain, repository: Self.root, client: Self.client)
        model.setAllFolders(collapsed: false)
        model.click(account, .plain, repository: Self.root, client: Self.client)
        model.setAllFolders(collapsed: true)
        #expect(model.selectedIDs == [Self.folderID("Packages")])
        #expect(model.treeRows.count == 3, "docs、Packages、README.md")
    }

    @Test("点目录行：选中并折叠 / 展开；⌘ 点文件时目录不留在多选里")
    func clickFolder() throws {
        let model = Self.makeModel()
        let docs = try #require(model.folder(id: Self.folderID("docs")))
        model.clickFolder(docs, repository: Self.root, client: Self.client)
        #expect(model.selectedFolder?.id == docs.id)
        #expect(model.isCollapsed(docs.id))
        model.clickFolder(docs, repository: Self.root, client: Self.client)
        #expect(!model.isCollapsed(docs.id))

        let readme = try #require(model.sections.first?.items.first { $0.path == "README.md" })
        model.click(readme, .toggle, repository: Self.root, client: Self.client)
        #expect(model.selectedIDs == [readme.id])
    }

    @Test("刷新：选中的目录整个暂存后跟到已暂存的同名目录；选中跟进折叠目录时自动展开")
    func refreshFollowsFolder() throws {
        let model = ChangesModel()
        let entries = [Self.untracked("lib/a.swift"), Self.untracked("lib/b.swift"), Self.untracked("z.txt")]
        model.update(entries: entries, repository: Self.root, client: Self.client)
        let lib = try #require(model.folder(id: Self.folderID("lib")))
        model.clickFolder(lib, repository: Self.root, client: Self.client)
        model.toggleFolder(lib.id)  // 点一下会折叠，这里再展开
        let stagedLib = ChangeTree.folderID(section: .staged, path: "lib")
        var staged = [
            GitStatusEntry(kind: .ordinary, path: "lib/a.swift", index: .added, worktree: .unmodified),
            GitStatusEntry(kind: .ordinary, path: "lib/b.swift", index: .added, worktree: .unmodified),
            Self.untracked("z.txt"),
        ]
        model.update(entries: staged, repository: Self.root, client: Self.client)
        #expect(model.selectedIDs == [stagedLib])
        #expect(model.selectedItems.map(\.section) == [.staged, .staged])

        // 已暂存的 lib 折叠着，未跟踪的 lib/c.swift 被暂存：选中跟着它，自动展开。
        model.setFolder(stagedLib, collapsed: true)
        staged.append(Self.untracked("lib/c.swift"))
        model.update(entries: staged, repository: Self.root, client: Self.client)
        let c = try #require(model.sections.first { $0.kind == .untracked }?.items.first { $0.path == "lib/c.swift" })
        model.click(c, .plain, repository: Self.root, client: Self.client)
        staged.removeLast()
        staged.append(GitStatusEntry(kind: .ordinary, path: "lib/c.swift", index: .added, worktree: .unmodified))
        model.update(entries: staged, repository: Self.root, client: Self.client)
        #expect(model.selectedItem?.id == "\(ChangeSection.staged.rawValue):lib/c.swift")
        #expect(!model.isCollapsed(stagedLib), "选中的行落进折叠的目录：展开它")
    }

    @Test("同样的 status 刷新不重建行；过滤时按过滤后的分区建树")
    func rowsStableAndFiltered() {
        let model = Self.makeModel()
        let before = model.treeRows
        model.update(entries: Self.screenshotPaths.map(Self.untracked), repository: Self.root, client: Self.client)
        #expect(model.treeRows == before)
        model.filterText = "Gitea"
        #expect(Self.describe(model.treeRows) == [
            "▾Packages/HostingKit/Sources/HostingKit/Clients@0",
            "Packages/HostingKit/Sources/HostingKit/Clients/GiteaClient.swift@1",
        ])
        model.clearFilter()
        #expect(model.treeRows == before)
    }
}
