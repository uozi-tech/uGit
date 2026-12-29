import Foundation
import Testing
@testable import uGit

/// 清理能腾出的空间（docs/branch-cleanup.md §4）：目录占用的分配大小，不跟符号链接。
@Suite("清理占用空间")
struct CleanupSizesTests {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CleanupSizes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("递归算目录里文件的分配大小；路径不存在为 nil")
    func directorySize() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: root.appendingPathComponent("node_modules/pkg/index.js"))
        try Data(count: 20_000).write(to: root.appendingPathComponent("a.txt"))

        let size = try #require(try CleanupSizes.allocatedSize(of: root))
        #expect(size >= 120_000)
        #expect(try CleanupSizes.allocatedSize(of: root.appendingPathComponent("missing")) == nil)
    }

    @Test("不跟符号链接：链到别处的大目录不算")
    func symlinksAreNotFollowed() throws {
        let root = try makeDirectory()
        let elsewhere = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        try Data(count: 1_000_000).write(to: elsewhere.appendingPathComponent("big.bin"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: elsewhere)
        try Data(count: 4_096).write(to: root.appendingPathComponent("small.txt"))

        let size = try #require(try CleanupSizes.allocatedSize(of: root))
        #expect(size < 1_000_000)
    }

    @Test("批量量：每个目录一个结果，不存在的不出现")
    func measureMany() async throws {
        let first = try makeDirectory()
        let second = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        try Data(count: 50_000).write(to: first.appendingPathComponent("x"))
        try Data(count: 10_000).write(to: second.appendingPathComponent("y"))
        let missing = first.appendingPathComponent("gone").path

        let sizes = await CleanupSizes.measure([first.path, second.path, missing])
        #expect(Set(sizes.keys) == [first.path, second.path])
        #expect((sizes[first.path] ?? 0) > (sizes[second.path] ?? 0))
    }
}
