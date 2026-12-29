import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 一条评论：头像、谁、什么时候、（PR 的审查结论 / 代码位置），下面是 Markdown 正文。
///
/// 整条是一个 AppKit 视图：头部自绘，正文连着的段落 / 列表一个文本视图、代码块一个，滚出去的文本视图回收再用。
/// 原来每条评论是几十个 SwiftUI 视图加五六个 `NSTextView`，每滚进来一条主线程要二十来毫秒。
struct HostingCommentRow: NSViewRepresentable {
    let comment: HostingComment
    let onOpen: (URL) -> Void

    func makeNSView(context: Context) -> HostingCommentView {
        let view = HostingCommentView()
        view.show(comment, onOpen: onOpen)
        return view
    }

    func updateNSView(_ view: HostingCommentView, context: Context) { view.show(comment, onOpen: onOpen) }

    static func dismantleNSView(_ view: HostingCommentView, coordinator: ()) { view.recycle() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HostingCommentView, context: Context) -> CGSize? {
        // SwiftUI 会拿 0、无穷这些宽度来探：只按真要摆的宽度排版。
        guard let width = proposal.width, width.isFinite else { return CGSize(width: HostingDetailLayout.contentMaxWidth, height: nsView.height(width: HostingDetailLayout.contentMaxWidth)) }
        return CGSize(width: width, height: nsView.height(width: width))
    }
}

final class HostingCommentView: NSView {
    private var comment: HostingComment?
    private var onOpen: (URL) -> Void = { _ in }
    private let header = HostingCommentHeader()
    private let body = MarkdownBodyView()

    private static let avatarSize = HostingCommentHeader.height
    private static let bodyLeading = avatarSize + UD.Space.md

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        addSubview(header)
        addSubview(body)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ comment: HostingComment, onOpen: @escaping (URL) -> Void) {
        self.onOpen = onOpen
        body.show(comment.body, onOpen: onOpen)
        guard comment != self.comment else { return }
        self.comment = comment
        needsLayout = true
        header.comment = comment
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HostingCommentHeader.spoken(comment))
        setAccessibilityIdentifier("pull-request-comment:\(comment.id)")
    }

    func recycle() { body.recycle() }

    // MARK: 排版

    func height(width: CGFloat) -> CGFloat {
        let height = body.height(width: max(width - Self.bodyLeading, 0))
        return Self.avatarSize + (height > 0 ? UD.Space.xs + height : 0)
    }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.avatarSize)
        let y = Self.avatarSize + UD.Space.xs
        body.frame = NSRect(x: Self.bodyLeading, y: y, width: max(bounds.width - Self.bodyLeading, 0), height: max(bounds.height - y, 0))
    }

    // MARK: 右键

    override func menu(for event: NSEvent) -> NSMenu? { actions() }

    private func actions() -> NSMenu? {
        guard let comment else { return nil }
        let menu = NSMenu()
        if let url = comment.htmlURL {
            menu.addItem(MenuAction.item(String(localized: "在浏览器中打开"), systemImage: "safari") { [onOpen] in onOpen(url) })
        }
        menu.addItem(MenuAction.item(String(localized: "复制评论内容"), systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(comment.body, forType: .string)
        })
        return menu
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = actions() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: Self.bodyLeading, y: Self.avatarSize), in: self)
        return true
    }
}

/// 评论头部一行：头像、谁、审查结论 / 代码位置、时间。自己一小块视图，不为整条评论的高度分配画布。
private final class HostingCommentHeader: NSView {
    static let height: CGFloat = 22
    private static let nameFont = DrawFont.system(12.5, .medium)
    private static let dateFont = DrawFont.system(11.5)
    private static let kindFont = DrawFont.system(11.5, .medium)
    private static let pathFont = DrawFont.mono(11)

    var comment: HostingComment? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    /// 点击、右键落到评论上。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsDisplay = true }
        super.setFrameSize(newSize)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let comment else { return }
        // 头像还没拉到时先画首字母，到了重画。
        let items = withObservationTracking { items(comment) } onChange: { [weak self] in
            DispatchQueue.main.async { self?.needsDisplay = true }
        }
        NativeRowPainter.draw(items, spacing: UD.Space.xs, in: bounds)
    }

    private func items(_ comment: HostingComment) -> [NativeRow.Item] {
        var items: [NativeRow.Item] = [
            .avatars(.init(people: [.init(url: comment.author?.avatarURL, fallback: comment.author?.login ?? "?")], size: Self.height)),
            .gap(UD.Space.md - UD.Space.xs * 2),
            .text(.init(string: Self.author(comment), font: Self.nameFont, color: NativeRowInk.text, priority: 2)),
        ]
        switch comment.kind {
        case .comment: break
        case .review(let state):
            let style = Self.reviewStyle(state)
            items.append(.symbol(.init(name: style.symbol, size: 9.5, weight: .semibold, color: NSColor(style.tint), width: 12)))
            items.append(.gap(3 - UD.Space.xs * 2))
            items.append(.text(.init(string: style.title, font: Self.kindFont, color: NSColor(style.tint), priority: 1)))
        case .reviewComment(let path, let line):
            items.append(.chip(.init(string: Self.location(path, line), font: Self.pathFont, color: NativeRowInk.text2, fill: NativeRowInk.badge, height: 16,
                                     radius: UD.Radius.xs, padding: UD.Space.xs, isFlexible: true, truncation: .byTruncatingHead, maxWidth: 320)))
        }
        if let date = comment.createdAt {
            items.append(.text(.init(string: UFormat.relative(date), font: Self.dateFont, color: NativeRowInk.text3, priority: 2)))
        }
        return items
    }

    private static func author(_ comment: HostingComment) -> String { comment.author?.login ?? String(localized: "未知用户") }
    private static func location(_ path: String, _ line: Int?) -> String { line.map { "\(path):\($0)" } ?? path }

    static func spoken(_ comment: HostingComment) -> String {
        let kind: String? = switch comment.kind {
        case .comment: nil
        case .review(let state): Self.reviewStyle(state).title
        case .reviewComment(let path, let line): Self.location(path, line)
        }
        return [Self.author(comment), kind, comment.createdAt.map { UFormat.relative($0) }].compactMap { $0 }.joined(separator: "，")
    }

    private static func reviewStyle(_ state: HostingComment.ReviewState) -> (symbol: String, title: String, tint: Color) {
        switch state {
        case .approved: ("checkmark.circle.fill", String(localized: "批准了改动"), UD.success)
        case .changesRequested: ("exclamationmark.circle.fill", String(localized: "要求修改"), UD.danger)
        case .commented: ("eye.fill", String(localized: "审查了改动"), UD.text3)
        case .dismissed: ("minus.circle.fill", String(localized: "审查已撤销"), UD.text3)
        }
    }
}
