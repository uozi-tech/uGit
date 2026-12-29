import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// M4：工作树、本地配置编辑、Git Graph 读取与单提交写操作（真实临时仓库）。
@Suite("GitClient 集成（M4：工作树 / 配置 / 图谱）")
struct GitClientM4IntegrationTests {
    // MARK: - 工作树

    @Test("工作树：新建（新分支 / 已有分支 / 分离）→ 列表 → 删除 → prune")
    func worktreeLifecycle() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        try await repo.createBranch("existing")

        let base = repo.root
        let newPath = base.appendingPathComponent("repo-feature").path
        let existingPath = base.appendingPathComponent("repo-existing").path
        let detachedPath = base.appendingPathComponent("repo-detached").path
        try await repo.client.addWorktree(path: newPath, branch: "feature/new", newBranch: true, in: repo.url)
        try await repo.client.addWorktree(path: existingPath, branch: "existing", newBranch: false, in: repo.url)
        try await repo.client.addWorktree(path: detachedPath, branch: nil, newBranch: false, startPoint: "HEAD", detach: true, in: repo.url)

        var list = try await repo.client.worktrees(in: repo.url)
        #expect(list.count == 4)
        #expect(list[0].isMain)
        #expect(URL(fileURLWithPath: list[0].path).resolvingSymlinksInPath() == repo.url.resolvingSymlinksInPath())
        let byPath = Dictionary(uniqueKeysWithValues: list.map { (URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path, $0) })
        #expect(byPath[URL(fileURLWithPath: newPath).resolvingSymlinksInPath().path]?.branchName == "feature/new")
        #expect(byPath[URL(fileURLWithPath: existingPath).resolvingSymlinksInPath().path]?.branchName == "existing")
        #expect(byPath[URL(fileURLWithPath: detachedPath).resolvingSymlinksInPath().path]?.isDetached == true)

        // 从 linked worktree 里也能列出同一份（主工作树仍是第一项）。
        let fromLinked = try await repo.client.worktrees(in: URL(fileURLWithPath: newPath))
        #expect(fromLinked.count == 4)
        #expect(fromLinked[0].isMain)

        // 已被占用的分支不能再检出。
        await #expect(throws: GitError.self) {
            try await repo.client.addWorktree(path: base.appendingPathComponent("dup").path, branch: "existing", newBranch: false, in: repo.url)
        }

        // 有未提交改动时普通删除失败，force 才删。
        try "dirty\n".write(toFile: newPath + "/a.txt", atomically: true, encoding: .utf8)
        await #expect(throws: GitError.self) {
            try await repo.client.removeWorktree(path: newPath, force: false, in: repo.url)
        }
        try await repo.client.removeWorktree(path: newPath, force: true, in: repo.url)
        #expect(!FileManager.default.fileExists(atPath: newPath))

        // 目录被删掉的工作树：prunable，prune 后消失。
        try FileManager.default.removeItem(atPath: detachedPath)
        list = try await repo.client.worktrees(in: repo.url)
        #expect(list.contains { $0.isPrunable && $0.path.hasSuffix("repo-detached") })
        try await repo.client.pruneWorktrees(in: repo.url)
        list = try await repo.client.worktrees(in: repo.url)
        #expect(list.count == 2)
        #expect(!list.contains { $0.path.hasSuffix("repo-detached") })
    }

    // MARK: - 本地配置

    @Test("工作树：锁定（带 / 不带原因）→ 解锁；移动目录；目录被手动挪走后 repair 重新接上")
    func worktreeLockMoveRepair() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        let base = repo.root
        let path = base.appendingPathComponent("repo-wt").path
        try await repo.client.addWorktree(path: path, branch: "wt", newBranch: true, in: repo.url)
        func linked() async throws -> GitWorktree? {
            try await repo.client.worktrees(in: repo.url).first { !$0.isMain }
        }

        try await repo.client.lockWorktree(path: path, reason: "  on usb  ", in: repo.url)
        #expect(try await linked()?.lockReason == "on usb")
        // 锁住的不能挪（不传 --force）。
        await #expect(throws: GitError.self) {
            try await repo.client.moveWorktree(path: path, to: base.appendingPathComponent("x").path, in: repo.url)
        }
        try await repo.client.unlockWorktree(path: path, in: repo.url)
        #expect(try await linked()?.isLocked == false)
        try await repo.client.lockWorktree(path: path, reason: "", in: repo.url)
        #expect(try await linked()?.lockReason == "")
        try await repo.client.unlockWorktree(path: path, in: repo.url)

        let moved = base.appendingPathComponent("repo-moved").path
        try await repo.client.moveWorktree(path: path, to: moved, in: repo.url)
        let afterMove = try #require(try await linked())
        #expect(URL(fileURLWithPath: afterMove.path).resolvingSymlinksInPath().lastPathComponent == "repo-moved")
        #expect(afterMove.branchName == "wt" && !afterMove.isPrunable)

        // 手动挪走：记录变成可清理；repair 给出新目录后接回来。
        let manual = base.appendingPathComponent("repo-manual").path
        try FileManager.default.moveItem(atPath: moved, toPath: manual)
        #expect(try await linked()?.isPrunable == true)
        try await repo.client.repairWorktrees(paths: [manual], in: repo.url)
        let repaired = try #require(try await linked())
        #expect(!repaired.isPrunable)
        #expect(URL(fileURLWithPath: repaired.path).resolvingSymlinksInPath().lastPathComponent == "repo-manual")
        try await repo.client.repairWorktrees(in: repo.url)
    }

    @Test("本地配置：linked worktree 取公共 git 目录里的 config")
    func linkedWorktreeConfigURL() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        let linked = repo.root.appendingPathComponent("linked").path
        try await repo.client.addWorktree(path: linked, branch: "wt", newBranch: true, in: repo.url)

        let main = try await repo.client.layout(of: repo.url)
        let layout = try await repo.client.layout(of: URL(fileURLWithPath: linked))
        #expect(layout.gitDirectory != layout.commonDirectory)
        #expect(GitClient.localConfigURL(for: layout) == GitClient.localConfigURL(for: main))
        #expect(FileManager.default.fileExists(atPath: GitClient.localConfigURL(for: layout).path))
    }

    @Test("本地配置：合法文本原子覆盖；校验失败不动原文件、不留临时文件")
    func saveValidatesBeforeOverwriting() async throws {
        let repo = try await TemporaryRepository.make()
        let layout = try await repo.client.layout(of: repo.url)
        let file = GitClient.localConfigURL(for: layout)
        let original = try repo.client.readConfigFile(file)
        let originalText = String(decoding: original, as: UTF8.self)
        #expect(originalText.contains("[user]"))

        // 坏配置：缺右括号。
        let broken = originalText + "\n[core\n\tfoo = bar\n"
        await #expect(throws: GitConfigSaveError.self) {
            try await repo.client.saveConfigFile(broken, to: file, expecting: original)
        }
        do {
            try await repo.client.saveConfigFile(broken, to: file, expecting: original)
        } catch GitConfigSaveError.invalid(let message) {
            #expect(message.contains("config"))
            #expect(!message.contains(".tmp"), "报错里不应出现临时文件路径：\(message)")
        }
        #expect(try repo.client.readConfigFile(file) == original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0.hasPrefix("config.ugit-") }
        #expect(leftovers.isEmpty)

        // 合法修改：写入成功，git 读得到；权限保持。
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        let updated = originalText + "[ugit]\n\tflag = on\n"
        try await repo.client.saveConfigFile(updated, to: file, expecting: original)
        #expect(try await repo.git("config", "--get", "ugit.flag") == "on")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == permissions)
    }

    @Test("本地配置：打开后被外部改过就不覆盖")
    func saveRefusesExternalModification() async throws {
        let repo = try await TemporaryRepository.make()
        let layout = try await repo.client.layout(of: repo.url)
        let file = GitClient.localConfigURL(for: layout)
        let snapshot = try repo.client.readConfigFile(file)
        try await repo.git("config", "other.key", "external")
        let afterExternal = try repo.client.readConfigFile(file)

        await #expect(throws: GitConfigSaveError.modifiedExternally) {
            try await repo.client.saveConfigFile(String(decoding: snapshot, as: UTF8.self) + "[a]\n\tb = c\n", to: file, expecting: snapshot)
        }
        #expect(try repo.client.readConfigFile(file) == afterExternal)
    }

    @Test("表单修改：由 git 改写文本（set / unset / 节改名 / 删节），解析得回")
    func editConfigText() async throws {
        let repo = try await TemporaryRepository.make()
        let directory = try await repo.client.layout(of: repo.url).commonDirectory
        var text = "[user]\n\tname = Old\n[remote \"origin\"]\n\turl = https://h/o.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
        text = try await repo.client.editConfig(text, edits: [
            .set(key: "user.name", value: "New \"Name\""),
            .set(key: "user.email", value: "n@example.com"),
            .unset(key: "missing.key"),
            .renameSection(from: "remote.origin", to: "remote.upstream"),
            .set(key: "remote.fork.url", value: "git@h:f.git"),
        ], near: directory)
        var entries = try await repo.client.parseConfig(text, near: directory)
        var values = Dictionary(entries.map { ($0.key, $0.value ?? "") }, uniquingKeysWith: { $1 })
        #expect(values["user.name"] == "New \"Name\"")
        #expect(values["user.email"] == "n@example.com")
        #expect(values["remote.upstream.url"] == "https://h/o.git")
        #expect(values["remote.origin.url"] == nil)
        #expect(values["remote.fork.url"] == "git@h:f.git")

        text = try await repo.client.editConfig(text, edits: [.removeSection("remote.fork"), .removeSection("remote.nothing"), .unset(key: "user.email")], near: directory)
        entries = try await repo.client.parseConfig(text, near: directory)
        values = Dictionary(entries.map { ($0.key, $0.value ?? "") }, uniquingKeysWith: { $1 })
        #expect(values["remote.fork.url"] == nil)
        #expect(values["user.email"] == nil)
        #expect(values["user.name"] == "New \"Name\"")

        await #expect(throws: GitConfigSaveError.self) {
            _ = try await repo.client.parseConfig("[broken\n", near: directory)
        }
    }

    // MARK: - 图谱

    @Test("graphLog：--all 含所有分支、topo 序、分批；不含 stash；按分支只给祖先")
    func graphLog() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        let root = try await repo.commitAll("root")
        try await repo.createBranch("side", checkout: true)
        try repo.write("b.txt", "1\n")
        let side = try await repo.commitAll("side 1")
        try await repo.checkout("main")
        try repo.write("a.txt", "2\n")
        let main2 = try await repo.commitAll("main 2")
        try repo.write("a.txt", "3\n")
        try await repo.git("stash", "push", "--quiet", "-m", "wip")

        let all = try await repo.client.graphLog(in: repo.url)
        #expect(Set(all.map(\.sha)) == [root, side, main2])
        #expect(all.last?.sha == root)
        #expect(!all.contains { $0.subject.contains("wip") || $0.subject.hasPrefix("index on") })

        let firstBatch = try await repo.client.graphLog(in: repo.url, limit: 2)
        let secondBatch = try await repo.client.graphLog(in: repo.url, limit: 2, skip: 2)
        #expect(firstBatch.count == 2 && secondBatch.count == 1)
        #expect((firstBatch + secondBatch).map(\.sha) == all.map(\.sha))

        let onlySide = try await repo.client.graphLog(in: repo.url, revisions: ["refs/heads/side"])
        #expect(onlySide.map(\.sha) == [side, root])

        // 多个修订（sha 与引用名混用）：两者的祖先之并，别的分支不进来。
        try await repo.createBranch("other", checkout: true)
        try repo.write("c.txt", "1\n")
        let other = try await repo.commitAll("other 1")
        try await repo.checkout("main")
        let two = try await repo.client.graphLog(in: repo.url, revisions: [side, "refs/heads/main"])
        #expect(Set(two.map(\.sha)) == [root, side, main2])
        #expect(!two.contains { $0.sha == other })

        let empty = try await TemporaryRepository.make()
        #expect(try await empty.client.graphLog(in: empty.url).isEmpty)
    }

    @Test("graphLog --all 含其他工作树的 HEAD：分离工作树上只有它的 HEAD 指向的提交也在图里")
    func graphLogIncludesWorktreeHeads() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        let root = try await repo.commitAll("root")
        let linked = repo.url.deletingLastPathComponent().appendingPathComponent("\(repo.url.lastPathComponent)-wt")
        defer { try? FileManager.default.removeItem(at: linked) }
        try await repo.git("worktree", "add", "--quiet", "--detach", linked.path, root)
        try "2\n".write(to: linked.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.git("-C", linked.path, "commit", "--quiet", "-am", "only in worktree")
        let all = try await repo.client.graphLog(in: repo.url)
        #expect(all.contains { $0.subject == "only in worktree" })
    }

    @Test("revert / cherry-pick / tag：新提交与 tag 落地；冲突时返回 .conflicts")
    func commitOperations() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        try repo.write("a.txt", "2\n")
        let two = try await repo.commitAll("two")

        #expect(try await repo.client.revert(two, in: repo.url) == .completed)
        #expect(try repo.read("a.txt") == "1\n")
        #expect(try await repo.git("log", "-1", "--format=%s").hasPrefix("Revert \"two\""))

        try await repo.createBranch("other", checkout: true)
        try repo.write("c.txt", "c\n")
        let other = try await repo.commitAll("other change")
        try await repo.checkout("main")
        #expect(try await repo.client.cherryPick(other, in: repo.url) == .completed)
        #expect(try repo.read("c.txt") == "c\n")

        try await repo.client.createTag("v1", at: two, in: repo.url)
        try await repo.client.createTag("v2", at: other, message: "release two", in: repo.url)
        #expect(try await repo.git("rev-parse", "v1^{commit}") == two)
        #expect(try await repo.git("cat-file", "-t", "v2") == "tag")
        #expect(await repo.client.isValidTagName("v3", in: repo.url))
        #expect(await !repo.client.isValidTagName("bad..name", in: repo.url))
        #expect(await !repo.client.isValidTagName("-x", in: repo.url))

        // 冲突：在 main 上改 c.txt，再拣选一个改同一行的提交。
        try await repo.checkout("other")
        try repo.write("c.txt", "theirs\n")
        let theirs = try await repo.commitAll("theirs")
        try await repo.checkout("main")
        try repo.write("c.txt", "ours\n")
        try await repo.commitAll("ours")
        let outcome = try await repo.client.cherryPick(theirs, in: repo.url)
        #expect(outcome == .conflicts(["c.txt"]))
    }
}
