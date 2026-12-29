import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

private func regions(_ text: String) -> Int? {
    GitConflictMarkers.count(in: Data(text.utf8))
}

@Suite("冲突标记计数")
struct GitConflictMarkersTests {
    @Test("没有标记：0")
    func noMarkers() {
        #expect(regions("") == 0)
        #expect(regions("hello\nworld\n") == 0)
    }

    @Test("一处、两处标准冲突")
    func standardRegions() {
        let one = """
        a
        <<<<<<< HEAD
        ours
        =======
        theirs
        >>>>>>> feature
        b

        """
        #expect(regions(one) == 1)
        #expect(regions(one + one) == 2)
    }

    @Test("CRLF 换行、无结尾换行")
    func crlf() {
        #expect(regions("x\r\n<<<<<<< HEAD\r\nours\r\n=======\r\ntheirs\r\n>>>>>>> b\r\n") == 1)
        #expect(regions("<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> b") == 1)
        // 分隔行带 \r 也算整行恰好。
        #expect(regions("<<<<<<<\r\n=======\r\n>>>>>>>\r\n") == 1)
    }

    @Test("diff3 / zdiff3：带共同祖先段")
    func diff3() {
        let text = """
        <<<<<<< HEAD
        ours
        ||||||| merged common ancestors
        base
        =======
        theirs
        >>>>>>> feature

        """
        #expect(regions(text) == 1)
        #expect(regions(text + "middle\n" + text) == 2)
    }

    @Test("没收尾的区域、孤立的结束标记都算；嵌套按开头数")
    func incompleteAndNested() {
        // 只删了结尾标记。
        #expect(regions("<<<<<<< HEAD\nours\n=======\ntheirs\n") == 1)
        // 只剩开头标记。
        #expect(regions("<<<<<<< HEAD\nours\n") == 1)
        // 只剩结尾标记。
        #expect(regions("ours\ntheirs\n>>>>>>> feature\n") == 1)
        // 嵌套：外层没收尾就又开始一处。
        let nested = """
        <<<<<<< HEAD
        a
        <<<<<<< inner
        b
        =======
        c
        >>>>>>> x
        =======
        d
        >>>>>>> y

        """
        #expect(regions(nested) == 3)
    }

    @Test("普通文件里像标记的行不算")
    func lookalikes() {
        let text = """
        Title
        =======

        ======= trailing text
        ========
        <<<<<<
        <<<<<<<<
        <<<<<<<x
          <<<<<<< indented
        |||||||
        >>>>>>>>
        >>>>>>>tight

        """
        #expect(regions(text) == 0)
    }

    @Test("NUL 字节：二进制")
    func binary() {
        var data = Data("<<<<<<< HEAD\n".utf8)
        data.append(0)
        #expect(GitConflictMarkers.count(in: data) == nil)
        // 8000 字节之后的 NUL 不算（同 git）。
        var late = Data(repeating: UInt8(ascii: "a"), count: 9000)
        late.append(0)
        #expect(GitConflictMarkers.count(in: late) == 0)
    }

    @Test("读文件：区域、二进制、超限、读不到")
    func scanFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitConflictMarkers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let text = directory.appendingPathComponent("a.txt")
        try Data("<<<<<<< HEAD\na\n=======\nb\n>>>>>>> x\n".utf8).write(to: text)
        #expect(GitConflictMarkers.scan(fileAt: text) == .regions(1))
        #expect(GitConflictMarkers.scan(fileAt: text, sizeLimit: 8) == .tooLarge)

        let binary = directory.appendingPathComponent("b.bin")
        try Data([0x89, 0x50, 0x00, 0x01]).write(to: binary)
        #expect(GitConflictMarkers.scan(fileAt: binary) == .binary)

        #expect(GitConflictMarkers.scan(fileAt: directory.appendingPathComponent("missing")) == .unreadable)
        #expect(GitConflictMarkers.scan(fileAt: directory) == .unreadable)
    }

    @Test("真实合并冲突的工作区文件：解决前 2 处，删掉标记后 0")
    func realMerge() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("c.txt", "1\nbase\n2\n3\n4\n5\n6\nbase\n7\n")
        try await repo.commitAll("base")
        try await repo.createBranch("feature", checkout: true)
        try repo.write("c.txt", "1\ntheirs\n2\n3\n4\n5\n6\ntheirs\n7\n")
        try await repo.commitAll("theirs")
        try await repo.checkout("main")
        try repo.write("c.txt", "1\nours\n2\n3\n4\n5\n6\nours\n7\n")
        try await repo.commitAll("ours")
        _ = try? await repo.runner.run(
            ["-c", "merge.conflictStyle=diff3", "merge", "--no-edit", "feature"],
            in: repo.url,
            options: GitRunOptions(acceptedExitCodes: [0, 1])
        )

        let status = try await repo.client.status(in: repo.url)
        let entry = try #require(status.entries.first { $0.path == "c.txt" })
        guard case .unmerged(let kind) = entry.kind else {
            Issue.record("expected unmerged entry")
            return
        }
        #expect(kind.writesConflictMarkers)
        let url = repo.url.appendingPathComponent("c.txt")
        #expect(GitConflictMarkers.scan(fileAt: url) == .regions(2))
        try repo.write("c.txt", "1\nours\n2\n3\n4\n5\n6\ntheirs\n7\n")
        #expect(GitConflictMarkers.scan(fileAt: url) == .regions(0))
    }

    @Test("只有一边能写标记的冲突类型")
    func kinds() {
        #expect(GitConflictKind.bothModified.writesConflictMarkers)
        #expect(GitConflictKind.bothAdded.writesConflictMarkers)
        for kind in [GitConflictKind.deletedByUs, .deletedByThem, .addedByUs, .addedByThem, .bothDeleted] {
            #expect(!kind.writesConflictMarkers)
        }
    }
}
