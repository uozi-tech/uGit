import AppKit
import SwiftUI
import UControlKit
import UControlKitUI
import UDesignKit

/// 设置 › 命令行与技能。三段（命令行接口 / 后台服务 / AI 技能）由 UControlKitUI 的 `UControlSettingsSectionsView`
/// 画，与 uTerm / uTable 同一套样式；这里只给 uGit 的文案与状态。打开这一页时 `SkillManagerModel.load()`
/// 会再对齐一次技能链接（启动时 `SkillReconciler` 已经对过一次）。
struct CLISettingsView: View {
    let control: ControlGateSettings
    let background: BackgroundServiceSettings
    /// App 里由 `AppServices` 持有（`UGitSkills.catalog` 的真实安装器）；测试注入临时 home 的安装器。
    let skills: SkillManagerModel
    var cleanup: CleanupSettings? = nil

    var body: some View {
        SettingsPage(make: makePage)
    }

    private func makePage() -> SettingsPageView {
        var sections: [NSView] = [
            UControlSettingsSectionsView(copy: Self.copy, control: control, socketPath: ControlProtocol.socketURL.path, background: background, skills: skills),
        ]
        let autoApply = UDToggleView { [cleanup] in cleanup?.autoApplySafe = $0 }
        if cleanup != nil {
            sections.append(UDSettingsGroupView(
                title: String(localized: "清理分支与工作树"),
                rows: [UDSettingsRowView(String(localized: "允许命令行直接清理「可清理」项"),
                                         hint: String(localized: "只含「可清理」项（内容都已在主分支）时不再弹出审阅；含「需确认」项时仍然弹出。"), trailing: autoApply)],
                footer: String(localized: "AI 工具经 ugitctl cleanup apply 清理时，默认每次都在 uGit 中弹出清理审阅请你确认。删除的分支可以在清理记录里恢复，工作树里没提交的改动会先归档。")))
        }
        return SettingsPageView(
            title: String(localized: "命令行与技能"),
            subtitle: String(localized: "让 Claude Code、Codex 等 AI 工具经 ugitctl 使用 uGit：查看仓库、PR 与 CI，生成提交说明，提交前在 uGit 中请你确认。"),
            sections: sections
        ) { [cleanup] in autoApply.isOn = cleanup?.autoApplySafe ?? false }
    }

    static let copy = CLISettingsCopy(
        interface: .init(
            title: String(localized: "命令行接口"),
            footer: nil,
            enableLabel: String(localized: "启用命令行接口"),
            enableHint: String(localized: "本机的 AI 工具可以经 uGit 读取已管理的仓库、账号对应的 PR 与 CI，并用你配置的模型生成提交说明。令牌与 API Key 不会离开 uGit。"),
            mutationsLabel: String(localized: "允许命令行写入"),
            mutationsHint: String(localized: "允许新建 PR 与「交由 uGit 审阅后提交」。提交前始终在窗口中请你确认；设为只读的仓库一律拒绝。"),
            socketLabel: String(localized: "接口地址"),
            copyButton: String(localized: "复制"),
            copiedButton: String(localized: "已复制")
        ),
        background: .init(
            title: String(localized: "后台服务"),
            footer: String(localized: "后台实例不打开窗口，也不显示 Dock 图标；收到审阅请求时会显示窗口请你确认。"),
            launchAtLoginLabel: String(localized: "登录后在后台启动"),
            launchAtLoginHint: String(localized: "登录 macOS 后启动 uGit 的本机服务"),
            onDemandLabel: String(localized: "允许 CLI 按需启动"),
            onDemandHint: String(localized: "uGit 未运行时，ugitctl 可以静默启动一个后台实例并等待接口就绪"),
            approvalPending: String(localized: "等待系统批准：在「系统设置 › 通用 › 登录项与扩展」里允许 uGit 在后台运行。"),
            notRegistered: String(localized: "「登录后在后台启动」尚未注册，或系统尚未识别该组件。开启后会重新向系统注册。")
        ),
        skills: .init(
            title: String(localized: "AI 技能"),
            footer: String(localized: "安装会在该工具的 skills 目录中创建符号链接，指向 uGit.app 内的 ugit 技能与 ugitctl 客户端；uGit 升级后技能内容随之更新。移动 uGit.app 后，下次启动会自动更新链接（仅限安装在「应用程序」中的副本）。"),
            detecting: String(localized: "正在检测本机的 AI 命令行工具…"),
            noTools: String(localized: "没有检测到 Claude、Codex、Cursor 或 CodeBuddy 的命令行配置目录（~/.claude、~/.codex、~/.cursor、~/.codebuddy）。安装其中之一后回到此处即可安装技能。"),
            installButton: String(localized: "安装"),
            uninstallButton: String(localized: "卸载"),
            statusLabels: .init(notInstalled: String(localized: "未安装"), installed: String(localized: "已安装"),
                                brokenLink: String(localized: "需修复"), conflict: String(localized: "冲突")),
            statusHints: .init(
                notInstalled: String(localized: "尚未安装"),
                installed: String(localized: "技能已安装，可直接在对话里使用"),
                brokenLink: String(localized: "链接指向旧位置或技能缺失，点击「安装」即可修复"),
                conflict: String(localized: "目标位置被占用")
            )
        )
    )
}
