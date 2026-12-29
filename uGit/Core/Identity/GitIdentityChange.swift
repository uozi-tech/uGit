import Foundation

extension Notification.Name {
    /// 在 uGit 里改了 git 身份（设置 › Git 身份、「设置 git 身份」弹窗、配置页保存了仓库的 `.git/config`）。
    /// 提交框的提交者头像与署名据此重读；App 外用 `git config` 改的，回到 App（激活）时再读一次。
    static let gitIdentityDidChange = Notification.Name("com.uozi.uGit.gitIdentityDidChange")
}
