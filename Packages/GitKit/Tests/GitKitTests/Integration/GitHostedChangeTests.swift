import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

/// 逐项对照在 tolo 的 `TestKernelChangesMatchGit`，这里守住不能丢东西的规则。
@Suite("给 tolo 的工作区改动")
struct GitHostedChangeTests {
    private func decode(_ json: String) throws -> GitHostedChange { try JSONDecoder().decode(GitHostedChange.self, from: Data(json.utf8)) }

    @Test("空的路径列表不当成「全部」，认不出的操作不执行")
    func decoding() throws {
        #expect(try decode(#"{"operation":"stage"}"#) == .stage(paths: nil))
        #expect(try decode(#"{"operation":"unstage","paths":["a"],"head":""}"#) == .unstage(paths: ["a"], hasHead: false))
        for invalid in [#"{"operation":"stage","paths":[]}"#, #"{"operation":"stash-push","paths":[]}"#, #"{"operation":"stage","paths":[""]}"#,
                        #"{"operation":"stash-drop"}"#, #"{"operation":"nope"}"#] {
            #expect(throws: DecodingError.self) { _ = try decode(invalid) }
        }
    }

    @Test("丢弃：有一个路径越界就什么都不动；符号链接只删链接")
    func discardStaysInside() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        let outside = repo.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("x".utf8).write(to: precious)
        try FileManager.default.createSymbolicLink(at: repo.fileURL("link"), withDestinationURL: outside)
        try repo.write("a.txt", "changed\n")
        try repo.write("new.txt", "new\n")
        let head = try await repo.git("rev-parse", "HEAD")
        for path in ["link/precious.txt", "../outside/precious.txt", "/etc/hosts", ".", "a/../../outside"] {
            await #expect(throws: GitHostedChangeRefused.self) {
                try await repo.client.perform(.discard(tracked: ["a.txt"], added: [], untracked: ["new.txt", path], head: head), in: repo.url)
            }
        }
        #expect(try repo.read("a.txt") == "changed\n" && repo.read("new.txt") == "new\n")
        try await repo.client.perform(.discard(tracked: ["a.txt"], added: [], untracked: ["new.txt", "link", "gone.txt"], head: head), in: repo.url)
        #expect(try await repo.git("status", "--porcelain").isEmpty)
        #expect(FileManager.default.fileExists(atPath: precious.path))
    }

    @Test("两路输出按先后合并")
    func mergedOutput() async throws {
        let repo = try await TemporaryRepository.make()
        var options = GitRunOptions()
        options.mergesErrorOutput = true
        let output = try await repo.runner.run(["-c", "alias.mix=!echo 1; echo 2 >&2; echo 3; echo 4 >&2", "mix"], in: repo.url, options: options)
        #expect(output.stdoutString == "1\n2\n3\n4\n" && output.stderr.isEmpty)
    }
}
