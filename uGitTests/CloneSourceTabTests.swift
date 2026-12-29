import Foundation
import HostingKit
import Testing
@testable import uGit

/// 克隆弹窗接上 M3 的托管仓库选择器（GitHub / Gitea 页签）。
@Suite("克隆弹窗的托管仓库页签")
@MainActor
struct CloneSourceTabTests {
    private func selection(ssh: String?) -> HostedRepositorySelection {
        let repository = HostingRepository(
            owner: HostingUser(id: 1, login: "team"),
            name: "app",
            cloneURL: URL(string: "https://git.example.com:3000/team/app.git"),
            sshURL: ssh
        )
        return HostedRepositorySelection(
            repository: repository,
            account: HostingAccount(endpoint: .gitea("https://git.example.com:3000")!, login: "jacky", id: 1, token: "t"),
            cloneURL: repository.cloneURL!,
            sshURL: ssh
        )
    }

    @Test("页签顺序：URL、GitHub、Gitea；选择器按平台分开")
    func tabs() {
        let tabs = CloneSourceTabs.all
        #expect(tabs.map(\.id) == ["url", "github", "gitea"])
        #expect(HostedCloneSourceTab.gitHub.scope == .gitHub)
        #expect(HostedCloneSourceTab.gitea.scope == .gitea)
    }

    @Test("地址按偏好：默认 HTTPS；SSH 用平台给的 ssh 地址，没给时退回 HTTPS")
    func remoteURLPreference() {
        let both = selection(ssh: "ssh://git@git.example.com:2222/team/app.git")
        #expect(both.remoteURL(preferring: .https) == "https://git.example.com:3000/team/app.git")
        #expect(both.remoteURL(preferring: .ssh) == "ssh://git@git.example.com:2222/team/app.git")
        #expect(selection(ssh: nil).remoteURL(preferring: .ssh) == "https://git.example.com:3000/team/app.git")
        #expect(selection(ssh: "").remoteURL(preferring: .ssh) == "https://git.example.com:3000/team/app.git")
    }

    @Test("选中仓库后填进 CloneModel：地址 + 文件夹名（覆盖之前手改过的名字）")
    func chooseFillsModel() {
        let model = CloneModel(
            environment: GitEnvironment(defaults: UserDefaults(suiteName: "uGitTests-\(UUID().uuidString)")!),
            credentials: CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil),
            windowID: nil
        )
        model.folderName = "mine"
        model.folderNameEdited = true
        let picked = selection(ssh: "git@git.example.com:team/app.git")
        model.choose(url: picked.remoteURL(preferring: .ssh), suggestedName: picked.repository.name)
        #expect(model.url == "git@git.example.com:team/app.git")
        #expect(model.folderName == "app")
        #expect(!model.folderNameEdited)
    }
}
