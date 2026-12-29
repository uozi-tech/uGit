import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 回复框（版式照 GitHub 网页的评论框）：左边是自己的头像；右边一块输入底，顶上「编写 / 预览」两页签 +
/// Markdown 工具条，中间正文，底下一行「支持 Markdown」；发送按钮在输入底下方右对齐。
///
/// 草稿存在 `HostingThread` 里（按 PR / Issue 号），切走再回来还在；发失败不清空。PR 与 Issue 详情共用。
///
/// 图片：粘贴或拖进正文即上传（Gitea 附件接口；GitHub 只在 github.com 上试 `user-attachments`），先插占位、传完换成
/// `![名字](地址)`；传不上去时说明原因，GitHub 给「复制图片，到网页上贴」。
final class HostingCommentComposer<Subject: HostingThreadSubject>: BlockView {
    private let thread: HostingThread<Subject>
    private let onOpenLink: (URL) -> Void

    private let avatar = NSView()
    private let write = ComposerTab(String(localized: "编写"), identifier: "pull-request-composer-tab:write")
    private let previewTab = ComposerTab(String(localized: "预览"), identifier: "pull-request-composer-tab:preview")
    private let toolbar = UDDialogStack.row([], spacing: UD.Space.xxs)
    /// 栏窄时收起来的那几个（标题、引用、有序列表、任务列表和分隔线）。
    private var optionalTools: [NSView] = []
    private let editor = CommentEditorView(font: ComposerMetrics.font, textColor: ComposerMetrics.textColor,
                                           inset: NSSize(width: ComposerMetrics.textInsetH - ComposerMetrics.editorLineFragmentPadding, height: ComposerMetrics.textInsetV))
    private let hint = UDLabel(String(localized: "写一条评论…"), style: .body, color: UDNSColor.text4, lines: 1)
    private let preview = OverlayScrollView()
    private let previewBody = MarkdownBodyView()
    private let emptyPreview = UDLabel(String(localized: "没有可预览的内容"), style: .body, color: UDNSColor.text4, lines: 1)
    private lazy var bodyHeight = bodyArea.heightAnchor.constraint(equalToConstant: ComposerMetrics.minBodyHeight)
    private let bodyArea = NSView()
    private var isPreviewing = false
    private var shownNumber: Int?
    private var observation: UDObservation?

    init(thread: HostingThread<Subject>, onOpenLink: @escaping (URL) -> Void) {
        self.thread = thread
        self.onOpenLink = onOpenLink
        let uploading = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        let send = UDButtonView(String(localized: "评论"), systemImage: "paperplane", height: 28) { Task { await thread.postComment() } }
        let postError = UDLabel(style: UDTextStyle(size: 11.5, line: 18), color: UDNSColor.danger, yieldsWidth: true)
        postError.isSelectable = true
        postError.setContentHuggingPriority(.init(1), for: .horizontal)
        let failure = ComposerUploadFailureView()
        super.init(frame: .zero)

        write.onPress = { [weak self] in self?.setPreviewing(false, focus: true) }
        previewTab.onPress = { [weak self] in self?.setPreviewing(true) }
        buildToolbar()
        buildBody()

        let tabs = UDDialogStack.row([write, previewTab, UDDialogStack.spacer(), toolbar], spacing: UD.Space.xs)
        let tabRow = NSView()
        tabRow.pin(tabs, vertical: 0, horizontal: UD.Space.sm)
        tabRow.heightAnchor.constraint(equalToConstant: 34).isActive = true
        let footer = UDDialogStack.row([UDSymbolView("m.square", size: 11, color: UDNSColor.text3),
                                        UDLabel(String(localized: "支持 Markdown · 可粘贴或拖入图片"), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true),
                                        UDDialogStack.spacer(), spinner, uploading], spacing: UD.Space.xs)
        let footerRow = NSView()
        footerRow.pin(footer, vertical: 0, horizontal: ComposerMetrics.textInsetH)
        footerRow.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let box = ComposerBox()
        box.pin(UDDialogStack.group([tabRow, HairlineView(), bodyArea, footerRow], spacing: 0))

        let actions = UDDialogStack.row([postError, UDDialogStack.spacer(), send], spacing: UD.Space.sm)
        actions.alignment = .top
        let column = UDDialogStack.group([box, failure, actions], spacing: UD.Space.sm)
        column.setHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([avatar, column], spacing: UD.Space.md)
        row.alignment = .top
        pin(row)

        failure.onDismiss = { thread.dismissUploadFailure() }
        failure.onOpenLink = onOpenLink
        editor.onChange = { [weak self] in
            thread.draft = $0
            self?.draftChanged()
        }
        editor.onImages = { [weak self] images, range in self?.insertImages(images, at: range) }
        setPreviewing(false)

        var shownAccount: String?
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let account = thread.account, key = "\(account?.login ?? "?")|\(account?.avatarURL?.absoluteString ?? "")"
            if key != shownAccount {
                shownAccount = key
                avatar.subviews.forEach { $0.removeFromSuperview() }
                avatar.pin(AccountAvatarView(url: account?.avatarURL, fallback: account?.login ?? "?", size: ComposerMetrics.avatarSize))
            }
            editor.replace(with: thread.draft)
            if thread.number != shownNumber {
                shownNumber = thread.number
                editor.selection = NSRange(location: (thread.draft as NSString).length, length: 0)
                setPreviewing(false)
            }
            let isPosting = thread.isPosting
            box.alphaValue = isPosting ? 0.6 : 1
            editor.isEditable = !isPosting
            for case let tool as NSButton in toolbar.arrangedSubviews { tool.isEnabled = !isPosting }
            let count = thread.uploadingCount
            spinner.isHidden = count == 0
            if count > 0 { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            uploading.isHidden = count == 0
            uploading.text = String(localized: "正在上传 \(count) 张图片…")
            postError.isHidden = thread.postError == nil
            postError.text = thread.postError.map { String(localized: "评论发送失败：\($0)") } ?? ""
            send.title = isPosting ? String(localized: "正在发送…") : String(localized: "评论")
            send.isLoading = isPosting
            send.isEnabled = thread.canPost || isPosting
            failure.show(thread.uploadFailure.map { ($0.message, $0.image, $0.webURL) })
            draftChanged()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 高度

    override func adapt(to width: CGFloat) {
        let boxWidth = width - ComposerMetrics.avatarSize - UD.Space.md
        let isNarrow = boxWidth < ComposerMetrics.fullToolbarWidth
        for tool in optionalTools where tool.isHidden != isNarrow { tool.isHidden = isNarrow }
        let content = isPreviewing ? previewBody.height(width: boxWidth - ComposerMetrics.textInsetH * 2) + ComposerMetrics.textInsetV * 2
            : editor.contentHeight(width: boxWidth)
        let height = min(max(content, ComposerMetrics.minBodyHeight), ComposerMetrics.maxBodyHeight)
        if bodyHeight.constant != height { bodyHeight.constant = height }
    }

    /// 文字多了框跟着长，到上限后在里面滚。
    private func draftChanged() {
        hint.isHidden = isPreviewing || !editor.text.isEmpty
        heightChanged()
        needsLayout = true
    }

    // MARK: 工具条

    private func buildToolbar() {
        for (index, group) in ComposerMetrics.tools.enumerated() {
            if index > 0 {
                let line = HairlineView(vertical: 14)
                toolbar.addArrangedSubview(line)
                optionalTools.append(line)
            }
            for action in group {
                let button = UDIconButtonView(systemImage: Self.symbol(action), side: 24, accessibilityName: Self.title(action)) { [weak self] in self?.format(action) }
                button.toolTip = Self.title(action)
                toolbar.addArrangedSubview(button)
                if !ComposerMetrics.essentialTools.contains(action) { optionalTools.append(button) }
            }
        }
    }

    private static func symbol(_ action: MarkdownFormatting.Action) -> String {
        switch action {
        case .heading: "textformat.size"
        case .bold: "bold"
        case .italic: "italic"
        case .quote: "text.quote"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .orderedList: "list.number"
        case .bulletList: "list.bullet"
        case .taskList: "checklist"
        }
    }

    private static func title(_ action: MarkdownFormatting.Action) -> String {
        switch action {
        case .heading: String(localized: "标题")
        case .bold: String(localized: "加粗")
        case .italic: String(localized: "斜体")
        case .quote: String(localized: "引用")
        case .code: String(localized: "代码")
        case .link: String(localized: "链接")
        case .orderedList: String(localized: "有序列表")
        case .bulletList: String(localized: "无序列表")
        case .taskList: String(localized: "任务列表")
        }
    }

    /// 按当前选区套格式，改完把选区放回该放的地方（加粗后选中原文字、链接选中 `url`……）。
    private func format(_ action: MarkdownFormatting.Action) {
        let range = editor.selection
        let edit = MarkdownFormatting.apply(action, to: editor.text, selection: range.location..<NSMaxRange(range))
        thread.draft = edit.text
        editor.replace(with: edit.text)
        editor.selection = NSRange(location: edit.selection.lowerBound, length: edit.selection.count)
        draftChanged()
        editor.focus()
    }

    /// 粘贴 / 拖进来的图：交给 `thread` 上传，光标放到占位后面。
    private func insertImages(_ images: [CommentImage], at range: NSRange) {
        let caret = thread.insertImages(images, at: range)
        editor.replace(with: thread.draft)
        editor.selection = NSRange(location: caret, length: 0)
        draftChanged()
        editor.focus()
    }

    // MARK: 正文

    private func buildBody() {
        editor.setAccessibility(label: String(localized: "评论内容"), identifier: "pull-request-comment-editor")
        hint.cell?.setAccessibilityElement(false)
        preview.drawsBackground = false
        preview.hasVerticalScroller = true
        preview.autohidesScrollers = true
        preview.pinContentInsets(NSEdgeInsets())
        previewBody.translatesAutoresizingMaskIntoConstraints = false
        preview.documentView = previewBody
        bodyArea.pin(editor)
        bodyArea.pin(preview, vertical: ComposerMetrics.textInsetV, horizontal: ComposerMetrics.textInsetH)
        for label in [hint, emptyPreview] {
            label.translatesAutoresizingMaskIntoConstraints = false
            bodyArea.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: bodyArea.leadingAnchor, constant: ComposerMetrics.textInsetH),
                label.topAnchor.constraint(equalTo: bodyArea.topAnchor, constant: ComposerMetrics.textInsetV - 1),
            ])
        }
        bodyHeight.isActive = true
    }

    override func layout() {
        super.layout()
        guard isPreviewing else { return }
        let width = preview.contentView.bounds.width
        previewBody.setFrameSize(NSSize(width: width, height: previewBody.height(width: width)))
    }

    private func setPreviewing(_ previewing: Bool, focus: Bool = false) {
        isPreviewing = previewing
        write.isSelected = !previewing
        previewTab.isSelected = previewing
        toolbar.isHidden = previewing
        editor.isHidden = previewing
        let isEmpty = thread.draft.allSatisfy(\.isWhitespace)
        preview.isHidden = !previewing || isEmpty
        emptyPreview.isHidden = !previewing || !isEmpty
        if previewing { previewBody.show(thread.draft, onOpen: onOpenLink) } else { previewBody.recycle() }
        draftChanged()
        if focus { editor.focus() }
    }
}

/// 输入底：聚焦不描强调色——这块底里还有页签和工具条，整块框亮起来太抢；有光标就够了。
private final class ComposerBox: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(InputSurface.fill).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: UD.Radius.md, yRadius: UD.Radius.md).fill()
        NSColor(InputSurface.border).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md).stroke()
    }
}

/// 「编写」「预览」：选中的下面一道强调色。
private final class ComposerTab: NSView {
    var onPress: (() -> Void)? { get { press.onPress } set { press.onPress = newValue } }
    var isSelected = false {
        didSet {
            label.style = UDTextStyle(size: 12, line: 17, weight: isSelected ? .semibold : .regular)
            label.color = isSelected ? UDNSColor.text : UDNSColor.text3
            press.setAccessibilitySelected(isSelected)
            needsDisplay = true
        }
    }

    private let label: UDLabel
    private let press: PressableView
    private var accent: UDObservation?

    init(_ title: String, identifier: String) {
        label = UDLabel(title, style: .note, lines: 1)
        press = PressableView(UDDialogStack.row([label], spacing: 0))
        super.init(frame: .zero)
        press.setAccessibilityLabel(title)
        press.setAccessibilityIdentifier(identifier)
        pin(press, vertical: 0, horizontal: UD.Space.sm)
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        accent = UDObservation { [weak self] in
            _ = UDNSColor.accentInk
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? press : nil }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected else { return }
        UDNSColor.accentInk.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 2 : 0, width: bounds.width, height: 2).fill()
    }
}

/// 图没传上去：原因 + （GitHub）「复制图片并在浏览器中打开」+ 关掉。
private final class ComposerUploadFailureView: NSView {
    var onDismiss: () -> Void = {}
    var onOpenLink: (URL) -> Void = { _ in }

    private let message = UDLabel(style: UDTextStyle(size: 11.5, line: 18), color: UDNSColor.text2, yieldsWidth: true)
    private let copy = UDButtonView("", style: .secondary, height: 24)

    init() {
        super.init(frame: .zero)
        message.isSelectable = true
        message.setContentHuggingPriority(.init(1), for: .horizontal)
        let close = UDIconButtonView(systemImage: "xmark", side: 20, accessibilityName: String(localized: "关闭")) { [weak self] in self?.onDismiss() }
        close.toolTip = String(localized: "关闭")
        pin(UDDialogStack.row([UDSymbolView("photo.badge.exclamationmark", size: 11.5, color: UDNSColor.warning), message, copy, close], spacing: UD.Space.sm))
        setAccessibilityIdentifier("pull-request-comment-upload-failure")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ failure: (message: String, image: CommentImage?, webURL: URL?)?) {
        isHidden = failure == nil
        guard let failure else { return }
        message.text = failure.message
        copy.isHidden = failure.image == nil
        copy.title = failure.webURL == nil ? String(localized: "复制图片") : String(localized: "复制图片并打开网页")
        copy.onPress = { [weak self] in
            if let image = failure.image { Self.copyToPasteboard(image) }
            if let url = failure.webURL { self?.onOpenLink(url) }
            self?.onDismiss()
        }
    }

    /// 原样放回剪贴板（网页上 ⌘V 就能贴）；同时给 PNG / TIFF 两种，网页和别的 App 都认。
    private static func copyToPasteboard(_ image: CommentImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let nsImage = NSImage(data: image.data) {
            pasteboard.writeObjects([nsImage])
        } else {
            pasteboard.setData(image.data, forType: .png)
        }
    }
}

/// 回复框的尺寸与工具条（泛型类里不能有静态存储属性，放这里）。
private enum ComposerMetrics {
    /// 同 `UD.body`（13pt 常规）。
    static let font = DrawFont.system(13)
    static let textColor = UD.dynNS(.hex(0xD9D9D9), .hex(0x1F1F1F))
    static let avatarSize: CGFloat = 22
    /// 正文内衬：`NSTextView` 左右各有 5pt 行片段留白，所以编辑器左右少给 5pt；占位文字用同一组数，光标和占位才能落在同一个位置。
    static let textInsetH: CGFloat = 12
    static let textInsetV: CGFloat = 10
    static let editorLineFragmentPadding: CGFloat = 5
    static let minBodyHeight: CGFloat = 96
    static let maxBodyHeight: CGFloat = 280
    /// 输入底窄于它就只留常用的几个按钮。
    static let fullToolbarWidth: CGFloat = 420
    static let tools: [[MarkdownFormatting.Action]] = [
        [.heading, .bold, .italic, .quote, .code, .link],
        [.orderedList, .bulletList, .taskList],
    ]
    static let essentialTools: Set<MarkdownFormatting.Action> = [.bold, .italic, .code, .link, .bulletList]
}
