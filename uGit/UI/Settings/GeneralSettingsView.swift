import SwiftUI
import UDesignKit

/// 设置 › 通用：后台自动获取、推送、通知（版本与自动更新在「关于」页）。
struct GeneralSettingsView: View {
    var notifier: AppNotifier? = nil
    @AppStorage(BackgroundFetchSettings.enabledKey) private var backgroundFetch = true
    @AppStorage(BackgroundFetchSettings.intervalKey) private var fetchMinutes = BackgroundFetchSettings.defaultMinutes
    @AppStorage(DefaultsKey.pushFollowTags) private var pushFollowTags = false
    @AppStorage(DefaultsKey.notificationsEnabled) private var notifications = true
    @AppStorage(DefaultsKey.notifyRemoteCommits) private var notifyRemoteCommits = true
    @AppStorage(DefaultsKey.notifyChecks) private var notifyChecks = true
    @AppStorage(DefaultsKey.notifyLongOperations) private var notifyLongOperations = true

    var body: some View {
        SettingsPage(tracking: [backgroundFetch, fetchMinutes, pushFollowTags, notifications, notifyRemoteCommits, notifyChecks, notifyLongOperations],
                     make: makePage)
    }

    private func makePage() -> SettingsPageView {
        let fetch = UDToggleView { backgroundFetch = $0 }
        let interval = UDPickerView(selection: fetchMinutes, options: BackgroundFetchSettings.intervalChoices.map { ($0, String(localized: "\($0) 分钟")) },
                                    menuAlignment: .trailing) { fetchMinutes = $0 }
        let intervalRow = UDSettingsRowView(String(localized: "间隔"), isNested: true, trailing: interval)
        let followTags = UDToggleView { pushFollowTags = $0 }
        let notify = UDToggleView { value in
            notifications = value
            if value, let notifier { Task { await notifier.ensureAuthorized() } }
        }
        let notifyRow = UDSettingsRowView(String(localized: "系统通知"), hint: notificationHint, trailing: notify)
        let remote = UDToggleView { notifyRemoteCommits = $0 }
        let checks = UDToggleView { notifyChecks = $0 }
        let long = UDToggleView { notifyLongOperations = $0 }
        let kinds = [
            UDSettingsRowView(String(localized: "远端有新提交"), hint: String(localized: "后台获取发现当前分支的上游有新提交时。"), isNested: true, trailing: remote),
            UDSettingsRowView(String(localized: "PR 检查完成"), hint: String(localized: "打开的 PR 的 CI 从进行中变为失败或通过时。点击通知可直达该 PR。"),
                              isNested: true, trailing: checks),
            UDSettingsRowView(String(localized: "长操作完成"), hint: String(localized: "推送、拉取、改写历史等耗时超过 5 秒的操作，在 uGit 不在前台时完成或失败。"),
                              isNested: true, trailing: long),
        ]
        return SettingsPageView(title: String(localized: "通用"), subtitle: String(localized: "同步与通知"), sections: [
            UDSettingsGroupView(title: String(localized: "同步"), rows: [
                UDSettingsRowView(String(localized: "后台自动获取"),
                                  hint: String(localized: "定时对已打开的仓库执行 git fetch，标题栏及时显示落后的提交。仅使用已保存的凭据，不会弹窗。"), trailing: fetch),
                intervalRow,
            ]),
            UDSettingsGroupView(title: String(localized: "推送"), rows: [
                UDSettingsRowView(String(localized: "推送时包含附注 tag"),
                                  hint: String(localized: "git push --follow-tags：指向本次推送提交的附注 tag 一并推送，轻量 tag 不包含。分支页的 tag 也可单独推送。"),
                                  trailing: followTags),
            ]),
            UDSettingsGroupView(title: String(localized: "通知"), rows: [notifyRow] + kinds),
        ]) {
            fetch.isOn = backgroundFetch
            interval.selection = fetchMinutes
            intervalRow.isHidden = !backgroundFetch
            followTags.isOn = pushFollowTags
            notify.isOn = notifications
            notifyRow.hint = notificationHint
            remote.isOn = notifyRemoteCommits
            checks.isOn = notifyChecks
            long.isOn = notifyLongOperations
            for row in kinds { row.isHidden = !notifications }
        }
    }

    private var notificationHint: String {
        if notifier?.authorized == false {
            return String(localized: "已在「系统设置 › 通知」中关闭 uGit 的通知，需在那里开启后才能收到。")
        }
        return String(localized: "首次发送通知时会请求系统授权；点击通知可打开对应的仓库或 PR。")
    }
}
