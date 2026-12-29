import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// M6 diff：忽略空白的参数、按版本读文件字节（图片 diff / 展开上下文用）。
@Suite("GitClient 集成：diff 选项与文件内容")
struct GitClientDiffOptionsIntegrationTests {
    @Test("忽略空白：-w 下只改缩进的行不算改动，-b 下行尾空白不算、整段新加空白算")
    func ignoreWhitespace() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.swift", "func a() {\nreturn 1\n}\nlet x = 1\n")
        try await repo.commitAll("init")
        try repo.write("a.swift", "func a() {\n    return 1\n}\nlet x = 1   \n")

        let plain = try await repo.client.diff(in: repo.url, target: .workingTree)
        #expect(plain.first?.hunks.flatMap(\.lines).filter { $0.kind != .context }.count == 4)

        // -w：缩进、行尾空白都被忽略，没有任何改动。
        let all = try await repo.client.diff(in: repo.url, target: .workingTree, whitespace: .ignoreAll)
        #expect(all.allSatisfy { $0.hunks.isEmpty })

        // -b：行尾空白被忽略；「return 1」前从无到有的缩进仍算改动。
        let change = try await repo.client.diff(in: repo.url, target: .workingTree, whitespace: .ignoreChange)
        let changed = change.first?.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text)
        #expect(changed == ["return 1", "    return 1"])
    }

    @Test("参数：空白模式映射到 git 的长参数")
    func whitespaceArguments() {
        #expect(GitDiffParser.whitespaceArguments(.none) == [])
        #expect(GitDiffParser.whitespaceArguments(.ignoreAll) == ["--ignore-all-space"])
        #expect(GitDiffParser.whitespaceArguments(.ignoreChange) == ["--ignore-space-change"])
    }

    @Test("blob：HEAD / 暂存区 / 提交的父提交；不存在返回 nil；二进制原样；中文与空格路径")
    func readBlobs() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("图 片.bin", data: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x0A, 0xFF]))
        try repo.write("t.txt", "one\n")
        let first = try await repo.commitAll("init")
        try repo.write("t.txt", "two\n")
        try await repo.git("add", "t.txt")
        try repo.write("t.txt", "three\n")

        #expect(try await repo.client.blob(in: repo.url, revision: "HEAD", path: "t.txt") == Data("one\n".utf8))
        #expect(try await repo.client.blob(in: repo.url, revision: nil, path: "t.txt") == Data("two\n".utf8))
        #expect(try await repo.client.blob(in: repo.url, revision: first, path: "图 片.bin")
                == Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x0A, 0xFF]))
        #expect(try await repo.client.blob(in: repo.url, revision: "HEAD", path: "missing.txt") == nil)
        // 根提交没有父提交。
        #expect(try await repo.client.blob(in: repo.url, revision: "\(first)^", path: "t.txt") == nil)
        // 目录不是 blob。
        try repo.write("dir/x.txt", "x\n")
        try await repo.commitAll("dir")
        #expect(try await repo.client.blob(in: repo.url, revision: "HEAD", path: "dir") == nil)
        #expect(try await repo.client.blob(in: repo.url, revision: "HEAD", path: "a\nb") == nil)
    }

    @Test("blobSize：只取大小，不存在 / 目录 / 根提交的父提交为 nil")
    func blobSizes() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("t.txt", "one\n")
        try repo.write("dir/x.txt", "x\n")
        let first = try await repo.commitAll("init")
        try repo.write("t.txt", "three lines\n")
        try await repo.git("add", "t.txt")

        #expect(try await repo.client.blobSize(in: repo.url, revision: "HEAD", path: "t.txt") == 4)
        #expect(try await repo.client.blobSize(in: repo.url, revision: nil, path: "t.txt") == 12)
        #expect(try await repo.client.blobSize(in: repo.url, revision: "HEAD", path: "missing.txt") == nil)
        #expect(try await repo.client.blobSize(in: repo.url, revision: "HEAD", path: "dir") == nil)
        #expect(try await repo.client.blobSize(in: repo.url, revision: "\(first)^", path: "t.txt") == nil)
        #expect(GitClient.parseBatchCheckSize("abc blob 12") == 12)
        #expect(GitClient.parseBatchCheckSize("HEAD:x missing") == nil)
        #expect(GitClient.parseBatchCheckSize("abc tree 30") == nil)
    }

    @Test("cat-file --batch 输出解析")
    func parseBatch() {
        #expect(GitClient.parseBatchBlob(Data("abc blob 3\nxyz\n".utf8)) == Data("xyz".utf8))
        #expect(GitClient.parseBatchBlob(Data("HEAD:x missing\n".utf8)) == nil)
        #expect(GitClient.parseBatchBlob(Data("abc tree 10\n0123456789\n".utf8)) == nil)
        #expect(GitClient.parseBatchBlob(Data("abc blob 9\nshort\n".utf8)) == nil)
        #expect(GitClient.parseBatchBlob(Data("abc blob 0\n\n".utf8)) == Data())
    }
}
