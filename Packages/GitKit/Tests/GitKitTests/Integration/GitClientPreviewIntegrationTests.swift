import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

@Suite("GitClient 提交前预览")
struct GitClientPreviewIntegrationTests {
    @Test("rawIndexDiff：默认相对 HEAD；amend 时相对 HEAD^ 带上一次提交的内容")
    func indexDiffAgainstBase() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\n")
        _ = try await repo.commitAll("first")
        try repo.write("b.txt", "two\n")
        _ = try await repo.commitAll("second")
        try repo.write("c.txt", "three\n")
        try await repo.client.stage(paths: ["c.txt"], in: repo.url)

        let plain = String(decoding: try await repo.client.rawIndexDiff(against: nil, in: repo.url), as: UTF8.self)
        #expect(plain.contains("c.txt"))
        #expect(!plain.contains("b.txt"))

        let amend = String(decoding: try await repo.client.rawIndexDiff(against: "HEAD^", in: repo.url), as: UTF8.self)
        #expect(amend.contains("c.txt"))
        #expect(amend.contains("b.txt"))
        #expect(!amend.contains("a.txt"))
    }

    @Test("rawCommitPreview：含已暂存与将要 add 的路径（含未跟踪），真实暂存区不变")
    func previewDoesNotTouchIndex() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\n")
        try repo.write("b.txt", "keep\n")
        _ = try await repo.commitAll("first")
        try repo.write("a.txt", "one changed\n")
        try repo.write("b.txt", "keep changed\n")
        try repo.write("dir with space/新文件.txt", "new\n")
        try await repo.client.stage(paths: ["a.txt"], in: repo.url)

        let preview = String(decoding: try await repo.client.rawCommitPreview(addingPaths: ["dir with space/新文件.txt"], in: repo.url), as: UTF8.self)
        #expect(preview.contains("a.txt"))
        #expect(preview.contains("新文件.txt"))
        #expect(!preview.contains("b.txt"))

        let status = try await repo.client.status(in: repo.url)
        let staged = status.entries.filter(\.hasStagedChanges).map(\.path)
        #expect(staged == ["a.txt"])
        #expect(status.entries.contains { $0.path.hasSuffix("新文件.txt") && $0.kind == .untracked })
    }

    @Test("rawCommitPreview：没有路径时等于当前暂存区；空仓库（没有 index）也能预览")
    func previewWithoutPathsAndEmptyRepository() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("first.txt", "hello\n")
        let preview = String(decoding: try await repo.client.rawCommitPreview(addingPaths: ["first.txt"], in: repo.url), as: UTF8.self)
        #expect(preview.contains("first.txt"))
        #expect(preview.contains("+hello"))
        let empty = try await repo.client.rawCommitPreview(addingPaths: [], in: repo.url)
        #expect(empty.isEmpty)
    }
}
