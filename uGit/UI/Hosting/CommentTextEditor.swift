import AppKit
import HostingKit
import UniformTypeIdentifiers

/// 评论框的正文编辑器：纯文本 `NSTextView`，多接一样东西——图片。粘贴（⌘V / 编辑 ▸ 粘贴）或拖进来的图片
/// （截图、图片数据、图片文件）不当文字插入，交给 `onImages`，由调用方上传后把 Markdown 写回草稿。
///
/// 不用 SwiftUI `TextEditor`：它只认文字，剪贴板里只有图片时「粘贴」是灰的，拖进图片文件会插入路径。
/// 跟 `ConfigTextEditor` 一样关掉弯引号、破折号等自动替换（Markdown 里的反引号、`--` 要原样留着）。
final class CommentEditorView: OverlayScrollView, NSTextViewDelegate {
    /// 用户改了文字（代码里换文字不触发）。
    var onChange: (String) -> Void = { _ in }
    var onImages: ([CommentImage], NSRange) -> Void {
        get { editor.onImages }
        set { editor.onImages = newValue }
    }
    var isEditable: Bool { get { editor.isEditable } set { editor.isEditable = newValue } }
    var text: String { editor.string }
    /// 选区（UTF-16）。工具条按它套格式，套完写回。
    var selection: NSRange {
        get { editor.selectedRange() }
        set {
            let length = (editor.string as NSString).length, location = min(newValue.location, length)
            guard !editor.hasMarkedText() else { return }
            editor.setSelectedRange(NSRange(location: location, length: min(newValue.length, length - location)))
        }
    }

    private let editor = CommentNSTextView(frame: .zero)
    private var isReplacing = false

    /// - Parameter inset: 文字离边的距离；占位文字用同一组数才能和光标对齐。
    init(font: NSFont, textColor: NSColor, inset: NSSize) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        pinContentInsets(NSEdgeInsets())
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.drawsBackground = false
        editor.font = font
        editor.textColor = textColor
        editor.insertionPointColor = textColor
        editor.textContainerInset = inset
        editor.delegate = self
        editor.registerForDraggedTypes(CommentImageReader.dragTypes)
        documentView = editor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setAccessibility(label: String, identifier: String) {
        editor.setAccessibilityLabel(label)
        editor.setAccessibilityIdentifier(identifier)
    }

    func focus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            window?.makeFirstResponder(editor)
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    /// 按 `width` 排下全部文字要多高（含上下内衬）。
    func contentHeight(width: CGFloat) -> CGFloat {
        let padding = (editor.textContainer?.lineFragmentPadding ?? 0) + editor.textContainerInset.width
        // 末尾是换行时光标在新的一行上，也要给它留位置。
        let string = editor.string.hasSuffix("\n") || editor.string.isEmpty ? editor.string + " " : editor.string
        let rect = NSAttributedString(string: string, attributes: [.font: editor.font ?? .systemFont(ofSize: 13)])
            .boundingRect(with: NSSize(width: max(width - padding * 2, 1), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height) + editor.textContainerInset.height * 2
    }

    /// 外部改了草稿（格式按钮、图片传完换掉占位、发送后清空）：只替换变了的那一段，光标不跳，进撤销栈。
    func replace(with newText: String) {
        guard newText != editor.string else { return }
        let old = editor.string as NSString, new = newText as NSString
        let change = ConfigTextEditor.Coordinator.changedRange(old: old, new: new)
        let replacement = new.substring(with: NSRange(location: change.location, length: new.length - (old.length - change.length)))
        isReplacing = true
        defer { isReplacing = false }
        if editor.shouldChangeText(in: change, replacementString: replacement) {
            editor.textStorage?.replaceCharacters(in: change, with: replacement)
            editor.didChangeText()
        } else {
            editor.string = newText
        }
    }

    func textDidChange(_ notification: Notification) { if !isReplacing { onChange(editor.string) } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { editor.stopOutsideClickMonitor() }
    }
}

/// 截住图片的粘贴与拖放，其余照常；有焦点时点框外空白处交出焦点（同 `udDismissFocusOnOutsideClick`）。
final class CommentNSTextView: NSTextView {
    var onImages: ([CommentImage], NSRange) -> Void = { _, _ in }
    private nonisolated(unsafe) var outsideClickMonitor: Any?

    // MARK: 粘贴

    /// 让「粘贴」在剪贴板里只有图片时也可用。
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + CommentImageReader.pasteTypes
    }

    override func paste(_ sender: Any?) {
        if handleImages(from: .general, at: selectedRange()) { return }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if handleImages(from: .general, at: selectedRange()) { return }
        super.pasteAsPlainText(sender)
    }

    // MARK: 拖放

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        CommentImageReader.containsImages(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        CommentImageReader.containsImages(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        let index = characterIndexForInsertion(at: point)
        let location = index == NSNotFound ? selectedRange().location : min(index, (string as NSString).length)
        if handleImages(from: sender.draggingPasteboard, at: NSRange(location: location, length: 0)) {
            window?.makeFirstResponder(self)
            return true
        }
        return super.performDragOperation(sender)
    }

    private func handleImages(from pasteboard: NSPasteboard, at range: NSRange) -> Bool {
        guard isEditable else { return false }
        let images = CommentImageReader.images(from: pasteboard)
        guard !images.isEmpty else { return false }
        onImages(images, range)
        return true
    }

    // MARK: 焦点

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { startOutsideClickMonitor() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { stopOutsideClickMonitor() }
        return resigned
    }

    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handleMouseDown(event)
            return event
        }
    }

    nonisolated func stopOutsideClickMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    /// 等这次点击派发完再看：别的视图接走了焦点就不管；焦点还在这里、点的又在框外（空白、不可聚焦的控件）才交出。
    private func handleMouseDown(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        let frame = (enclosingScrollView ?? self).convert((enclosingScrollView ?? self).bounds, to: nil)
        guard !frame.contains(event.locationInWindow) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder === self else { return }
            window.makeFirstResponder(nil)
        }
    }

    deinit {
        stopOutsideClickMonitor()
    }
}

/// 从剪贴板 / 拖放里读出图片：图片文件（png / jpeg / gif / webp …）按原样读；截图之类只有位图数据的转成 PNG。
/// 同时有文字时（从网页拷的图文）当文字处理，不截。
enum CommentImageReader {
    static let pasteTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]
    static let dragTypes: [NSPasteboard.PasteboardType] = [.fileURL] + pasteTypes

    static func containsImages(_ pasteboard: NSPasteboard) -> Bool {
        !imageFileURLs(pasteboard).isEmpty || (pasteboard.string(forType: .string) == nil && pasteboard.availableType(from: pasteTypes) != nil)
    }

    static func images(from pasteboard: NSPasteboard) -> [CommentImage] {
        let files = imageFileURLs(pasteboard)
        if !files.isEmpty {
            return files.compactMap { url in
                guard let data = try? Data(contentsOf: url), let type = UTType(filenameExtension: url.pathExtension),
                      let mime = type.preferredMIMEType else { return nil }
                return CommentImage(data: data, filename: url.lastPathComponent, contentType: mime)
            }
        }
        // 有文字（网页上连图带字拷的、Finder 拷文件名）按文字粘。
        guard pasteboard.string(forType: .string) == nil else { return [] }
        if let png = pasteboard.data(forType: .png) {
            return [CommentImage(data: png, filename: defaultName("png"), contentType: "image/png")]
        }
        let jpeg = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        if let data = pasteboard.data(forType: jpeg) {
            return [CommentImage(data: data, filename: defaultName("jpg"), contentType: "image/jpeg")]
        }
        if let tiff = pasteboard.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return [CommentImage(data: png, filename: defaultName("png"), contentType: "image/png")]
        }
        return []
    }

    private static func imageFileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }

    /// 截图没有文件名：按时间起一个（`截图 2026-11-25 18.42.07.png`）。
    static func defaultName(_ ext: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return String(localized: "截图 \(formatter.string(from: now))") + ".\(ext)"
    }
}
