import Foundation
import Observation
import GitKit

/// 克隆弹窗的状态：来源 URL、目标位置、进度。
///
/// 弹窗是带 tab 的结构（`CloneSourceTab`）：「URL」，以及 GitHub / Gitea 仓库选择器（`HostedCloneSourceTab`），
/// 选中仓库后调用 `choose(url:suggestedName:)` 把地址填进来，克隆本身（目标目录、进度、凭据）仍由这里统一处理。
@Observable
final class CloneModel {
    enum Phase: Equatable {
        case editing
        case cloning(GitProgress?)
        case failed(message: String, detail: String?)
    }

    static let parentDirectoryKey = DefaultsKey.cloneParentDirectory

    var selectedTab: String = URLCloneSourceTab.identifier
    var url = "" {
        didSet { if !folderNameEdited { folderName = Self.suggestedFolderName(for: url) } }
    }
    var folderName = ""
    /// 用户手动改过文件夹名后，URL 再变也不覆盖。
    var folderNameEdited = false
    var parentDirectory: URL {
        didSet { UserDefaults.standard.set(parentDirectory.path, forKey: Self.parentDirectoryKey) }
    }
    private(set) var phase: Phase = .editing

    @ObservationIgnored let environment: GitEnvironment
    @ObservationIgnored let credentials: CredentialBroker
    @ObservationIgnored let windowID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(environment: GitEnvironment, credentials: CredentialBroker, windowID: UUID?) {
        self.environment = environment
        self.credentials = credentials
        self.windowID = windowID
        parentDirectory = Self.defaultParentDirectory()
    }

    var destination: URL {
        parentDirectory.appendingPathComponent(folderName.trimmingCharacters(in: .whitespacesAndNewlines), isDirectory: true)
    }

    var isCloning: Bool {
        if case .cloning = phase { return true }
        return false
    }

    /// 能否开始克隆；不能时给出原因（显示在按钮旁）。
    var validationMessage: String? {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty { return String(localized: "填写仓库地址") }
        if name.isEmpty { return String(localized: "填写文件夹名") }
        if name.contains("/") { return String(localized: "文件夹名不能包含 /") }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            let empty = isDirectory.boolValue && ((try? fm.contentsOfDirectory(atPath: destination.path))?.isEmpty ?? false)
            if !empty { return String(localized: "目标位置已存在且不为空") }
        }
        return nil
    }

    /// 其他 tab（M3 的仓库选择器）选中一个仓库后调用。
    func choose(url: String, suggestedName: String? = nil) {
        self.url = url
        if let suggestedName, !suggestedName.isEmpty {
            folderName = suggestedName
            folderNameEdited = false
        }
    }

    /// 开始克隆；成功后回调目标目录。
    func start(onSuccess: @escaping (URL) -> Void) {
        guard validationMessage == nil, !isCloning else { return }
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = destination
        let client = environment.client
        phase = .cloning(nil)
        task = Task { [weak self] in
            guard let self else { return }
            let session = self.credentials.beginSession(repository: nil, remoteURLs: [url], ownerWindowID: self.windowID, allowsInteraction: true)
            var options = session.networkOptions
            options.progress = { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .cloning = self.phase else { return }
                    self.phase = .cloning(progress)
                }
            }
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await client.clone(url: url, to: destination, options: options)
                self.credentials.endSession(session, outcome: .succeeded)
                self.phase = .editing
                onSuccess(destination)
            } catch is CancellationError {
                self.credentials.endSession(session, outcome: .failed)
                self.phase = .editing
            } catch {
                let authFailed = (error as? GitError)?.reason == .authenticationFailed
                self.credentials.endSession(session, outcome: authFailed ? .authenticationFailed : .failed)
                let (message, detail) = GitErrorPresentation.alertText(for: error)
                self.phase = .failed(message: message, detail: detail)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func dismissError() {
        if case .failed = phase { phase = .editing }
    }

    // MARK: - 推导

    /// 由 URL 推出文件夹名：`git@host:org/repo.git` → `repo`。
    static func suggestedFolderName(for url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = GitRemoteURL(parsing: trimmed) { return parsed.name }
        var last = trimmed.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        if last.lowercased().hasSuffix(".git") { last.removeLast(4) }
        return last
    }

    static func defaultParentDirectory() -> URL {
        if let saved = UserDefaults.standard.string(forKey: parentDirectoryKey), FileManager.default.fileExists(atPath: saved) {
            return URL(fileURLWithPath: saved, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for candidate in ["Developer", "Workspace", "Projects", "Code"] {
            let url = home.appendingPathComponent(candidate, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return home
    }
}
