import SwiftUI

/// 占满给它的空间，里面的内容怎么变都不让外面重新量尺寸。
///
/// 分栏页的一栏（选一个文件就整栏换内容）直接放在 `HStack` 里时，外层每次都要按几种提案反复问它的最小 / 理想 / 最大尺寸
/// 和对齐线，一路问到最里面的文字；栏的大小其实由窗口定，问了也不用。放在 `overlay` 里，提案只给一次。
/// 只能用在大小由外面定的地方：内容不会把它撑开。
struct LayoutBarrier<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Color.clear
            .overlay { content.frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}
