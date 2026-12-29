import AppKit
import Foundation
import Observation
import OSLog
import UserNotifications

/// 一条系统通知（M6）：后台获取发现远端新提交、PR 的 CI 跑完、窗口不在前台时长操作完成。
nonisolated struct UGitNotification: Equatable, Sendable {
    enum Kind: String, Sendable {
        case remoteCommits
        case checks
        case operation
    }

    var kind: Kind
    var title: String
    var body: String
    /// 点通知时打开的仓库。
    var repositoryPath: String
    /// 点通知时选中的 PR（CI 通知）。
    var pullRequestNumber: Int?
    /// 同一件事只留最新一条（系统按 identifier 替换）。
    var identifier: String

    static let pathKey = "repositoryPath"
    static let pullRequestKey = "pullRequest"

    var userInfo: [String: Any] {
        var info: [String: Any] = [Self.pathKey: repositoryPath]
        if let pullRequestNumber { info[Self.pullRequestKey] = pullRequestNumber }
        return info
    }

    /// 点击后要去哪：仓库 + 可选的 PR。
    struct Route: Equatable, Sendable {
        var repositoryPath: String
        var pullRequestNumber: Int?

        init?(userInfo: [AnyHashable: Any]) {
            guard let path = userInfo[UGitNotification.pathKey] as? String else { return nil }
            repositoryPath = path
            pullRequestNumber = userInfo[UGitNotification.pullRequestKey] as? Int
        }

        init(repositoryPath: String, pullRequestNumber: Int?) {
            self.repositoryPath = repositoryPath
            self.pullRequestNumber = pullRequestNumber
        }
    }
}

/// 发通知的那一层：App 里是 `UNUserNotificationCenter`；测试换成只记录的假实现，**不**真的请求系统授权。
protocol NotificationSending: AnyObject {
    /// 请求（或查询已有的）授权；`true` = 可以发。
    func requestAuthorization() async -> Bool
    func deliver(_ notification: UGitNotification)
}

/// 通知偏好（设置 ▸ 通用），全部缺键 = 开。
nonisolated enum NotificationSettings {
    static func isEnabled(_ kind: UGitNotification.Kind, defaults: UserDefaults) -> Bool {
        guard bool(DefaultsKey.notificationsEnabled, defaults) else { return false }
        return switch kind {
        case .remoteCommits: bool(DefaultsKey.notifyRemoteCommits, defaults)
        case .checks: bool(DefaultsKey.notifyChecks, defaults)
        case .operation: bool(DefaultsKey.notifyLongOperations, defaults)
        }
    }

    private static func bool(_ key: String, _ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// 长操作的门槛：跑了这么久、且窗口不在前台才通知。
    static let longOperationThreshold: Duration = .seconds(5)
}

/// 全 App 一份：按偏好过滤、首次真要发时请求授权（被拒后本次运行不再问）、交给发送层。
@Observable
final class AppNotifier {
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let sender: any NotificationSending
    /// App 在不在前台（长操作通知只在后台时发）。测试可替换。
    @ObservationIgnored var isAppActive: () -> Bool = { NSApp?.isActive ?? true }
    /// 授权结果（nil = 还没问过）。设置页显示「系统设置里关掉了」。
    private(set) var authorized: Bool?
    @ObservationIgnored private var authorizationTask: Task<Bool, Never>?

    private static let log = Logger(subsystem: "com.uozi.uGit", category: "notifications")

    init(sender: any NotificationSending, defaults: UserDefaults = .standard) {
        self.sender = sender
        self.defaults = defaults
    }

    func isEnabled(_ kind: UGitNotification.Kind) -> Bool {
        NotificationSettings.isEnabled(kind, defaults: defaults)
    }

    /// 按偏好发一条。授权只问一次（并发的几条共用同一次请求）。
    func post(_ notification: UGitNotification) {
        guard isEnabled(notification.kind) else { return }
        Task { [weak self] in
            guard let self, await self.ensureAuthorized() else { return }
            Self.log.info("post \(notification.kind.rawValue, privacy: .public): \(notification.title, privacy: .public)")
            self.sender.deliver(notification)
        }
    }

    /// 设置页打开开关时主动问一次授权。
    @discardableResult
    func ensureAuthorized() async -> Bool {
        if let authorized { return authorized }
        if let authorizationTask { return await authorizationTask.value }
        let sender = sender
        let task = Task { await sender.requestAuthorization() }
        authorizationTask = task
        let granted = await task.value
        authorized = granted
        authorizationTask = nil
        return granted
    }

    /// 长操作结束：跑得够久、窗口不在前台才通知。
    func operationFinished(repositoryPath: String, repositoryName: String, title: String, outcome: OperationCompletion, duration: Duration) {
        guard duration >= NotificationSettings.longOperationThreshold, !isAppActive() else { return }
        let action = title.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        let body: String = switch outcome {
        case .succeeded: String(localized: "\(action)：已完成")
        case .failed: String(localized: "\(action)：失败，返回 uGit 查看原因")
        case .cancelled: String(localized: "\(action)：已取消")
        }
        post(UGitNotification(kind: .operation, title: repositoryName, body: body, repositoryPath: repositoryPath,
                              pullRequestNumber: nil, identifier: "operation:\(repositoryPath)"))
    }
}

/// 真实的系统通知中心。点通知 → `onActivate`（打开仓库 / PR）。
final class UserNotificationSender: NSObject, NotificationSending, UNUserNotificationCenterDelegate {
    var onActivate: (UGitNotification.Route) -> Void = { _ in }

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .denied: return false
        default: return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
    }

    func deliver(_ notification: UGitNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.userInfo = notification.userInfo
        content.threadIdentifier = notification.repositoryPath
        let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        guard let route = UGitNotification.Route(userInfo: userInfo) else { return }
        await MainActor.run { self.onActivate(route) }
    }
}

/// 测试与测试宿主用：只记录，不碰系统通知中心。
final class RecordingNotificationSender: NotificationSending {
    var granted = true
    private(set) var authorizationRequests = 0
    private(set) var delivered: [UGitNotification] = []

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return granted
    }

    func deliver(_ notification: UGitNotification) {
        delivered.append(notification)
    }
}
