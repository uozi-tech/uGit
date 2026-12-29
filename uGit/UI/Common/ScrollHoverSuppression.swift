import AppKit

/// AppKit 自绘表格（历史、Graph）的滚动悬停门控，语义与 SwiftUI 的 `.scrollHoverGate()` 一致（U7）：
/// 滚动期间不更新悬停，停下 `settleDelay` 后按指针当前位置补发一次。
///
/// 监听 clip view 的 bounds 变化而不是 `scrollWheel`：滚轮、触控板惯性、拖滚动条、键盘翻页都会走到这里。
/// 只在 `scrollWheel` 里清悬停时，惯性滚动阶段 AppKit 仍会补发 `mouseMoved`，悬停底色会一路跟着闪。
@MainActor
final class ScrollHoverSuppression {
    static let settleDelay: Duration = .milliseconds(150)

    private(set) var isScrolling = false
    /// 开始滚动：清掉悬停。
    var onBegin: () -> Void = {}
    /// 停下：按指针当前位置重新算悬停。
    var onSettle: () -> Void = {}

    private var settleTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private weak var observedClip: NSClipView?

    /// 挂到表格所在的滚动视图（`viewDidMoveToWindow` 里调；同一个 clip view 重复调不会重复监听）。
    func attach(to scrollView: NSScrollView?) {
        guard let clip = scrollView?.contentView, clip !== observedClip else { return }
        detach()
        clip.postsBoundsChangedNotifications = true
        observedClip = clip
        observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteScroll() }
        }
    }

    func detach() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        observedClip = nil
    }

    /// 一次滚动（bounds 变化）。测试也经此驱动。
    func noteScroll() {
        if !isScrolling {
            isScrolling = true
            onBegin()
        }
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled, let self else { return }
            self.isScrolling = false
            self.onSettle()
        }
    }

    isolated deinit {
        settleTask?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
