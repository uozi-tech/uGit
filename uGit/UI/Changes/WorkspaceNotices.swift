import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 更改页列表上方的提示（M6）：子模块需要更新、仓库用了 LFS 但本机没装 git-lfs。没有要提示的就不占位置。
final class WorkspaceNoticesView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        wantsLayer = true
        func text(_ text: String = "", lines: Int = 0) -> UDLabel { UDLabel(text, style: .note, color: UDNSColor.text2, lines: lines, yieldsWidth: true) }
        func symbol(_ name: String) -> UDSymbolView { UDSymbolView(name, size: 11, weight: .semibold, color: UDNSColor.caution) }
        let submodules = text(lines: 2)
        let update = UDButtonView(String(localized: "更新子模块"), style: .secondary, height: 28) {
            repository.updateSubmodules(paths: repository.submodulesNeedingUpdate.map(\.path))
        }
        let submoduleRow = UDDialogStack.row([symbol("shippingbox"), submodules, update], spacing: UD.Space.xs)
        let lfs = text(String(localized: "此仓库使用了 Git LFS，但本机未安装 git-lfs：大文件在工作区中只是指针。请先运行 `brew install git-lfs` 和 `git lfs install`，再重新拉取。"))
        lfs.isSelectable = true
        let lfsRow = UDDialogStack.row([symbol("externaldrive.badge.exclamationmark"), lfs], spacing: UD.Space.xs)
        lfsRow.alignment = .top
        pin(UDDialogStack.group([submoduleRow, lfsRow], spacing: UD.Space.xs), vertical: UD.Space.sm, horizontal: UD.Space.md)
        observation = UDObservation { [weak self] in
            let pending = repository.submodulesNeedingUpdate
            submoduleRow.isHidden = pending.isEmpty
            submodules.text = Self.submoduleText(pending)
            submodules.toolTip = pending.map(\.path).joined(separator: "\n")
            update.isEnabled = !repository.isBusy
            lfsRow.isHidden = !repository.lfsMissing
            self?.isHidden = pending.isEmpty && !repository.lfsMissing
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.caution.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: UD.Radius.sm, yRadius: UD.Radius.sm).fill()
    }

    static func submoduleText(_ pending: [GitSubmodule]) -> String {
        if pending.count == 1, let only = pending.first {
            switch only.state {
            case .uninitialized: return String(localized: "子模块 \(only.path) 尚未初始化")
            case .conflicted: return String(localized: "子模块 \(only.path) 有冲突")
            case .outOfSync, .current: return String(localized: "子模块 \(only.path) 不在父仓库记录的提交上")
            }
        }
        return String(localized: "\(pending.count) 个子模块需要更新")
    }
}
