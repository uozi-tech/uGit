import Foundation
import UControlKit

/// uGit 内置的技能与安装身份。安装 / 对齐 / 设置页模型都在 UControlKit（`SkillInstaller`、`SkillManagerModel`、
/// `SkillReconciler`）。
///
/// **真值源是仓库文件**：`skills/ugit/`（`SKILL.md` 与 `references/*.md`）与 `scripts/ugitctl`。构建期的
/// 「Copy ugitctl CLI and Skills」阶段把它们拷进 `uGit.app/Contents/Resources/Skills/ugit/`（另带 `bin/ugitctl`），
/// 安装只是在 `~/.{claude,codex,cursor,codebuddy}/skills/ugit` 建一条直接指向包内的符号链接。
/// uGit 不开沙盒，用不着 home-relative 例外 entitlement。
nonisolated enum UGitSkills {
    static let uGit = SkillDefinition(slug: "ugit", displayName: "uGit")

    /// 必须与仓库 `skills/` 下的目录一一对应（`SkillCatalogTests` 校验）。
    static let catalog = SkillCatalog(
        appName: "uGit",
        managedDirectoryName: "uGit",
        skills: [uGit],
        requiresHomeRelativeEntitlement: false
    )
}
