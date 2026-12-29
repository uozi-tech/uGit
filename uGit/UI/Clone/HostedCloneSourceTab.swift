import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 克隆弹窗的 GitHub / Gitea 页签：M3 的 `HostedRepositoryPicker`。选中仓库后按地址偏好（HTTPS / SSH）
/// 把地址和文件夹名填进 `CloneModel`，目标位置、克隆按钮与凭据仍由弹窗统一处理。
/// 没有对应平台的账号时，选择器本身显示去设置登录的入口。
struct HostedCloneSourceTab: CloneSourceTab {
    let id: String
    let title: String
    let systemImage: String
    let scope: HostedRepositoryPicker.Scope

    static let gitHub = HostedCloneSourceTab(id: "github", title: "GitHub", systemImage: "person.2", scope: .gitHub)
    static let gitea = HostedCloneSourceTab(id: "gitea", title: "Gitea", systemImage: "cup.and.saucer", scope: .gitea)

    func makeView(model: CloneModel, hosting: HostingServices?) -> NSView {
        guard let hosting else { return NSView() }
        return HostedCloneSourceView(model: model, hosting: hosting, scope: scope)
    }
}

private final class HostedCloneSourceView: NSView {
    private let model: CloneModel
    private var picked: HostedRepositorySelection?
    private let address = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private var preference: CloneRemoteProtocol

    init(model: CloneModel, hosting: HostingServices, scope: HostedRepositoryPicker.Scope) {
        self.model = model
        preference = UserDefaults.standard.string(forKey: CloneRemoteProtocol.defaultsKey).flatMap(CloneRemoteProtocol.init) ?? .https
        super.init(frame: .zero)
        address.isSelectable = true
        let list = HostedRepositoryPicker(scope: scope, hosting: hosting) { [weak self] in
            self?.picked = $0
            self?.apply()
        }
        let protocols = UDSegmentedView(selection: preference, options: CloneRemoteProtocol.allCases.map { ($0, $0.title) }) { [weak self] in
            UserDefaults.standard.set($0.rawValue, forKey: CloneRemoteProtocol.defaultsKey)
            self?.preference = $0
            self?.apply()
        }
        protocols.setAccessibilityLabel(String(localized: "克隆地址"))
        pin(UDDialogStack.group([
            list,
            UDDialogStack.row([UDLabel(String(localized: "克隆地址"), style: .label, color: UDNSColor.text3), protocols, address], spacing: UD.Space.sm),
        ], spacing: UD.Space.sm))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func apply() {
        guard let selection = picked else { return }
        let url = selection.remoteURL(preferring: preference)
        address.text = url
        address.toolTip = url
        model.choose(url: url, suggestedName: selection.repository.name)
    }
}
