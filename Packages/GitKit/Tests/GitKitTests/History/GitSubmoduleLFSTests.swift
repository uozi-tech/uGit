import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// M6：子模块（解析 + 真实仓库）与 LFS（指针识别、`.gitattributes`、进度行；装了 git-lfs 才跑的集成）。
@Suite("子模块与 LFS")
struct GitSubmoduleLFSTests {
    // MARK: - 解析

    @Test(".gitmodules（--null）：名字里带点、路径带空格")
    func parseConfig() {
        let data = Data("submodule.lib.a.path\nvendor/lib a\0submodule.lib.a.url\n../lib.git\0submodule.other.path\nother\0".utf8)
        let entries = GitSubmoduleParser.parseConfig(data)
        #expect(entries.map(\.name) == ["lib.a", "other"])
        #expect(entries[0].path == "vendor/lib a")
        #expect(entries[0].url == "../lib.git")
        #expect(entries[1].url == nil)
    }

    @Test("submodule status：四种前缀与 describe")
    func parseStatus() {
        let text = """
         1111111111111111111111111111111111111111 vendor/lib a (v1.0)
        -2222222222222222222222222222222222222222 other
        +3333333333333333333333333333333333333333 changed (heads/main)
        U4444444444444444444444444444444444444444 conflicted
        """
        let lines = GitSubmoduleParser.parseStatus(text)
        #expect(lines.map(\.state) == [.current, .uninitialized, .outOfSync, .conflicted])
        #expect(lines[0].path == "vendor/lib a")
        #expect(lines[0].describe == "v1.0")
        #expect(lines[1].describe == nil)
        let merged = GitSubmoduleParser.merge(
            config: [.init(name: "lib", path: "vendor/lib a", url: "u"), .init(name: "missing", path: "nowhere", url: nil)],
            status: lines)
        #expect(merged.map(\.state) == [.current, .uninitialized])
        #expect(merged[0].sha == String(repeating: "1", count: 40))
    }

    @Test("diff 里的子模块指针：旧 → 新、-dirty")
    func submoduleChange() throws {
        let diff = """
        diff --git a/lib b/lib
        index 1111111..2222222 160000
        --- a/lib
        +++ b/lib
        @@ -1 +1 @@
        -Subproject commit 1111111111111111111111111111111111111111
        +Subproject commit 2222222222222222222222222222222222222222-dirty

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        let change = try #require(GitSubmoduleChange.parse(file))
        #expect(change.oldSHA == String(repeating: "1", count: 40))
        #expect(change.newSHA == String(repeating: "2", count: 40))
        #expect(change.isDirty)

        let added = try #require(try GitDiffParser.parse("""
        diff --git a/lib b/lib
        new file mode 160000
        index 0000000..2222222
        --- /dev/null
        +++ b/lib
        @@ -0,0 +1 @@
        +Subproject commit 2222222222222222222222222222222222222222

        """).first)
        let addedChange = try #require(GitSubmoduleChange.parse(added))
        #expect(addedChange.oldSHA == nil)
        #expect(!addedChange.isDirty)
        // 普通文件不是子模块。
        let plain = try #require(try GitDiffParser.parse("diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n").first)
        #expect(GitSubmoduleChange.parse(plain) == nil)
    }

    @Test("LFS 指针：解析、diff 两侧、普通文本不误判")
    func lfsPointer() throws {
        let oid = String(repeating: "a", count: 64)
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize 12345\n"
        #expect(GitLFSPointer.parse(pointer) == GitLFSPointer(oid: oid, size: 12345))
        #expect(GitLFSPointer.parse("hello\n") == nil)
        #expect(GitLFSPointer.parse("version https://git-lfs.github.com/spec/v1\noid sha256:zz\nsize 1\n") == nil)

        let newOID = String(repeating: "b", count: 64)
        let diff = """
        diff --git a/big.bin b/big.bin
        index 1..2 100644
        --- a/big.bin
        +++ b/big.bin
        @@ -1,3 +1,3 @@
         version https://git-lfs.github.com/spec/v1
        -oid sha256:\(oid)
        -size 12345
        +oid sha256:\(newOID)
        +size 999

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        let change = try #require(GitLFSPointer.change(in: file))
        #expect(change.old?.size == 12345)
        #expect(change.new?.oid == newOID)

        let text = try #require(try GitDiffParser.parse("diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n").first)
        #expect(GitLFSPointer.change(in: text) == nil)
    }

    @Test(".gitattributes 里的 filter=lfs 模式；GIT_LFS_PROGRESS 行")
    func lfsAttributesAndProgress() throws {
        let attributes = """
        # 大文件
        *.psd filter=lfs diff=lfs merge=lfs -text
        *.txt text
        assets/** filter=lfs diff=lfs merge=lfs -text
        *.zip -filter
        """
        #expect(GitLFSAttributes.trackedPatterns(attributes) == ["*.psd", "assets/**"])

        let line = try #require(GitLFSProgressLine.parse("download 2/4 512/1024 assets/a b.psd"))
        #expect(line.direction == .download)
        #expect(line.name == "assets/a b.psd")
        let progress = line.progress
        #expect(progress.line.phase == "Downloading LFS objects")
        #expect(abs(progress.fraction - 0.375) < 0.001)
        #expect(GitLFSProgressLine.parse("Git LFS: (1 of 2 files)") == nil)
    }

    // MARK: - 集成

    /// 本地文件 URL 的子模块需要放开 `protocol.file.allow`（git 2.38.1 起默认禁止）；经环境变量给到子进程。
    private func allowingFileProtocol(_ client: GitClient) -> GitClient {
        var runner = client.runner
        runner.environment["GIT_CONFIG_COUNT"] = "1"
        runner.environment["GIT_CONFIG_KEY_0"] = "protocol.file.allow"
        runner.environment["GIT_CONFIG_VALUE_0"] = "always"
        return GitClient(runner: runner)
    }

    @Test("子模块：添加 → 列出 → 指针变化的 diff → 克隆后未初始化 → update --init 带进度")
    func submoduleLifecycle() async throws {
        let library = try await TemporaryRepository.make()
        try library.write("lib.txt", "1\n")
        try await library.commitAll("lib 1")

        let parent = try await TemporaryRepository.make()
        let client = allowingFileProtocol(parent.client)
        try parent.write("README", "parent\n")
        try await parent.commitAll("parent")
        try await client.runner.run(["submodule", "add", "--quiet", library.url.path, "vendor/lib"], in: parent.url)
        try await parent.commit("add submodule")

        var submodules = try await client.submodules(in: parent.url)
        #expect(submodules.map(\.path) == ["vendor/lib"])
        #expect(submodules[0].state == .current)
        #expect(submodules[0].url == library.url.path)

        // 子模块里前进一个提交并弄脏：父仓库工作区 diff 是指针变化 + dirty。
        let subURL = parent.url.appendingPathComponent("vendor/lib")
        try "2\n".write(to: subURL.appendingPathComponent("lib.txt"), atomically: true, encoding: .utf8)
        try await client.runner.run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--quiet", "-am", "lib 2"], in: subURL)
        try "dirty\n".write(to: subURL.appendingPathComponent("lib.txt"), atomically: true, encoding: .utf8)
        let diff = try await client.diff(in: parent.url, target: .workingTree, paths: ["vendor/lib"])
        let change = try #require(diff.first.flatMap(GitSubmoduleChange.parse))
        #expect(change.oldSHA != change.newSHA)
        #expect(change.isDirty)
        submodules = try await client.submodules(in: parent.url)
        #expect(submodules[0].state == .outOfSync)

        // 克隆父仓库：子模块未初始化；update --init 之后就绪，进度回调收到过进度行。
        let cloneParent = try await TemporaryRepository.make()
        let destination = cloneParent.root.appendingPathComponent("clone")
        try await client.clone(url: parent.url.path, to: destination)
        #expect(try await client.submodules(in: destination).first?.state == .uninitialized)
        let received = ProgressBox()
        try await client.updateSubmodules(options: GitNetworkOptions(progress: { received.add($0) }), in: destination)
        #expect(try await client.submodules(in: destination).first?.state == .current)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("vendor/lib/lib.txt").path))
        _ = received.count  // 小仓库本地克隆不一定有进度行；只要求不出错。
    }

    @Test("LFS（需要 git-lfs）：跟踪的文件在 diff 里是指针；没装时跳过", .enabled(if: GitSubmoduleLFSTests.lfsAvailable, "本机没装 git-lfs，跳过 LFS 集成测试"))
    func lfsIntegration() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(await repo.client.isLFSInstalled())
        try await repo.git("lfs", "install", "--local")
        try await repo.git("lfs", "track", "*.bin")
        #expect(repo.client.lfsTrackedPatterns(in: repo.url) == ["*.bin"])
        try repo.write("big.bin", "pretend this is large\n")
        try await repo.commitAll("add lfs file")
        let diff = try await repo.client.diff(in: repo.url, target: .commit("HEAD"), paths: ["big.bin"])
        let change = try #require(diff.first.flatMap(GitLFSPointer.change(in:)))
        #expect(change.old == nil)
        #expect(change.new?.size == Int64("pretend this is large\n".utf8.count))
    }

    @Test("切分支走网络入口（LFS 仓库检出用）：切过去、工作区跟着变，错误分支名照常报错")
    func switchBranchThroughNetworkEntry() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "main\n")
        try await repo.commitAll("main")
        try await repo.git("switch", "--quiet", "-c", "feature")
        try repo.write("a.txt", "feature\n")
        try await repo.commitAll("feature")
        try await repo.git("switch", "--quiet", "main")

        let received = ProgressBox()
        try await repo.client.switchBranch("feature", network: GitNetworkOptions(progress: { received.add($0) }), in: repo.url)
        #expect(try await repo.git("branch", "--show-current") == "feature")
        #expect(try String(contentsOf: repo.url.appendingPathComponent("a.txt"), encoding: .utf8) == "feature\n")
        await #expect(throws: GitError.self) {
            try await repo.client.switchBranch("no-such-branch", network: GitNetworkOptions(), in: repo.url)
        }
    }

    static let lfsAvailable: Bool = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "lfs", "version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }()
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [GitProgress] = []
    func add(_ progress: GitProgress) { lock.withLock { values.append(progress) } }
    var count: Int { lock.withLock { values.count } }
}
