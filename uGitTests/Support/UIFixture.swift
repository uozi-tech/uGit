import Foundation
import GitKit
import SwiftData
@testable import uGit

/// 界面测试的数据夹具：内存仓库库、独立的 `UserDefaults` 域，以及与用户配置隔离的 git。
///
/// App 里所有 git 调用都走 `GitEnvironment.client`，它只叠加 PATH、会读到用户的 `~/.gitconfig`。
/// 这里把 git 路径设成临时目录里的一个包装脚本：设好 `GIT_CONFIG_GLOBAL=/dev/null`、
/// `GIT_CONFIG_NOSYSTEM=1` 和临时 `HOME` 后再 `exec /usr/bin/git`，与 `TemporaryRepository`
/// 的隔离方式一致，App 代码不用为测试改。
///
/// 没有把 `GitKitTestSupport`（`TemporaryRepository`）链进 uGitTests：App 与测试包同时链 GitKit 时
/// Xcode 会把它改成动态框架嵌进 App（测试构建的产物结构变了，还多出一条 AppIntents 元数据警告），
/// 这里要的只是「建仓库、提交、建分支」，用同一个隔离 git 直接跑更简单。
final class UIFixture {
    let scratch: URL
    let defaults: UserDefaults
    let environment: GitEnvironment
    let container: ModelContainer
    let library: RepositoryLibrary
    /// 凭据代理：内存存储、不带 askpass 蹦床（界面测试不碰钥匙串，也不做网络操作）。
    let credentials = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
    private let defaultsSuite: String

    /// 用户级 git 配置文件（`isolatedGlobalConfig` 时才有）：身份 / 默认分支的测试往这里写，不碰真实的 `~/.gitconfig`。
    private(set) var globalConfig: URL?

    /// - Parameter isolatedGlobalConfig: `true` 时 `GIT_CONFIG_GLOBAL` 指向临时 HOME 里的空文件（可以 `git config --global`
    ///   写入）；默认 `/dev/null`（只读、永远为空）。
    /// - Parameter libraryPersistence: 仓库库的写盘方式（默认真的写进内存库；写盘失败的测试注入会失败的实现）。
    init(isolatedGlobalConfig: Bool = false,
         libraryPersistence: any RepositoryLibraryPersistence = SwiftDataLibraryPersistence()) throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("uGitUITests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let home = scratch.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        defaultsSuite = "uGitUITests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        environment = GitEnvironment(defaults: defaults)
        if isolatedGlobalConfig {
            let file = home.appendingPathComponent(".gitconfig")
            try Data().write(to: file)
            globalConfig = file
        }
        environment.customExecutablePath = try Self.writeIsolatedGit(in: scratch, home: home, globalConfig: globalConfig).path

        container = try RepositoryLibrary.makeContainer(inMemory: true)
        library = RepositoryLibrary(context: container.mainContext, environment: environment, defaults: defaults,
                                    persistence: libraryPersistence)
        Self.keptAlive.append(container)
    }

    /// 测试里的容器一直留到进程结束：打开仓库时 `WindowModel.open` 起的后台 Task（`refreshMetadata`）
    /// 可能在用例结束、夹具释放之后才回到库里 fetch，容器已释放的话 SwiftData 直接 trap，整个测试进程
    /// 崩掉（偶发）。App 里容器跟进程同寿，没有这个问题。内存里的空库，留着也不占什么。
    private static var keptAlive: [ModelContainer] = []

    deinit {
        try? FileManager.default.removeItem(at: scratch)
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
    }

    /// 包装 `/usr/bin/git` 的脚本：每次调用都带上隔离用户 / 系统配置的环境变量。
    private static func writeIsolatedGit(in directory: URL, home: URL, globalConfig: URL?) throws -> URL {
        let url = directory.appendingPathComponent("git")
        let script = """
        #!/bin/sh
        export HOME='\(home.path)'
        export XDG_CONFIG_HOME='\(home.path)/.config'
        export GIT_CONFIG_GLOBAL='\(globalConfig?.path ?? "/dev/null")'
        export GIT_CONFIG_NOSYSTEM=1
        export GIT_ATTR_NOSYSTEM=1
        # 没配 user.email 时 git 的兜底身份：否则从主机名推（主机名不带域名时直接 fatal: unable to auto-detect email）。
        # 只是兜底，不影响测试里显式设置的 user.name / user.email。
        export EMAIL='tests@ugit.invalid'
        # 本地路径当 URL 的子模块（M6 测试）要放开 protocol.file.allow（git 2.38.1 起 submodule 默认禁止）。
        export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always
        exec /usr/bin/git "$@"

        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// 往库里直接塞几条记录（路径不必存在），`lastOpenedAt` 按顺序递减：第一条最近打开。
    func seed(_ paths: [String]) throws {
        for (index, path) in paths.enumerated() {
            let record = RepositoryRecord(path: path, sortOrder: index)
            record.lastOpenedAt = Date(timeIntervalSince1970: Double(1_000 - index))
            container.mainContext.insert(record)
        }
        try container.mainContext.save()
        library.reload()
    }

    func makeWindowModel(drafts: CommitDraftStore? = nil) -> WindowModel {
        let model = WindowModel(library: library, environment: environment, credentials: credentials, drafts: drafts)
        model.defaults = defaults
        return model
    }

    /// 草稿存储：写进本夹具独立的 `defaults` 域。`saveDelay` 默认短一点，测试不用干等。
    func makeDraftStore(saveDelay: Duration = .milliseconds(30)) -> CommitDraftStore {
        CommitDraftStore(defaults: defaults, saveDelay: saveDelay)
    }

    /// 打开一个真实仓库并等首轮刷新（status）完成。
    func openRepository(_ url: URL, drafts: CommitDraftStore? = nil) async throws -> RepositoryModel {
        let model = RepositoryModel(root: url, environment: environment, credentials: credentials, drafts: drafts)
        await model.start()
        await UIProbe.waitUntil { model.status != nil }
        return model
    }

    /// 在临时目录里建一个真实 git 仓库（`git init`，不提交）。
    func makeRepository(_ name: String) async throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try await environment.runner.run(["init", "--quiet", "--initial-branch=main"], in: url)
        return url
    }

    /// 在仓库里跑一条 git（隔离配置，作者 / 时间固定）。
    @discardableResult
    func git(_ arguments: String..., in repository: URL) async throws -> String {
        commitClock += 60
        let date = "\(1_767_225_600 + commitClock) +0800"
        let options = GitRunOptions(environment: [
            "GIT_AUTHOR_NAME": "uGit Tests", "GIT_AUTHOR_EMAIL": "tests@ugit.invalid",
            "GIT_COMMITTER_NAME": "uGit Tests", "GIT_COMMITTER_EMAIL": "tests@ugit.invalid",
            "GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date,
        ])
        return try await environment.runner.run(arguments, in: repository, options: options).trimmedStdout
    }

    private var commitClock = 0

    /// 写文件并提交全部改动。
    func commit(_ files: [String: String], message: String, in repository: URL) async throws {
        for (path, contents) in files {
            let url = repository.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        try await git("add", "--all", in: repository)
        try await git("commit", "--quiet", "--no-verify", "--no-gpg-sign", "-m", message, in: repository)
    }

    /// 临时目录里的普通文件夹。
    func makeDirectory(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
