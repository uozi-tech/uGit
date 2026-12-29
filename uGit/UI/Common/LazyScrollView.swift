import SwiftUI

/// 包 `LazyVStack` 的滚动容器：不显示滚动条。
///
/// 懒加载只排可见行，没排过的行按估计高度算，滚动中内容总高度不断修正，滚动条长度会跟着跳（行高不一时尤其
/// 明显，如仓库列表的组标题 / 单行 / 带路径的两行）。保留懒加载的性能，把会跳的滚动条藏掉。
/// 全应用凡是 `LazyVStack` 都放进它（`SourceGuardTests.lazyStacksHideScrollIndicators` 守着）。
struct LazyScrollView<Content: View>: View {
    var axes: Axis.Set = .vertical
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView(axes) { content }
            .scrollIndicators(.hidden)
    }
}
