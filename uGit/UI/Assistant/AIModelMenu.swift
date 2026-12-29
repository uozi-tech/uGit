import AgentKit
import AgentProviders
import Foundation
import UDesignKit

/// 模型下拉与思考深度下拉的数据（设置 › AI 与助手输入区共用；规则照 uTerm `AgentComposerModelMenu` /
/// uTable `AgentModelMenu`）。纯函数，单测守它。
///
/// - 每个模型服务一组（按服务排序），组内是拉到的模型；当前选中但不在列表里的那个排在最前并标「不在列表中」。
/// - 下拉项 id 是 `provider id|模型`，`groupID` 是 provider id：选中一项 = 换服务 + 换模型。
enum AIModelMenu {
    static func itemID(providerID: UUID, model: String) -> String {
        "\(providerID.uuidString)|\(model)"
    }

    /// 当前选中项的 id；还没有服务 / 还没选模型时为 nil。
    static func selection(_ ai: AIServices) -> String? {
        guard let provider = ai.activeProvider, !ai.activeModel.isEmpty else { return nil }
        return itemID(providerID: provider.id, model: ai.activeModel)
    }

    static func groups(_ ai: AIServices) -> [UDModelPickerGroup] {
        ai.providers.map { provider in
            let entry = ai.catalog.entry(for: provider.id)
            let fetched = Set(entry?.models ?? [])
            let selected = ai.activeProvider?.id == provider.id ? ai.activeModel : nil
            let groupID = provider.id.uuidString
            let items = ai.catalog.models(for: provider.id, including: selected).map { model in
                UDModelPickerItem(
                    id: itemID(providerID: provider.id, model: model), groupID: groupID, title: model,
                    detail: entry?.fetchedAt != nil && !fetched.contains(model) ? String(localized: "不在列表中") : nil)
            }
            let status: UDModelPickerGroup.Status
            if entry?.isLoading == true {
                status = .loading
            } else if let error = entry?.error {
                status = .failed(error)
            } else {
                status = .ready
            }
            return UDModelPickerGroup(id: groupID, title: provider.name.isEmpty ? provider.kind.displayName : provider.name,
                                      items: items, status: status)
        }
    }

    /// 选中一项：写回 uGit 本地的选择（不改共享的 provider 记录）。
    static func select(_ item: UDModelPickerItem, in ai: AIServices) {
        guard let providerID = UUID(uuidString: item.groupID) else { return }
        ai.select(providerID: providerID, model: item.title)
    }

    /// 输入区触发器上的模型名。
    static func label(_ ai: AIServices) -> String {
        ai.activeModel.isEmpty ? String(localized: "选择模型") : ai.activeModel
    }

    /// 触发器的完整说明（tooltip）。
    static func help(_ ai: AIServices) -> String {
        guard let provider = ai.activeProvider else { return String(localized: "还没有配置模型服务") }
        return ai.activeModel.isEmpty
            ? String(localized: "\(provider.name)：还没有选择模型")
            : "\(provider.name) · \(ai.activeModel)"
    }

    /// 「默认」+ 该模型支持的档位（档位名用 AgentKit 的 `label`，与兄弟 App 一致）。
    static func effortOptions(_ support: AgentReasoningSupport) -> [UDEffortOption] {
        [UDEffortOption(value: nil, label: String(localized: "默认"))]
            + support.levels.map { UDEffortOption(value: $0.rawValue, label: $0.label) }
    }
}
