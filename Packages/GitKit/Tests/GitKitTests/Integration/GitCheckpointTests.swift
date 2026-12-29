import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

/// 逐项对照在 tolo 的 `TestKernelCheckpointsMatchGo`，这里守住不丢东西的规则。
@Suite("工作区检查点")
struct GitCheckpointTests {
    private let ref = "refs/tolo/checkpoints/s/1", safety = "refs/tolo/checkpoints/s/safety/1"

    @Test("恢复：未跟踪的文件也回来，被忽略的不动，恢复前的样子能再找回来")
    func restore() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write(".gitignore", "*.env\n")
        _ = try await repo.commitAll("base")
        try repo.write("draft/note.txt", "draft\n")
        try await repo.git("add", "draft/note.txt")
        let index = try await repo.git("ls-files", "--stage")
        try await repo.client.saveCheckpoint(ref, limit: 0, in: repo.url)
        #expect(try await repo.git("ls-files", "--stage") == index, "保存不碰暂存区")

        try repo.remove("draft")
        try repo.write("a.txt", "later\n")
        try repo.write("later/new.txt", "new\n")
        try repo.write("secret.env", "keep\n")
        let stats = try await repo.client.restoreCheckpoint(ref, safety: safety, limit: 0, in: repo.url)
        #expect(stats.filesChanged == 3)
        #expect(try repo.read("a.txt") == "a\n" && repo.read("draft/note.txt") == "draft\n" && repo.read("secret.env") == "keep\n")
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("later").path), "空了的目录一起去掉")

        _ = try await repo.client.restoreCheckpoint(safety, safety: nil, limit: 0, in: repo.url)
        #expect(try repo.read("a.txt") == "later\n" && repo.read("later/new.txt") == "new\n")
    }

    @Test("安全快照存不下就不恢复，仓库里不留对象")
    func tooLarge() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        try await repo.client.saveCheckpoint(ref, limit: 1, in: repo.url)
        try repo.write("a.txt", "precious\n")
        let objects = try await repo.git("count-objects")
        await #expect(throws: GitCheckpointTooLarge.self) { _ = try await repo.client.restoreCheckpoint(ref, safety: safety, limit: 1, in: repo.url) }
        #expect(try repo.read("a.txt") == "precious\n")
        #expect(try await repo.git("count-objects") == objects)
    }
}
