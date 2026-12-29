import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 发布本地仓库（还没有任何 remote）到 GitHub / Gitea：选账号与归属（个人或组织）、仓库名、说明、是否私有。
/// 发布 = 平台上新建仓库 → `git remote add origin` → 有提交时 `git push -u origin <当前分支>`。
struct PublishRepositoryPanel: View {
    let repository: RepositoryModel
    let model: RepositoryHostingModel

    @Environment(HostingServices.self) private var hosting
    @Environment(\.openSettings) private var openSettings
    @State private var form: PublishRepositoryModel?

    var body: some View {
        // 不用 `Group`：里面还空着时它没有子视图，`onAppear` 不会触发。
        ZStack {
            if let form {
                AppKitPane { PublishRepositoryView(form: form, openSettings: { openSettings() }) }
                    .task(id: form.account?.identifier) { await form.loadOrganizations() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if form == nil { form = PublishRepositoryModel(name: repository.name, model: model, hosting: hosting) } }
    }
}

/// 「发布仓库」填到一半的内容。
@Observable
final class PublishRepositoryModel {
    private let model: RepositoryHostingModel
    private let hosting: HostingServices
    let defaultName: String
    let submission = DialogState(DialogSubmission())

    var accountID: String? { didSet { if accountID != oldValue { organization = nil } } }
    var organization: String?
    var name: String
    var description = ""
    var isPrivate = true
    private(set) var organizations: [HostingUser] = []
    /// 读组织列表失败的原因（比如令牌没有 read:org）：「归属」只剩个人账号时说明为什么。
    private(set) var organizationsError: String?
    private(set) var published: HostingRepository?

    init(name: String, model: RepositoryHostingModel, hosting: HostingServices) {
        defaultName = name
        self.name = name
        self.model = model
        self.hosting = hosting
    }

    var accounts: [HostingAccount] { hosting.accounts.usableAccounts }
    var account: HostingAccount? { accounts.first { $0.identifier == accountID } ?? accounts.first }
    var canPublish: Bool { account != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty }

    func loadOrganizations() async {
        organizations = []
        organizationsError = nil
        guard let account else { return }
        do {
            organizations = try await hosting.client(for: account).organizations()
        } catch is CancellationError {
            return
        } catch {
            organizationsError = String(localized: "读不到组织列表，只能发布到个人账号：\(HostingErrorPresentation.message(for: error))")
        }
    }

    func publish() {
        guard canPublish, let account else { return }
        let request = CreateRepositoryRequest(name: name.trimmingCharacters(in: .whitespacesAndNewlines), description: description, isPrivate: isPrivate,
                                              organization: organization)
        submission.run({ [self] in published = try await model.publish(account: account, request: request) }, onSuccess: {})
    }
}

final class PublishRepositoryView: NSView {
    private var observation: UDObservation?

    init(form: PublishRepositoryModel, openSettings: @escaping () -> Void) {
        super.init(frame: .zero)
        let heading = UDDialogStack.group([
            UDLabel(String(localized: "发布仓库"), style: .section),
            UDLabel(String(localized: "该仓库还没有远端。发布会在托管平台上新建仓库、添加 origin 并推送当前分支。"), style: .note, color: UDNSColor.text2),
        ], spacing: 2)
        heading.setHuggingPriority(.init(1), for: .horizontal)
        let header = UDDialogStack.row([UDSymbolView("icloud.and.arrow.up", size: 22, weight: .light, color: UDNSColor.text3), heading], spacing: UD.Space.md)

        let signIn = UDDialogStack.group([
            UDLabel(String(localized: "还没有可用的账号，先在「设置 › 账号」中登录 GitHub 或 Gitea。"), style: .note, color: UDNSColor.text2),
            UDDialogStack.row([UDButtonView(String(localized: "打开设置"), style: .link) {
                UserDefaults.standard.set(SettingsRoot.Tab.accounts.rawValue, forKey: SettingsRoot.tabKey)
                openSettings()
            }, UDDialogStack.spacer()], spacing: 0),
        ], spacing: UD.Space.sm)

        let doneText = UDLabel(style: UDTextStyle(size: 12.5, line: 18), yieldsWidth: true)
        doneText.isSelectable = true
        let done = UDDialogStack.row([UDSymbolView("checkmark.circle.fill", size: 13, color: UDNSColor.success), doneText, UDDialogStack.spacer()], spacing: UD.Space.xs)

        let account = UDPickerView(selection: form.account?.identifier ?? "", options: [], menuWidth: 320, accessibilityName: String(localized: "账号")) { form.accountID = $0 }
        let owner = UDPickerView(selection: form.organization, options: [], menuWidth: 240, accessibilityName: String(localized: "归属")) { form.organization = $0 }
        func labeled(_ title: String, _ control: NSView) -> NSView {
            let label = UDLabel(title, style: .note, color: UDNSColor.text2, lines: 1)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            return UDDialogStack.row([label, control, UDDialogStack.spacer()], spacing: UD.Space.md)
        }
        let organizationsError = UDLabel(style: UDTextStyle(size: 11.5, line: 17), color: UDNSColor.text3)
        organizationsError.isSelectable = true
        let name = UDTextFieldView(label: String(localized: "仓库名"), placeholder: form.defaultName, text: form.name, monospaced: true) { form.name = $0 }
        let description = UDTextFieldView(label: String(localized: "说明"), placeholder: String(localized: "可选")) { form.description = $0 }
        let isPrivate = UDCheckboxView(String(localized: "私有仓库"), isOn: form.isPrivate) { form.isPrivate = $0 }
        let problem = UDLabel(style: .note, color: UDNSColor.danger)
        problem.isSelectable = true
        let publish = UDButtonView(String(localized: "发布"), systemImage: "icloud.and.arrow.up") { form.publish() }
        let fields = UDDialogStack.group([
            labeled(String(localized: "账号"), account), labeled(String(localized: "归属"), owner), organizationsError, name, description,
            DialogFormView.row(isPrivate), problem, UDDialogStack.row([UDDialogStack.spacer(), publish], spacing: 0),
        ], spacing: UD.Space.md)

        let column = UDDialogStack.group([header, signIn, done, fields], spacing: UD.Space.lg)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        let width = column.widthAnchor.constraint(equalToConstant: 520 - UD.Space.xxl * 2)
        width.priority = .init(480)
        NSLayoutConstraint.activate([
            width, column.widthAnchor.constraint(lessThanOrEqualToConstant: 520 - UD.Space.xxl * 2),
            column.centerXAnchor.constraint(equalTo: centerXAnchor), column.centerYAnchor.constraint(equalTo: centerYAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: UD.Space.xxl),
        ])

        observation = UDObservation {
            let current = form.account, isRunning = form.submission.value.isRunning
            signIn.isHidden = current != nil || form.published != nil
            done.isHidden = form.published == nil
            doneText.text = form.published.map { String(localized: "已发布到 \($0.fullName)") } ?? ""
            fields.isHidden = current == nil || form.published != nil
            account.options = form.accounts.map { ($0.identifier, "\($0.login) · \($0.platform.displayName) \($0.endpoint.webHost)") }
            account.selection = current?.identifier ?? ""
            owner.options = [(nil, current?.login ?? "")] + form.organizations.map { ($0.login, $0.login) }
            owner.selection = form.organization
            organizationsError.isHidden = form.organizationsError == nil
            organizationsError.text = form.organizationsError ?? ""
            name.text = form.name
            description.text = form.description
            isPrivate.isOn = form.isPrivate
            problem.isHidden = form.submission.value.error == nil
            problem.text = form.submission.value.error ?? ""
            publish.title = isRunning ? String(localized: "正在发布…") : String(localized: "发布")
            publish.isLoading = isRunning
            publish.isEnabled = form.canPublish || isRunning
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
