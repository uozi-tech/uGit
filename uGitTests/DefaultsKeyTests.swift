import Foundation
import Testing
import UControlKit
@testable import uGit

/// 把 `DefaultsKey` 每个常量的字符串值钉死（照 uTerm `DefaultsKeyTests`）。
///
/// 这些值是已安装用户设置的存储位置：改一个字符就等于把那项设置清零。**这里的期望值不许跟着改**——
/// 真要换键名，得写迁移并保留旧值。
@Suite("偏好键表")
struct DefaultsKeyTests {
    /// (常量, 期望值)。新增常量时在这里补一行；`everyConstantIsPinned` 会数漏没漏。
    private static let pinned: [(actual: String, expected: String)] = [
        (DefaultsKey.backgroundFetchEnabled, "backgroundFetchEnabled"),
        (DefaultsKey.backgroundFetchMinutes, "backgroundFetchMinutes"),
        (DefaultsKey.gitExecutablePath, "gitExecutablePath"),
        (DefaultsKey.settingsTab, "settingsTab"),
        (DefaultsKey.pushFollowTags, "push.followTags"),
        (DefaultsKey.integrationEditor, "integrations.editor"),
        (DefaultsKey.integrationTerminal, "integrations.terminal"),
        (DefaultsKey.commitSignoff, "commit.signoff"),
        (DefaultsKey.notificationsEnabled, "notifications.enabled"),
        (DefaultsKey.notifyRemoteCommits, "notifications.remoteCommits"),
        (DefaultsKey.notifyChecks, "notifications.checks"),
        (DefaultsKey.notifyLongOperations, "notifications.longOperations"),
        (DefaultsKey.aiSelectedProviderID, "ai.selectedProviderID"),
        (DefaultsKey.aiSelectedModel, "ai.selectedModel"),
        (DefaultsKey.aiCommitMessagePrompt, "ai.commitMessagePrompt"),
        (DefaultsKey.agentReadOnlyRepositories, "agent.readOnlyRepositories"),
        (DefaultsKey.agentReasoningEffort, "agent.reasoningEffort.v1"),
        (DefaultsKey.controlEnabled, "control.enabled"),
        (DefaultsKey.controlAllowWrites, "control.allowWrites"),
        (DefaultsKey.cleanupAutoApplySafe, "cleanup.autoApplySafe"),
        (DefaultsKey.cleanupBases, "cleanup.baseByRepository"),
        (DefaultsKey.backgroundLaunchAtLogin, "background.launchAtLogin"),
        (DefaultsKey.backgroundAllowOnDemandLaunch, "background.allowOnDemandLaunch"),
        (DefaultsKey.cachedLoginShellPATH, "cachedLoginShellPATH"),
        (DefaultsKey.cloneParentDirectory, "cloneParentDirectory"),
        (DefaultsKey.cloneRemoteProtocol, "cloneRemoteProtocol"),
        (DefaultsKey.newRepositoryParentDirectory, "newRepository.parentDirectory"),
        (DefaultsKey.identityOnboardingDismissed, "onboarding.identityDismissed"),
        (DefaultsKey.hostingAccounts, "hostingAccounts.v1"),
        (DefaultsKey.commitDrafts, "commitDrafts.v1"),
        (DefaultsKey.libraryWorktreeDisplay, "library.worktreeDisplay"),
        (DefaultsKey.diffViewMode, "diff.viewMode"),
        (DefaultsKey.diffWhitespace, "diff.whitespace"),
        (DefaultsKey.diffImageMode, "diff.imageMode"),
        (DefaultsKey.diffSyntaxHighlighting, "diff.syntaxHighlighting"),
        (DefaultsKey.diffTabWidth, "diff.tabWidth"),
        (DefaultsKey.paneWidthChangesList, "paneWidth.changesList"),
        (DefaultsKey.paneWidthHistoryList, "paneWidth.historyList"),
        (DefaultsKey.paneWidthHistoryDetail, "paneWidth.historyDetail"),
        (DefaultsKey.paneWidthBranchesList, "paneWidth.branchesList"),
        (DefaultsKey.paneWidthStashList, "paneWidth.stashList"),
        (DefaultsKey.paneWidthGraphList, "paneWidth.graphList"),
        (DefaultsKey.paneWidthGraphDetail, "paneWidth.graphDetail"),
        (DefaultsKey.paneWidthCommitFiles, "paneWidth.commitFiles"),
        (DefaultsKey.paneWidthWorktreesList, "paneWidth.worktreesList"),
        (DefaultsKey.paneWidthWorktreeCommits, "paneWidth.worktreeCommits"),
        (DefaultsKey.paneWidthWorktreeGraph, "paneWidth.worktreeGraph"),
        (DefaultsKey.paneWidthConfigForm, "paneWidth.configForm"),
        (DefaultsKey.paneWidthCleanupList, "paneWidth.cleanupList"),
        (DefaultsKey.sceneRepositoryPath, "repositoryPath"),
        (DefaultsKey.sceneSection, "section"),
        (DefaultsKey.launchOpenRepository, "UGitOpenRepository"),
        (DefaultsKey.launchInitialSection, "UGitInitialSection"),
        (DefaultsKey.geometryDiagnostics, "UGitGeometryDiagnostics"),
        (DefaultsKey.appleActionOnDoubleClick, "AppleActionOnDoubleClick"),
        (DefaultsKey.appleShowScrollBars, "AppleShowScrollBars"),
    ]

    @Test("每个键的值与钉住的一致")
    func valuesArePinned() {
        for (actual, expected) in Self.pinned {
            #expect(actual == expected)
        }
    }

    @Test("没有两个常量用同一个键")
    func valuesAreUnique() {
        let values = Self.pinned.map(\.expected)
        #expect(Set(values).count == values.count)
    }

    /// 源码里 `static let` 的条数 == 钉住的条数：新加常量忘了补到上面会在这里红。
    @Test("表里每个常量都钉住了")
    func everyConstantIsPinned() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("uGit/Core/Preferences/DefaultsKey.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let declared = source.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("static let ") }
        #expect(declared.count == Self.pinned.count, "DefaultsKey 有 \(declared.count) 个常量，钉住了 \(Self.pinned.count) 个")
    }

    /// 旧常量名保留成别名：设置页等处还在引用，值必须与表里一致。
    @Test("各类型上的旧常量是表的别名")
    func legacyAliases() {
        #expect(BackgroundFetchSettings.enabledKey == DefaultsKey.backgroundFetchEnabled)
        #expect(BackgroundFetchSettings.intervalKey == DefaultsKey.backgroundFetchMinutes)
        #expect(GitEnvironment.customPathKey == DefaultsKey.gitExecutablePath)
        #expect(GitEnvironment.cachedShellPathKey == DefaultsKey.cachedLoginShellPATH)
        #expect(CloneModel.parentDirectoryKey == DefaultsKey.cloneParentDirectory)
        #expect(CloneRemoteProtocol.defaultsKey == DefaultsKey.cloneRemoteProtocol)
        #expect(NewRepositoryModel.parentDirectoryKey == DefaultsKey.newRepositoryParentDirectory)
        #expect(AccountStore.defaultsKey == DefaultsKey.hostingAccounts)
        #expect(SettingsRoot.tabKey == DefaultsKey.settingsTab)
        #expect(RepositoryLibrary.worktreeDisplayKey == DefaultsKey.libraryWorktreeDisplay)
        for pane in PaneWidth.allCases {
            #expect(pane.defaultsKey == "paneWidth.\(pane.rawValue)")
        }
        #expect(AIServices.Keys.providerID == DefaultsKey.aiSelectedProviderID)
        #expect(AIServices.Keys.model == DefaultsKey.aiSelectedModel)
        #expect(AIServices.Keys.commitPrompt == DefaultsKey.aiCommitMessagePrompt)
        #expect(RepositoryAccess.key == DefaultsKey.agentReadOnlyRepositories)
        #expect(ControlProtocol.defaultsKeys.enabled == DefaultsKey.controlEnabled)
        #expect(ControlProtocol.defaultsKeys.allowMutations == DefaultsKey.controlAllowWrites)
        // 这两个键由 UControlKit 读写；表里记一份是为了与 `scripts/ugitctl` 对账、防止被别处占用。
        #expect(BackgroundServiceSettings.Keys.launchAtLogin == DefaultsKey.backgroundLaunchAtLogin)
        #expect(BackgroundServiceSettings.Keys.allowOnDemandLaunch == DefaultsKey.backgroundAllowOnDemandLaunch)
    }
}
