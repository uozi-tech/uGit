import Foundation
import Observation
import GitKit

/// 新建仓库弹窗的状态与流程（⌥⌘N、仓库下拉、欢迎页；添加非仓库文件夹时的「在这里创建仓库」）。
///
/// 流程：建目录 → `git init --initial-branch=<分支>` → 确认 git 身份（缺了弹身份弹窗）→ 写 README / .gitignore /
/// LICENSE → 暂存全部、提交 `Initial commit` → 交给窗口加进列表并打开。模板全部随 App 打包，不联网。
///
/// 「在这里创建」（`inPlaceDirectory`）：不建子文件夹，直接在那个已有文件夹里 init；文件夹里已有的
/// README.md / .gitignore / LICENSE 原样保留，首个提交带上文件夹里的全部文件（同 GitHub Desktop）。
@Observable
final class NewRepositoryModel {
    enum Phase: Equatable {
        case editing
        case creating
        case failed(message: String, detail: String?)
    }

    /// 创建结果。`init` 之后的步骤出错不回滚（仓库已经在磁盘上），以 `warning` 交给窗口提示。
    struct Outcome: Equatable {
        var root: URL
        var committed: Bool
        var warning: String?
    }

    static let parentDirectoryKey = DefaultsKey.newRepositoryParentDirectory
    static let readmeFileName = "README.md"
    static let gitignoreFileName = ".gitignore"
    static let licenseFileName = "LICENSE"
    static let initialCommitMessage = "Initial commit"

    /// 在已有文件夹里直接 init（不建子文件夹）；`nil` 时在 `parentDirectory` 下新建 `name`。
    let inPlaceDirectory: URL?
    var name: String
    var description = ""
    var parentDirectory: URL {
        didSet { if inPlaceDirectory == nil { defaults.set(parentDirectory.path, forKey: Self.parentDirectoryKey) } }
    }
    var includeReadme = true
    var gitignore: GitignoreTemplate?
    var license: LicenseTemplate?
    var defaultBranch = "main"
    /// 用户改过分支名后，读到的 `init.defaultBranch` 不再覆盖。
    var defaultBranchEdited = false
    private(set) var phase: Phase = .editing

    @ObservationIgnored let environment: GitEnvironment
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let bundle: Bundle
    @ObservationIgnored var now: () -> Date = Date.init
    /// 缺 git 身份时让窗口弹身份弹窗，返回是否已设置好。没接（部分测试）时视为没设置：仓库照建，只是不提交。
    @ObservationIgnored var requestIdentity: ((URL) async -> Bool)?

    init(environment: GitEnvironment, inPlace directory: URL? = nil, defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.environment = environment
        self.defaults = defaults
        self.bundle = bundle
        inPlaceDirectory = directory
        if let directory {
            name = directory.lastPathComponent
            parentDirectory = directory.deletingLastPathComponent()
        } else {
            name = ""
            parentDirectory = Self.defaultParentDirectory(defaults: defaults)
        }
    }

    var isInPlace: Bool { inPlaceDirectory != nil }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 要变成仓库的目录。
    var target: URL {
        inPlaceDirectory ?? parentDirectory.appendingPathComponent(trimmedName, isDirectory: true)
    }

    var isCreating: Bool { phase == .creating }

    /// 读 `init.defaultBranch` 作默认分支名（没配时保持 `main`）。
    func loadDefaults() async {
        guard let branch = try? await environment.client.defaultInitialBranch(), !defaultBranchEdited else { return }
        defaultBranch = branch
    }

    // MARK: - 校验

    /// 不能创建时的原因（显示在按钮旁）。
    var validationMessage: String? {
        if !isInPlace, let problem = Self.nameProblem(name) { return problem }
        if let problem = Self.branchProblem(defaultBranch) { return problem }
        return Self.targetProblem(target, inPlace: isInPlace)
    }

    /// 仓库名能不能当文件夹名。macOS 上只有 `/` 不能出现在文件名里；`:` 在 Finder 里显示成 `/`，一并拦掉免得混淆。
    static func nameProblem(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return String(localized: "填写仓库名") }
        if name == "." || name == ".." { return String(localized: "仓库名不能是 . 或 ..") }
        if name.contains("/") || name.contains(":") { return String(localized: "仓库名不能包含 / 或 :") }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return String(localized: "仓库名不能包含控制字符")
        }
        if name.utf8.count > 255 { return String(localized: "仓库名太长") }
        return nil
    }

    /// 分支名的快速检查（完整的 `check-ref-format` 在创建时跑）。
    static func branchProblem(_ raw: String) -> String? {
        let branch = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if branch.isEmpty { return String(localized: "填写默认分支名") }
        if branch.contains(where: \.isWhitespace) { return String(localized: "分支名不能包含空格") }
        if branch.hasPrefix("-") { return String(localized: "分支名不能以 - 开头") }
        return nil
    }

    /// 目标目录：新建时要么不存在、要么是空文件夹；在这里创建时文件夹必须存在、且还不是仓库。
    static func targetProblem(_ target: URL, inPlace: Bool, fileManager: FileManager = .default) -> String? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: target.path, isDirectory: &isDirectory) else {
            return inPlace ? String(localized: "文件夹已不存在") : nil
        }
        guard isDirectory.boolValue else { return String(localized: "已有同名文件") }
        let contents = (try? fileManager.contentsOfDirectory(atPath: target.path)) ?? []
        if contents.contains(".git") { return String(localized: "该文件夹已是 Git 仓库") }
        if !inPlace, contents.contains(where: { $0 != ".DS_Store" }) { return String(localized: "目标文件夹已存在且不为空") }
        return nil
    }

    /// 在这里创建时，文件夹里已有、不会被覆盖的模板文件。
    func keepsExistingFile(_ fileName: String) -> Bool {
        guard let inPlaceDirectory else { return false }
        return FileManager.default.fileExists(atPath: inPlaceDirectory.appendingPathComponent(fileName).path)
    }

    // MARK: - 创建

    /// 执行创建。成功（含 init 之后出了小问题）返回结果；init 之前失败停在弹窗里（`phase == .failed`），返回 `nil`。
    func create() async -> Outcome? {
        guard validationMessage == nil, !isCreating else { return nil }
        phase = .creating
        let client = environment.client
        let target = target
        let branch = defaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)

        guard await client.isValidBranchName(branch) else {
            phase = .failed(message: String(localized: "「\(branch)」不是合法的分支名"), detail: nil)
            return nil
        }
        do {
            if !isInPlace {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }
            try await client.initRepository(at: target, initialBranch: branch)
        } catch {
            let (message, detail) = GitErrorPresentation.alertText(for: error)
            phase = .failed(message: message, detail: detail)
            return nil
        }

        // 身份放在写 LICENSE 之前：许可证里的版权人取 user.name。
        var hasIdentity = (try? await client.hasExplicitIdentity(in: target)) ?? true
        if !hasIdentity, let requestIdentity {
            hasIdentity = await requestIdentity(target)
        }

        var warnings: [String] = []
        do {
            try await writeTemplates(into: target, client: client)
        } catch {
            warnings.append(String(localized: "写入模板文件失败：\(error.localizedDescription)"))
        }

        var committed = false
        if hasIdentity {
            do {
                try await client.stageAll(in: target)
                if !(try await client.status(in: target).entries.isEmpty) {
                    try await client.commit(message: Self.initialCommitMessage, in: target)
                    committed = true
                }
            } catch {
                warnings.append(String(localized: "首个提交失败：\(GitErrorPresentation.message(for: error))"))
            }
        } else {
            warnings.append(String(localized: "还没有设置 git 身份，未创建首个提交；设置后在「更改」页提交即可。"))
        }
        phase = .editing
        return Outcome(root: target, committed: committed, warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }

    func dismissError() {
        if case .failed = phase { phase = .editing }
    }

    /// 写 README / .gitignore / LICENSE；在这里创建时已有的同名文件不覆盖。
    private func writeTemplates(into target: URL, client: GitClient) async throws {
        func write(_ text: String, to fileName: String) throws {
            let url = target.appendingPathComponent(fileName)
            guard !FileManager.default.fileExists(atPath: url.path) else { return }
            try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        }
        if includeReadme {
            try write(ReadmeTemplate.render(name: trimmedName, description: description), to: Self.readmeFileName)
        }
        if let gitignore, let contents = gitignore.contents(in: bundle) {
            try write(contents, to: Self.gitignoreFileName)
        }
        if let license, let body = license.body(in: bundle) {
            let identity = (try? await client.configuredIdentity(in: target)) ?? GitIdentity()
            let year = String(Calendar(identifier: .gregorian).component(.year, from: now()))
            let fields = LicenseTemplate.Fields(fullname: identity.name ?? "", email: identity.email ?? "",
                                                project: trimmedName, description: description, year: year)
            try write(LicenseTemplate.render(body, fields: fields), to: Self.licenseFileName)
        }
    }

    // MARK: - 默认位置

    /// 上次新建用的父目录 → 克隆用的父目录 → 家目录下常见的代码文件夹 → 家目录。
    static func defaultParentDirectory(defaults: UserDefaults) -> URL {
        for key in [parentDirectoryKey, DefaultsKey.cloneParentDirectory] {
            if let saved = defaults.string(forKey: key), FileManager.default.fileExists(atPath: saved) {
                return URL(fileURLWithPath: saved, isDirectory: true)
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for candidate in ["Developer", "Workspace", "Projects", "Code"] {
            let url = home.appendingPathComponent(candidate, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return home
    }
}
