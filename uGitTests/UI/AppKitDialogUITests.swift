import AgentProviders
import AppKit
import GitKit
import HostingKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 迁到 AppKit 的弹窗：宽窄窗口、长文案下都不越界、不顶住窗口；回车、esc、按钮走对回调。
    @Suite("AppKit 弹窗")
    struct AppKitDialogs {
        private static let long = "一段很长的说明 a fairly long explanation that has to wrap — "

        private func mount(_ view: some View, width: CGFloat, height: CGFloat = 700) async -> (NSWindow, UDModalView?) {
            let window = await UIProbe.mount(view, size: NSSize(width: width, height: height))
            func find(_ view: NSView) -> UDModalView? { view as? UDModalView ?? view.subviews.lazy.compactMap(find).first }
            _ = await UIProbe.waitUntil { window.contentView.flatMap(find).map { $0.frame.width > 0 } ?? false }
            return (window, window.contentView.flatMap(find))
        }

        private func dialogs() throws -> [(String, AnyView)] {
            let host = GitCredentialHost(scheme: "https", host: "git.example.com", port: 8443)
            let text = String(repeating: Self.long, count: 6)
            func credential(_ kind: CredentialPrompt.Kind) -> AnyView {
                AnyView(CredentialPromptModal(prompt: CredentialPrompt(sessionID: "s", ownerWindowID: nil, kind: kind)) { _ in })
            }
            let identity = GitIdentityPrompt(reason: .newRepository, repository: URL(fileURLWithPath: "/tmp/x"), current: GitIdentity(),
                                             client: GitClient(), onFinish: { _ in })
            identity.name = "名字<"
            identity.email = "a@b"
            return [
                ("确认", AnyView(AppKitConfirmModal(title: text, message: text, confirmTitle: "删除", onCancel: {}, onConfirm: {}))),
                ("失败提示", AnyView(RepositoryAlertModal(alert: RepositoryAlert(title: "推送失败", message: text,
                                                                          detail: String(repeating: text + "\n", count: 30),
                                                                          recovery: .openAccountSettings), onDismiss: {}))),
                ("git 身份", AnyView(GitIdentitySheet(prompt: identity))),
                ("登录", credential(.login(host: host, username: "ada", usernameLocked: false))),
                ("口令", credential(.secret(title: "密钥口令", detail: "/Users/ada/.ssh/" + text))),
                ("主机指纹", credential(.confirmation(String(repeating: text + "\n", count: 20)))),
                ("其他提示", credential(.text(text))),
            ]
        }

        /// 仓库对话框：分支、储藏、工作树、tag、改写历史、外部提交审阅。
        private func repositoryDialogs(_ fixture: UIFixture) async throws -> (RepositoryModel, [(String, AnyView)]) {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            try await fixture.git("branch", "feature/一个名字很长的分支-with-a-really-long-name-that-keeps-going", in: url)
            try "changed\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try "new\n".write(to: url.appendingPathComponent("a-new-untracked-file-with-a-long-name.txt"), atomically: true, encoding: .utf8)
            let model = try await fixture.openRepository(url)
            _ = await UIProbe.waitUntil { model.changes.totalCount == 2 && model.branches.count == 2 }
            let window = fixture.makeWindowModel()
            var commit = CommitFactory.commits(1)[0]
            commit.subject = String(repeating: Self.long, count: 3)
            let branch = try #require(model.branches.first { !$0.isHead })
            let head = try #require(model.headBranch)
            let worktree = GitWorktree(path: url.path + "/一个很深的目录/" + String(repeating: "long-directory/", count: 8) + "wt", lockReason: "")
            func dialog(_ dialog: RepositoryDialog) -> AnyView { AnyView(RepositoryDialogView(window: window, repository: model, dialog: dialog)) }
            func branchDialog(_ dialog: BranchDialog) -> AnyView { AnyView(BranchDialogView(repository: model, dialog: dialog)) }
            var attached = WorktreeDraft()
            attached.mode = .existingBranch
            attached.path = worktree.path
            return (model, [
                ("新建分支", branchDialog(.create(startPoint: nil))),
                ("重命名分支", branchDialog(.rename(branch))),
                ("删除分支", branchDialog(.delete(branch))),
                ("删除当前分支", branchDialog(.delete(head))),
                ("删除多个分支", branchDialog(.deleteMany([branch, head]))),
                ("带走或留下改动", branchDialog(.switchWithChanges(target: .local(branch.name)))),
                ("选分支", branchDialog(.chooseBranch(.merge, preselected: branch))),
                ("基于提交新建分支", dialog(.createBranch(at: commit))),
                ("打 tag", dialog(.createTag(at: commit))),
                ("删除 tag", dialog(.deleteTag(GitTag(name: "v1.0.0", targetSHA: commit.sha, isAnnotated: false, date: nil, subject: "")))),
                ("新建工作树", dialog(.addWorktree(WorktreeDraft()))),
                ("已有分支建工作树", dialog(.addWorktree(attached))),
                ("删除工作树", dialog(.removeWorktree(worktree))),
                ("锁定工作树", dialog(.lockWorktree(worktree))),
                ("移动工作树", dialog(.moveWorktree(worktree))),
                ("编辑提交说明", dialog(.reword(commit))),
                ("压缩提交", dialog(.squash(CommitFactory.commits(4), message: String(repeating: Self.long + "\n", count: 20)))),
                ("拣选", dialog(.cherryPickTo([commit]))),
                ("储藏", AnyView(StashComposerDialog(repository: model, draft: StashDraft(sections: model.changes.sections)))),
            ])
        }

        @Test("仓库对话框在宽窄窗口里都不越界、按钮完整", arguments: [1000, 380])
        func repositoryDialogsAdapt(width: CGFloat) async throws {
            let fixture = try UIFixture()
            let (model, dialogs) = try await repositoryDialogs(fixture)
            defer { model.stop() }
            try await check(dialogs, width: width)
        }

        /// 克隆、登录、PR / Issue、模型服务、清理审阅。
        private func hostingDialogs(_ fixture: UIFixture) async throws -> [(String, AnyView)] {
            let accounts = AccountStore(defaults: fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
            let hosting = HostingServices(accounts: accounts, clientConfiguration: HostingStub().configuration, oauthInfo: nil)
            let signIn = hosting.signIn
            func modal(_ width: CGFloat, _ content: @escaping () -> NSView) -> AnyView { AnyView(AppKitModal(id: 0, width: width, onDismiss: {}, content: content)) }
            func clone(_ tab: String, url: String = "") -> AnyView {
                let model = CloneModel(environment: fixture.environment, credentials: CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil), windowID: nil)
                model.selectedTab = tab
                model.parentDirectory = URL(fileURLWithPath: "/tmp/" + String(repeating: "一个很深的目录/", count: 8))
                model.url = url
                return modal(520) { CloneDialog.content(model: model, hosting: hosting, onDismiss: {}, onFinish: { _ in }) }
            }
            func body(_ status: TitleBodyDialog.Status, accessory: NSView? = nil) -> AnyView {
                modal(TitleBodyDialog.width) {
                    TitleBodyDialog.content(heading: "编辑 #1", titlePlaceholder: "标题", bodyPlaceholder: "正文", title: Self.long,
                                            body: String(repeating: Self.long + "\n", count: 40), accessory: accessory, onEdit: { _, _ in }, status: { status },
                                            onCancel: {}, onSave: {})
                }
            }
            let failed = DialogState(DialogSubmission(error: String(repeating: Self.long, count: 3)))
            let center = CleanupCenter()
            let items = (0..<12).map { CleanupCenter.Item(repositoryPath: "/tmp/repo-\($0 / 6)", repositoryTitle: "repo-\($0 / 6)", item: .surveySample($0)) }
            return [
                ("克隆 URL", clone("url", url: "https://git.example.com/org/repo.git")),
                ("克隆 GitHub", clone("github")),
                ("令牌登录", modal(440) { SignInForm.content(kind: .gitea, initialAddress: "https://git.example.com:3000", signIn: signIn, submission: failed, onClose: {}) }),
                ("设备码登录", modal(440) { GitHubDeviceSignInView(signIn: signIn, onClose: {}, onUseToken: {}) }),
                ("Gitea 登录", modal(460) { GiteaSignInSheet.content(initialAddress: "https://git.example.com:3000", signIn: signIn, onClose: {}, onUseToken: { _ in }) }),
                ("编辑标题正文", body(.init(canSave: true, isSaving: false, error: nil))),
                ("编辑失败", body(.init(canSave: true, isSaving: false, error: Self.long), accessory: HostedFieldsView(Text(Self.long)))),
                ("清理审阅", AnyView(CleanupReviewSheet(center: center, request: .init(id: UUID(), items: items, createdAt: Date())))),
            ]
        }

        @Test("托管、克隆、清理弹窗在宽窄窗口里都不越界、按钮完整", arguments: [1000, 380])
        func hostingDialogsAdapt(width: CGFloat) async throws {
            try await check(hostingDialogs(UIFixture()), width: width)
        }

        @Test("新建 PR、模型服务弹窗在宽窄窗口里都不越界、按钮完整", arguments: [1000, 380])
        func formDialogsAdapt(width: CGFloat) async throws {
            let harness = try await DraftPullRequestTests.Harness()
            defer { harness.model.stop() }
            let context = try #require(harness.hostingModel.context)
            let ai = AIServices.inMemory(defaults: harness.fixture.defaults)
            let target = AISettingsView.EditorTarget(id: UUID(), draft: ProviderDraft(name: Self.long), isNew: true)
            try await check([
                ("新建 PR", AnyView(CreatePullRequestForm(repository: harness.model, model: harness.hostingModel, context: context, onClose: {}))),
                ("模型服务", AnyView(ProviderEditorSheet(ai: ai, target: target, onClose: {}))),
            ], width: width)
        }

        @Test("克隆：填地址带出文件夹名，手改后不再跟；不能克隆时说明原因")
        func cloneFields() async throws {
            let fixture = try UIFixture()
            let model = CloneModel(environment: fixture.environment, credentials: CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil), windowID: nil)
            model.parentDirectory = fixture.scratch
            let (window, modal) = await mount(AppKitModal(id: 0, width: 520, onDismiss: {}) {
                CloneDialog.content(model: model, hosting: nil, onDismiss: {}, onFinish: { _ in })
            }, width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let form = try #require(UIProbe.views(of: DialogFormView.self, in: root).first)
            let fields = UIProbe.views(of: UDTextFieldView.self, in: form)
            #expect(await UIProbe.waitUntil { fields[0].isFocused })
            #expect(!form.confirmButton.isEnabled)
            let address = try #require(UIProbe.editableTextFields(in: fields[0]).first), folder = try #require(UIProbe.editableTextFields(in: fields[1]).first)
            await UIProbe.type("https://git.example.com/org/repo.git", into: address, in: window)
            #expect(await UIProbe.waitUntil { fields[1].text == "repo" && form.confirmButton.isEnabled })
            await UIProbe.type("a/b", into: folder, in: window)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: UDLabel.self, in: form).contains { $0.text == "文件夹名不能包含 /" } })
            #expect(!form.confirmButton.isEnabled && model.folderNameEdited)
        }

        @Test("提交中按钮都不能点，失败后留着输入并说明原因")
        func submissionStates() async throws {
            let status = DialogState(TitleBodyDialog.Status(canSave: true, isSaving: false, error: nil))
            var saved = 0
            let (window, modal) = await mount(AppKitModal(id: 0, width: 600, onDismiss: {}) {
                TitleBodyDialog.content(heading: "编辑", titlePlaceholder: "", bodyPlaceholder: "", title: "原标题", body: "", onEdit: { _, _ in },
                                        status: { status.value }, onCancel: {}, onSave: { saved += 1 })
            }, width: 900)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let form = try #require(UIProbe.views(of: DialogFormView.self, in: root).first)
            let cancel = try #require(UIProbe.views(of: UDButtonView.self, in: form).first { $0.title == "取消" })
            form.confirmButton.performClick(nil)
            #expect(saved == 1)
            status.value.isSaving = true
            #expect(await UIProbe.waitUntil { form.confirmButton.isLoading && !form.confirmButton.isEnabled && !cancel.isEnabled })
            #expect(form.confirmButton.title == "正在保存…")
            status.value = .init(canSave: true, isSaving: false, error: "网络断了")
            #expect(await UIProbe.waitUntil { form.confirmButton.isEnabled && cancel.isEnabled })
            #expect(UIProbe.views(of: UDLabel.self, in: form).contains { $0.text == "保存失败：网络断了" && !$0.isHidden })
            #expect(UIProbe.views(of: UDTextFieldView.self, in: form).first?.text == "原标题")
        }

        @Test("清理审阅：确认后换成进度，做完换成结果；一项都没勾时不能清理")
        func cleanupReviewPhases() async throws {
            let center = CleanupCenter()
            let items = (0..<2).map { CleanupCenter.Item(repositoryPath: "/tmp/repo", repositoryTitle: "repo", item: .surveySample($0)) }
            let request = CleanupCenter.Request(id: UUID(), items: items, createdAt: Date())
            let waiting = Task { await center.submit(request, timeout: .seconds(60)) }
            #expect(await UIProbe.waitUntil { !center.pending.isEmpty })
            let (window, modal) = await mount(CleanupReviewSheet(center: center, request: request), width: 900)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let view = try #require(UIProbe.views(of: CleanupReviewView.self, in: root).first)
            func button(_ title: String) -> UDButtonView? { UIProbe.views(of: UDButtonView.self, in: view).first { $0.title == title && !$0.isHidden } }
            view.confirmButton.performClick(nil)
            #expect(await waiting.value == .approved(Set(items.map(\.id))))
            #expect(await UIProbe.waitUntil { button("清理") == nil && button("取消") != nil })
            center.complete(request.id, results: [])
            #expect(await UIProbe.waitUntil { button("完成") != nil && button("取消") == nil })
            button("完成")?.performClick(nil)
            #expect(center.sessions.isEmpty)
        }

        @Test("宽窄窗口、长文案：不越界、按钮完整、卡片在窗口里", arguments: [1100, 360])
        func adapts(width: CGFloat) async throws {
            try await check(dialogs(), width: width)
        }

        private func check(_ dialogs: [(String, AnyView)], width: CGFloat) async throws {
            for (name, view) in dialogs {
                let (window, modal) = await mount(view, width: width)
                defer { UIProbe.close(window) }
                let card = try #require(modal?.subviews.first, "\(name) 没有弹出")
                let inset = UD.ModalCard.windowInset
                #expect(await UIProbe.waitUntil { LayoutAssertions.problems(in: card).isEmpty },
                        "\(name)：\(LayoutAssertions.problems(in: card).joined(separator: "\n"))")
                #expect(abs((window.contentView?.frame.width ?? 0) - width) < 1, "\(name) 顶住了窗口")
                #expect(card.frame.minX >= inset - 1 && card.frame.maxX <= width - inset + 1, "\(name) 贴到窗口边：\(card.frame)")
                #expect(card.frame.minY >= inset - 1 && card.frame.maxY <= 700 - inset + 1, "\(name) 超出窗口高：\(card.frame)")
            }
        }

        @Test("窗口很矮时压矮命令输出，按钮仍看得见")
        func shortWindowKeepsButtonsVisible() async throws {
            let alert = RepositoryAlert(title: "推送失败", message: "原因", detail: String(repeating: "error: something\n", count: 60))
            let (window, modal) = await mount(RepositoryAlertModal(alert: alert, onDismiss: {}), width: 700, height: 300)
            defer { UIProbe.close(window) }
            let card = try #require(modal?.subviews.first)
            let ok = try #require(UIProbe.views(of: UDButtonView.self, in: card).first { $0.title == "好" })
            #expect(await UIProbe.waitUntil { card.bounds.contains(ok.convert(ok.bounds, to: card)) }, "按钮被顶到卡片外：\(ok.convert(ok.bounds, to: card))")
            #expect(ok.visibleRect.height > 30)
        }

        @Test("新建分支：名字不合法时说明原因、回车不提交；改对后创建并切换")
        func createBranch() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            model.branchDialog = .create(startPoint: nil)
            let (window, modal) = await mount(BranchDialogView(repository: model, dialog: .create(startPoint: nil)), width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let name = try #require(UIProbe.views(of: UDTextFieldView.self, in: root).first)
            let form = try #require(UIProbe.views(of: DialogFormView.self, in: root).first)
            #expect(await UIProbe.waitUntil { name.isFocused })
            #expect(!form.confirmButton.isEnabled)
            let input = try #require(UIProbe.editableTextFields(in: root).first)
            await UIProbe.type("a..b", into: input, in: window)
            #expect(name.errorMessage == "分支名不合法")
            await UIProbe.pressReturn(in: input, in: window)
            #expect(model.branchDialog != nil)
            await UIProbe.type("feature/ok", into: input, in: window)
            #expect(name.errorMessage == nil && form.confirmButton.isEnabled)
            await UIProbe.pressReturn(in: input, in: window)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.branchDialog == nil && model.currentBranchName == "feature/ok" })
        }

        @Test("新建工作树：换模式换输入项，目录跟着分支名走，手改过就不再跟")
        func worktreeModes() async throws {
            let fixture = try UIFixture()
            let (model, _) = try await repositoryDialogs(fixture)
            defer { model.stop() }
            let (window, modal) = await mount(RepositoryDialogView(window: fixture.makeWindowModel(), repository: model, dialog: .addWorktree(WorktreeDraft())), width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            func field(_ label: String) -> UDTextFieldView? { UIProbe.views(of: UDTextFieldView.self, in: root).first { $0.label == label && !$0.isHidden } }
            let branch = try #require(field("分支名")), path = try #require(field("目录"))
            let input = try #require(UIProbe.editableTextFields(in: branch).first)
            await UIProbe.type("feature/x", into: input, in: window)
            #expect(await UIProbe.waitUntil { path.text == model.defaultWorktreePath(for: "feature/x") })
            let pathInput = try #require(UIProbe.editableTextFields(in: path).first)
            await UIProbe.type("/tmp/custom", into: pathInput, in: window)
            await UIProbe.type("feature/y", into: input, in: window)
            #expect(path.text == "/tmp/custom")

            let detached = try #require(UIProbe.views(of: NSButton.self, in: root).first { $0.title == "分离检出" })
            detached.performClick(nil)
            #expect(await UIProbe.waitUntil { field("分支名") == nil && field("提交或引用（留空为当前 HEAD）") != nil })
        }

        @Test("登录弹窗：填完才能继续，回车提交，用户名去掉首尾空格")
        func credentialLogin() async throws {
            var responses: [CredentialPromptResponse] = []
            let host = GitCredentialHost(scheme: "https", host: "git.example.com")
            let prompt = CredentialPrompt(sessionID: "s", ownerWindowID: nil, kind: .login(host: host, username: nil, usernameLocked: false))
            let (window, modal) = await mount(CredentialPromptModal(prompt: prompt) { responses.append($0) }, width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let fields = UIProbe.views(of: UDTextFieldView.self, in: root)
            #expect(await UIProbe.waitUntil { fields.first?.isFocused == true })
            let submit = try #require(UIProbe.views(of: UDButtonView.self, in: root).first { $0.title == "继续" })
            #expect(!submit.isEnabled)
            fields[0].onSubmit?()
            #expect(responses.isEmpty)

            let inputs = UIProbe.editableTextFields(in: root)
            await UIProbe.type(" ada ", into: inputs[0], in: window)
            await UIProbe.type("token", into: inputs[1], in: window)
            #expect(submit.isEnabled)
            fields[1].onSubmit?()
            #expect(responses == [.login(username: "ada", password: "token", save: true)])
        }

        @Test("失败提示没有输入框：回车关掉，焦点不留在底下的列表")
        func alertReturn() async throws {
            var dismissed = 0
            let (window, modal) = await mount(RepositoryAlertModal(alert: RepositoryAlert(title: "失败", message: "原因"), onDismiss: { dismissed += 1 }),
                                              width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            #expect(await UIProbe.waitUntil { window.firstResponder === root })
            root.keyDown(with: UIProbe.keyEvent(UIProbe.Key.returnKey, characters: "\r", in: window))
            #expect(dismissed == 1)
            await UIProbe.press(UIProbe.Key.escape, in: window)
            #expect(dismissed == 2)
        }

        @Test("git 身份：改栏目写进模型，校验提示跟着变")
        func identity() async throws {
            let prompt = GitIdentityPrompt(reason: .beforeCommit, repository: URL(fileURLWithPath: "/tmp/x"), current: GitIdentity(),
                                           client: GitClient(), onFinish: { _ in })
            let (window, modal) = await mount(GitIdentitySheet(prompt: prompt), width: 800)
            defer { UIProbe.close(window) }
            let root = try #require(modal)
            let form = try #require(UIProbe.views(of: GitIdentityFormView.self, in: root).first)
            #expect(form.saveButton.title == "保存并提交")
            let inputs = UIProbe.editableTextFields(in: root)
            await UIProbe.type("Ada", into: inputs[0], in: window)
            await UIProbe.type("nope", into: inputs[1], in: window)
            #expect(prompt.name == "Ada")
            #expect(await UIProbe.waitUntil { UIProbe.views(of: UDLabel.self, in: root).contains { $0.text == "邮箱格式不正确" } })
            #expect(!form.saveButton.isEnabled)
            prompt.email = "ada@example.com"
            #expect(await UIProbe.waitUntil { form.saveButton.isEnabled && form.emailField.text == "ada@example.com" })
        }
    }
}
