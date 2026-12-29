import Foundation
import Testing
import UControlKit
@testable import uGit

/// uGit 不开沙盒，命令行给的路径必须由 handler 自己限定在已管理的仓库里（计划 §6.3 第 3 条）。
@Suite("命令行路径限定")
struct ManagedRepositoryResolverTests {
    typealias Resolver = ManagedRepositoryResolver

    /// 临时目录里的真实文件夹（符号链接要解开，得是真的）。
    private final class Sandbox {
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("uGitResolver-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func directory(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
    }

    private func code(_ body: () throws -> Any) -> String? {
        do {
            _ = try body()
            return nil
        } catch {
            return (error as? ControlFailure)?.code ?? "\(error)"
        }
    }

    @Test("绝对路径：仓库根、子目录、仓库里的文件都解析到该仓库；嵌套时取最深的那个")
    func absolutePaths() throws {
        let sandbox = try Sandbox()
        let outer = try sandbox.directory("outer")
        let inner = try sandbox.directory("outer/vendor/inner")
        let candidates = [
            Resolver.Candidate(path: outer.path, name: "outer", alias: nil),
            Resolver.Candidate(path: inner.path, name: "inner", alias: nil),
        ]
        #expect(try Resolver.resolve(outer.path, in: candidates).name == "outer")
        #expect(try Resolver.resolve(outer.appendingPathComponent("src/a.swift").path, in: candidates).name == "outer")
        #expect(try Resolver.resolve(inner.appendingPathComponent("lib").path, in: candidates).name == "inner")
        #expect(try Resolver.resolve(outer.path + "/", in: candidates).name == "outer")
    }

    @Test("仓库外的路径、`..` 跳出去、同前缀的兄弟目录：一律 repository_not_found")
    func outsidePaths() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.directory("repo")
        let sibling = try sandbox.directory("repo-other")
        let candidates = [Resolver.Candidate(path: repo.path, name: "repo", alias: nil)]
        #expect(code { try Resolver.resolve(sibling.path, in: candidates) } == Resolver.notFoundCode)
        #expect(code { try Resolver.resolve(repo.path + "/../repo-other", in: candidates) } == Resolver.notFoundCode)
        #expect(code { try Resolver.resolve("/etc", in: candidates) } == Resolver.notFoundCode)
        #expect(code { try Resolver.resolve(nil, in: candidates) } == Resolver.requiredCode)
        #expect(code { try Resolver.resolve("  ", in: candidates) } == Resolver.requiredCode)
    }

    @Test("符号链接两边都解开：指向仓库的链接算在仓库里，仓库里指向外面的链接不算")
    func symlinks() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.directory("repo")
        let outside = try sandbox.directory("outside")
        let link = sandbox.root.appendingPathComponent("link-to-repo")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
        let escape = repo.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)
        let candidates = [Resolver.Candidate(path: repo.path, name: "repo", alias: nil)]

        #expect(try Resolver.resolve(link.appendingPathComponent("src").path, in: candidates).name == "repo")
        #expect(code { try Resolver.resolve(escape.path, in: candidates) } == Resolver.notFoundCode)
        #expect(code { try Resolver.relativePath("escape/secret.txt", inRepository: repo.path) } == Resolver.pathOutsideCode)
    }

    @Test("别名优先于目录名；目录名重复时报歧义；都对不上时 not found")
    func names() throws {
        let a = Resolver.Candidate(path: "/work/a/app", name: "app", alias: nil)
        let b = Resolver.Candidate(path: "/work/b/app", name: "app", alias: "backend")
        let c = Resolver.Candidate(path: "/work/c/tools", name: "tools", alias: "app")
        #expect(try Resolver.resolve("backend", in: [a, b, c]) == b)
        // 有别名叫 app 的就取它，不和目录名相撞。
        #expect(try Resolver.resolve("app", in: [a, b, c]) == c)
        #expect(code { try Resolver.resolve("app", in: [a, b]) } == Resolver.ambiguousCode)
        #expect(code { try Resolver.resolve("nope", in: [a, b, c]) } == Resolver.notFoundCode)
        // 不做前缀 / 大小写模糊匹配：写错名字不能落到别的仓库上。
        #expect(code { try Resolver.resolve("App", in: [a]) } == Resolver.notFoundCode)
        #expect(code { try Resolver.resolve("ap", in: [a]) } == Resolver.notFoundCode)
    }

    @Test("仓库里的文件：相对 / 绝对都转成相对仓库根；越界与 .git 里的拒绝")
    func relativePaths() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.directory("repo")
        try sandbox.directory("repo/src")
        #expect(try Resolver.relativePath("src/a.swift", inRepository: repo.path) == "src/a.swift")
        #expect(try Resolver.relativePath("./src/../README.md", inRepository: repo.path) == "README.md")
        #expect(try Resolver.relativePath(repo.appendingPathComponent("src/new/file.txt").path, inRepository: repo.path)
            == "src/new/file.txt")
        for bad in ["../outside.txt", "src/../../outside.txt", "/etc/passwd", ".git/config", ".git", "", "."] {
            #expect(code { try Resolver.relativePath(bad, inRepository: repo.path) } == Resolver.pathOutsideCode, "\(bad)")
        }
        // `.gitignore` 之类以 .git 开头的普通文件不受影响。
        #expect(try Resolver.relativePath(".gitignore", inRepository: repo.path) == ".gitignore")
    }
}
