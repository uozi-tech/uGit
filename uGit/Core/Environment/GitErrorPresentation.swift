import Foundation
import GitKit

/// 把 GitKit 的错误翻成给用户看的中文提示。GitKit 本身不做本地化，文案统一放在 App 侧。
nonisolated enum GitErrorPresentation {
    static func message(for error: any Error) -> String {
        if let configError = error as? GitConfigSaveError {
            return message(for: configError)
        }
        if error is GitIdentityMissing {
            return identityUnknownMessage
        }
        guard let gitError = error as? GitError else {
            return error.localizedDescription
        }
        switch gitError {
        case .executableNotFound(let url):
            return String(localized: "找不到 git：\(url.path)")
        case .launchFailed(let detail):
            return String(localized: "无法启动 git：\(detail)")
        case .timedOut:
            return String(localized: "git 命令超时")
        case .outputTooLarge:
            // 只有限定了输出大小的调用（给 tolo 的命令行）会遇到，界面不用。
            return gitError.description
        case .commandFailed(let failure):
            return message(for: failure)
        }
    }

    /// 本地配置保存失败。
    static func message(for error: GitConfigSaveError) -> String {
        switch error {
        case .invalid(let detail):
            return String(localized: "配置有语法错误，未保存（原文件未改动）。按 git 的提示修正对应的行后再保存：\(detail)")
        case .modifiedExternally:
            return String(localized: "配置文件在打开后被其他程序修改过，为避免覆盖这些修改，本次未保存。请重新载入后再编辑，或先复制草稿再重新载入。")
        }
    }

    /// 带原始输出区的提示框（写操作失败、克隆 / 新建仓库失败）用的说明 + 输出。
    ///
    /// 归类不了的失败（hook 拒绝提交最常见）输出有多行时，说明只写一句，整段输出进下面的等宽输出区（保留 hook 的颜色）；
    /// 单行的照旧直接当说明。只有一句话、没有输出区的地方仍用 `message(for:)`。
    static func alertText(for error: any Error) -> (message: String, detail: String?) {
        var message = message(for: error)
        if let failure = (error as? GitError)?.commandFailure, failure.reason == .generic,
           plainOutput(failure.stderr).contains("\n") {
            message = String(localized: "git 命令失败（退出码 \(Int(failure.exitCode))），输出如下。")
        }
        return (message, outputDetail(for: error, message: message))
    }

    /// 提示框里「git 原始输出」那一块：stderr 原文，保留 hook 的 ANSI 颜色（界面经 `TerminalOutputText` 着色，
    /// 复制和比较用 `plainOutput`）。没有输出、或整理后和说明一字不差（`generic` 直接拿 stderr 当说明）时为 nil，
    /// 免得同一段话出现两次。
    static func outputDetail(for error: any Error, message: String) -> String? {
        guard let stderr = (error as? GitError)?.commandFailure?.stderr else { return nil }
        let plain = plainOutput(stderr)
        guard !plain.isEmpty, plain != message else { return nil }
        return stderr
    }

    /// git / hook 输出整理成纯文本：去掉 ANSI 颜色等控制序列，`\r` 刷新的进度只留最终状态，去掉首尾空白。
    static func plainOutput(_ raw: String) -> String {
        TerminalTranscript.plainText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// git 报「锁文件已存在」时，从 stderr 里取出锁文件路径（`Unable to create '/x/.git/index.lock': File exists.`）。
    static func lockFilePath(in stderr: String) -> String? {
        guard let match = stderr.firstMatch(of: /'([^']+\.lock)'/) else { return nil }
        return String(match.1)
    }

    /// 没配 `user.name` / `user.email`（提交前检查拦下，或 git 报「Please tell me who you are」）。
    static let identityUnknownMessage = String(
        localized: "还没有设置 git 身份（user.name 与 user.email），提交需要署名。设置后重试，或到「设置 › Git › Git 身份」修改。"
    )

    /// `/usr/bin/git` 垫片在没装 Command Line Tools 时的提示。
    static let developerToolsMissingMessage = String(
        localized: "没有安装 Xcode Command Line Tools，系统自带的 git 无法运行。请在终端执行 xcode-select --install，或在设置里改用 Homebrew 的 git。"
    )

    static func message(for failure: GitCommandFailure) -> String {
        switch failure.reason {
        case .notARepository:
            return String(localized: "不是 Git 仓库：目录可能已被移动或删除。可在仓库菜单中选择「从列表移除」，或重新添加它的新位置。")
        case .badRevision:
            return String(localized: "找不到指定的提交或分支")
        case .noCommitsYet:
            return String(localized: "当前分支还没有任何提交")
        case .authenticationFailed:
            return String(localized: "远端认证失败：令牌或密码错误、已过期，或没有该仓库的权限。到「设置 › 账号」检查对应主机的令牌，或在下次弹窗时重新输入密码。")
        case .lockFileExists:
            return String(localized: "仓库被另一个 git 进程锁定（index.lock 等锁文件已存在）。请等待其他 git 操作结束后重试；如确认没有 git 在运行（编辑器插件、终端），可删除锁文件。")
        case .developerToolsMissing:
            return developerToolsMissingMessage
        case .branchNotFullyMerged:
            return String(localized: "分支有未合并的提交，需要强制删除")
        case .pushRejected:
            return String(localized: "推送被远端拒绝：远端有本地没有的提交，请先拉取再推送")
        case .localChangesWouldBeOverwritten:
            return String(localized: "工作区里未提交的改动会被覆盖，请先提交或储藏")
        case .nothingToCommit:
            return String(localized: "没有可提交的内容")
        case .identityUnknown:
            return identityUnknownMessage
        case .generic:
            let detail = plainOutput(failure.stderr)
            return detail.isEmpty ? String(localized: "git 命令失败（退出码 \(Int(failure.exitCode))）") : detail
        }
    }
}
