import Foundation
import Observation
import GitKit

/// 全 App 共用的 git 运行环境：用哪个 git、带什么 PATH。
///
/// - git 路径：设置里可手动指定；留空时自动检测（`GitExecutableLocator`）。
/// - PATH：启动时读一次登录 shell 的 PATH（`LoginShellPath`），结果缓存在 UserDefaults，
///   下次启动先用缓存、后台再刷新，不让首个 git 命令等 shell 启动。
///
/// 各仓库模型每次跑命令时现取 `client`，设置改了立刻生效。
@Observable
final class GitEnvironment {
    /// 健康状态：设置页与状态栏展示。
    enum Health: Equatable {
        case checking
        case ready(version: String)
        /// `/usr/bin/git` 是垫片，但没装 Xcode Command Line Tools。
        case developerToolsMissing
        case notFound(path: String)
        case failed(String)
    }

    static let customPathKey = DefaultsKey.gitExecutablePath
    static let cachedShellPathKey = DefaultsKey.cachedLoginShellPATH

    /// 用户在设置里填的 git 路径；空串表示自动检测。
    var customExecutablePath: String {
        didSet {
            defaults.set(customExecutablePath, forKey: Self.customPathKey)
        }
    }

    private(set) var detectedExecutablePath: String?
    /// `/usr/bin/git` 垫片背后真正的 git（`xcrun --find git`），只读命令直接跑它，见 `GitRunner.readOnlyExecutableURL`。
    @ObservationIgnored private(set) var developerToolsGitPath: String?
    private(set) var shellPath: String?
    private(set) var health: Health = .checking
    private(set) var isResolvingShellPath = false

    @ObservationIgnored private let defaults: UserDefaults
    /// 叠加在所有 git 命令上的额外环境变量（测试用来隔离用户配置）。
    @ObservationIgnored var additionalEnvironment: [String: String] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        customExecutablePath = defaults.string(forKey: Self.customPathKey) ?? ""
        shellPath = defaults.string(forKey: Self.cachedShellPathKey)
    }

    /// 实际使用的 git 路径。
    var executablePath: String {
        let custom = customExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return (custom as NSString).expandingTildeInPath }
        return detectedExecutablePath ?? GitExecutableLocator.systemGit
    }

    /// 传给 git 的 PATH：登录 shell 的 PATH 在前，进程自身的 PATH 补在后面。
    var effectivePATH: String? {
        guard let shellPath else { return nil }
        return LoginShellPath.merge(shellPath, ProcessInfo.processInfo.environment["PATH"])
    }

    var runner: GitRunner {
        var environment: [String: String] = [:]
        if let effectivePATH { environment["PATH"] = effectivePATH }
        environment.merge(additionalEnvironment) { $1 }
        var runner = GitRunner(executableURL: URL(fileURLWithPath: executablePath), environment: environment)
        // 用户选了别的 git 时，读写都用那一个。
        if executablePath == GitExecutableLocator.systemGit {
            runner.readOnlyExecutableURL = developerToolsGitPath.map { URL(fileURLWithPath: $0) }
        }
        return runner
    }

    var client: GitClient { GitClient(runner: runner) }

    var isReady: Bool {
        if case .ready = health { return true }
        return false
    }

    // MARK: - 启动

    /// 启动时调用一次：刷新登录 PATH，检测并校验 git。
    func bootstrap() async {
        await refreshShellPath()
        await validate()
    }

    func refreshShellPath() async {
        isResolvingShellPath = true
        let resolved = await Self.resolveShellPath()
        isResolvingShellPath = false
        guard let resolved else { return }
        shellPath = resolved
        defaults.set(resolved, forKey: Self.cachedShellPathKey)
    }

    /// 重新检测（自动模式）并用 `git --version` 校验当前路径。
    func validate() async {
        health = .checking
        detectedExecutablePath = await Self.detect(shellPath: shellPath)
        let path = executablePath
        health = await Self.check(path: path, runner: runner)
        if isReady, path == GitExecutableLocator.systemGit {
            developerToolsGitPath = await Self.findDeveloperToolsGit()
        }
    }

    @concurrent
    private static func findDeveloperToolsGit() async -> String? {
        GitExecutableLocator.developerToolsGit()
    }

    @concurrent
    private static func resolveShellPath() async -> String? {
        LoginShellPath.resolve()
    }

    @concurrent
    private static func detect(shellPath: String?) async -> String? {
        let candidates = GitExecutableLocator.candidates(shellPath: shellPath)
        return GitExecutableLocator.firstExecutable(in: candidates)
    }

    @concurrent
    private static func check(path: String, runner: GitRunner) async -> Health {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return .notFound(path: path)
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if resolved == GitExecutableLocator.systemGit, !GitExecutableLocator.developerToolsInstalled() {
            return .developerToolsMissing
        }
        do {
            return .ready(version: try await GitClient(runner: runner).version())
        } catch let error as GitError where error.reason == .developerToolsMissing {
            return .developerToolsMissing
        } catch {
            return .failed(GitErrorPresentation.message(for: error))
        }
    }
}
