import SwiftUI

/// 新建仓库弹窗（⌥⌘N / 仓库下拉 / 欢迎页 / 添加非仓库文件夹时「在这里创建仓库」）。内容见 `NewRepositoryFormView`。
struct NewRepositorySheet: View {
    let window: WindowModel
    let model: NewRepositoryModel

    var body: some View {
        AppKitModal(id: ObjectIdentifier(model), width: 520, onDismiss: window.dismissNewRepository) {
            NewRepositoryFormView(model: model, onCancel: window.dismissNewRepository, onCreate: window.createNewRepository)
        }
    }
}
