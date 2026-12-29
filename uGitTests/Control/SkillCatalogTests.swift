import Foundation
import Testing
import UControlKit
@testable import uGit

/// AI 技能与 `ugitctl`：仓库文件是真值源，构建阶段拷进 app 包；技能文档里的错误码表与客户端的退出码一致。
@Suite("AI 技能与 ugitctl")
struct SkillCatalogTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func read(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appending(path: path), encoding: .utf8)
    }

    @Test("catalog 与仓库 skills/ 下的目录一一对应，SKILL.md 的 name 与 slug 一致")
    func catalogMatchesRepository() throws {
        let directories = try FileManager.default.contentsOfDirectory(atPath: Self.root.appending(path: "skills").path)
            .filter { !$0.hasPrefix(".") }
            .sorted()
        #expect(directories == UGitSkills.catalog.slugs.sorted())
        #expect(!UGitSkills.catalog.requiresHomeRelativeEntitlement, "uGit 不开沙盒，不需要 home-relative 例外")
        for slug in UGitSkills.catalog.slugs {
            let skill = try read("skills/\(slug)/SKILL.md")
            #expect(skill.hasPrefix("---\nname: \(slug)\ndescription: "), "\(slug)/SKILL.md 的 frontmatter")
            #expect(skill.contains("bin/ugitctl"))
        }
    }

    @Test("技能文档覆盖客户端的每个子命令与 uGit 专属错误码")
    func skillDocumentsClient() throws {
        let skill = try read("skills/ugit/SKILL.md")
        for command in ["ping", "repos", "accounts", "pr list", "pr view", "pr create", "ci-status", "draft-message", "reveal", "review"] {
            #expect(skill.contains(command), "SKILL.md 没提到 \(command)")
        }
        let client = try read("scripts/ugitctl")
        for code in ["repository_readonly", "ai_not_configured", "path_outside_repository", "repository_required",
                     "remote_not_found", "review_timeout", "review_rejected", "nothing_to_commit", "writes_disabled"] {
            #expect(skill.contains(code), "SKILL.md 的错误码表缺 \(code)")
        }
        #expect(client.contains("EXIT_CODE_OVERRIDES"))
        // 客户端与协议常量对得上：socket 环境变量、开关键、bundle id。
        #expect(client.contains("UGIT_CONTROL_SOCKET"))
        #expect(client.contains("\"\(ControlProtocol.identity.bundleIdentifier)\""))
        #expect(client.contains("\"\(DefaultsKey.controlEnabled)\""))
        #expect(client.contains("\"\(DefaultsKey.backgroundAllowOnDemandLaunch)\""))
        #expect(client.contains("# BEGIN uctl-core 1"))
        #expect(client.contains("# END uctl-core"))
    }

    @Test("ugitctl 的退出码与技能文档的表一致（经 python 实测 exit_code_for）")
    func exitCodes() async throws {
        let expected: [String: Int32] = [
            "repository_readonly": 3, "ai_not_configured": 3, "writes_disabled": 3, "control_disabled": 3,
            "path_outside_repository": 4, "repository_not_found": 4, "repository_ambiguous": 4, "commit_not_found": 4,
            "review_timeout": 6, "review_rejected": 1, "ai_failed": 1, "ugit_not_running": 2,
        ]
        let script = """
        import importlib.machinery, importlib.util, json, sys
        loader = importlib.machinery.SourceFileLoader("ugitctl", sys.argv[1])
        spec = importlib.util.spec_from_loader("ugitctl", loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        codes = json.loads(sys.argv[2])
        print(json.dumps({code: module.exit_code_for({"ok": False, "code": code}) for code in codes}))
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let codes = String(decoding: try JSONSerialization.data(withJSONObject: Array(expected.keys)), as: UTF8.self)
        process.arguments = ["python3", "-I", "-c", script, Self.root.appending(path: "scripts/ugitctl").path, codes]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        let actual = try #require((try? JSONSerialization.jsonObject(with: data)) as? [String: Int], "\(text)")
        for (code, status) in expected {
            #expect(actual[code].map(Int32.init) == status, "\(code)")
        }
    }

    /// 构建阶段「Copy ugitctl CLI and Skills」把仓库文件原样拷进测试宿主（uGit.app）。
    @Test("app 包里的技能与客户端和仓库逐字节相同，客户端可执行")
    func bundledCopies() throws {
        let resources = try #require(Bundle.main.resourceURL)
        let bundled = resources.appending(path: "Skills/ugit")
        let skill = try Data(contentsOf: bundled.appending(path: "SKILL.md"))
        #expect(skill == (try Data(contentsOf: Self.root.appending(path: "skills/ugit/SKILL.md"))))
        let client = bundled.appending(path: "bin/ugitctl")
        #expect((try Data(contentsOf: client)) == (try Data(contentsOf: Self.root.appending(path: "scripts/ugitctl"))))
        #expect(FileManager.default.isExecutableFile(atPath: client.path))
    }

    @Test("技能安装器只认注入的 home：装到临时目录，链接指向 app 包内")
    @MainActor
    func installerUsesInjectedHome() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "uGitSkills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let skills = SkillManagerModel(installers: UGitSkills.catalog.installers(homeDirectoryURL: home))
        await skills.load()
        #expect(skills.availableTargets == [.claude])
        await skills.install(.claude)
        #expect(skills.status(for: .claude) == .installed, "\(String(describing: skills.lastError))")
        let link = home.appending(path: ".claude/skills/ugit")
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        #expect(destination.hasPrefix(Bundle.main.bundleURL.path))
        #expect(FileManager.default.fileExists(atPath: link.appending(path: "bin/ugitctl").path))
        await skills.uninstall(.claude)
        #expect(!FileManager.default.fileExists(atPath: link.path))
    }
}
