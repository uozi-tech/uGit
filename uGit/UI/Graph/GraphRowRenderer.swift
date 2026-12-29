import AppKit
import GitGraphKit
import GitKit
import UDesignKit

/// 图谱行的配色与几何常量（固定配色建一次；强调色部分走 `AccentNSPalette`）。
enum GraphStyle {
    static let geometry = GraphGeometry.standard
    static let rowHeight = CGFloat(GraphGeometry.standard.rowHeight)

    /// 8 色调色板（`GraphPalette`）。暗夜用原色；日间把在白底上不到 3.3:1 的（绿 / 黄 / 青 / 灰）等比压暗，
    /// 细线和小节点才看得清。只建一次。
    static let laneColors: [NSColor] = GraphPalette.hexColors.map { UD.dynNS(.hex($0), WCAG.darkened(.hex($0), toContrast: 3.3)) }

    static func laneColor(_ paletteIndex: Int) -> NSColor {
        laneColors[GraphPalette.paletteIndex(for: paletteIndex)]
    }

    /// 延伸出屏幕的虚线的不透明度（原 55% 在深底上太虚，看不出颜色）。
    static let continuationAlpha: CGFloat = 0.8
    static let hoverFill = UD.dynNS(.white(0.035), .black(0.04))

    static let subjectFont = DrawFont.system(12.5)
    static let metaFont = DrawFont.system(11)
    static let shaFont = DrawFont.mono(11)

    static let textColor = UD.dynNS(.hex(0xD9D9D9), .hex(0x1F1F1F))
    static let secondaryColor = UD.dynNS(.white(0.55), .hex(0x8C8C8C))
    static let tertiaryColor = UD.dynNS(.white(0.45), .hex(0xA6A6A6))

    /// 日期列右对齐，贴着短 sha，左侧的空都让给标题。
    static let trailingParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.allowsDefaultTighteningForTruncation = false // 见 NativeRowParagraph
        style.alignment = .right
        return style
    }()

    static let truncatingParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.allowsDefaultTighteningForTruncation = false // 见 NativeRowParagraph
        return style
    }()

    /// 右侧列宽：作者 / 日期 / 短 sha。窄于 `authorHiddenBelow` 时不画作者。
    static let shaWidth: CGFloat = 58
    /// 放得下「10 小时前」「11-08」，右对齐。
    static let dateWidth: CGFloat = 64
    /// 作者列：20pt 头像 + 6pt 间距 + 署名。
    static let authorWidth: CGFloat = 140
    static let avatarSize: CGFloat = 20
    static let authorHiddenBelow: CGFloat = 520
    static let trailingInset: CGFloat = 12
}

/// 别的工作树的 HEAD（图谱里在那个提交上挂一个工作树芯片）。
struct GraphWorktreeTip: Hashable {
    /// 显示名：工作树目录名。
    var name: String
    /// 工作树目录（git 给的原样）。
    var path: String
}

/// sha → 停在这个提交上的工作树。装在引用类型里交给图谱表格：表格只比指针，变了才重配可见行。
final class GraphWorktreeTips {
    let tips: [String: [GraphWorktreeTip]]

    init(_ tips: [String: [GraphWorktreeTip]]) {
        self.tips = tips
    }

    static let empty = GraphWorktreeTips([:])

    subscript(sha: String) -> [GraphWorktreeTip] { tips[sha] ?? [] }

    /// 由工作树列表生成：跳过本窗口打开的那个（它的 HEAD 已经用当前分支 / HEAD 芯片标着）、裸仓库和目录已不在的。
    static func build(_ worktrees: [GitWorktree], excluding root: URL) -> GraphWorktreeTips {
        var tips: [String: [GraphWorktreeTip]] = [:]
        for worktree in worktrees where !worktree.isBare && !worktree.isPrunable && !WorktreesModel.isSame(worktree, as: root) {
            guard let head = worktree.head else { continue }
            tips[head, default: []].append(GraphWorktreeTip(name: worktree.displayName, path: worktree.path))
        }
        return GraphWorktreeTips(tips)
    }
}

/// 芯片点中的是什么：git 引用，或别的工作树。
enum GraphChipTarget: Equatable {
    case ref(GitRef)
    case worktree(GraphWorktreeTip)
}

/// 一行要画的东西，复用时一次性生成（`draw(_:)` 只画不算）。
struct GraphRowContent {
    struct Chip {
        var target: GraphChipTarget
        var text: NSAttributedString
        var fill: NSColor
        /// 放不下全文时退用的紧凑写法（工作树芯片只剩图标）；nil 时放不下就不画。
        var compactText: NSAttributedString?
    }

    /// 工作树芯片：青色系，和分支（强调色）/ tag（黄）/ 远端（灰）区分开；前面一个工作树图标。
    static let worktreeChipText = UD.dynNS(.hex(0x2DD4BF), .hex(0x0B7A72))
    static let worktreeChipFill = UD.dynNS(.hex(0x2DD4BF, 0.15), .hex(0x0FB6AC, 0.14))
    private static let worktreeSymbol: NSImage? = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
        return NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }()

    static func worktreeChip(_ tip: GraphWorktreeTip) -> Chip {
        let name = tip.name.count > 24 ? String(tip.name.prefix(23)) + "…" : tip.name
        let compact = worktreeChipText(name: nil)
        return Chip(target: .worktree(tip), text: worktreeChipText(name: name), fill: worktreeChipFill,
                    compactText: compact.length > 0 ? compact : nil)
    }

    /// 图标 + 名字；`name` 为 nil 时只有图标。
    private static func worktreeChipText(name: String?) -> NSAttributedString {
        let text = NSMutableAttributedString()
        if let symbol = worktreeSymbol {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = CGRect(x: 0, y: -1, width: symbol.size.width, height: symbol.size.height)
            text.append(NSAttributedString(attachment: attachment))
        }
        if let name {
            text.append(NSAttributedString(string: text.length > 0 ? " " + name : name))
        }
        text.addAttributes([.font: CommitRowContent.chipFont, .foregroundColor: worktreeChipText], range: NSRange(location: 0, length: text.length))
        return text
    }

    let sha: String
    let row: GraphRowLayout
    let columnCount: Int
    let chips: [Chip]
    let subject: NSAttributedString
    let author: NSAttributedString
    /// 作者 / 第一位共同作者的首字母（头像占位）；没有共同作者时后者为 nil。
    let authorInitial: String
    let coAuthorInitial: String?
    let date: NSAttributedString
    let sha7: NSAttributedString
    /// 生成时的强调色（变了要重建芯片）。
    let accent: AccentNSPalette

    /// 停在这个提交上的别的工作树（芯片排在引用后面）。
    let worktrees: [GraphWorktreeTip]

    init(commit: GitCommit, row: GraphRowLayout, columnCount: Int, accent: AccentNSPalette, worktrees: [GraphWorktreeTip] = []) {
        sha = commit.sha
        self.row = row
        self.columnCount = columnCount
        self.accent = accent
        self.worktrees = worktrees
        let refChips = commit.refs.compactMap { ref in
            CommitRowContent.chip(for: ref, accent: accent).map { Chip(target: .ref(ref), text: $0.text, fill: $0.fill) }
        }
        // 放不下时从后往前丢：本地分支 / HEAD 最要紧，工作树紧随其后（它说明有人正在这里干活），tag、远端分支在后。
        let primary = refChips.filter { chip in
            switch chip.target {
            case .ref(.localBranch), .ref(.detachedHead): true
            default: false
            }
        }
        let secondary = refChips.filter { chip in
            switch chip.target {
            case .ref(.localBranch), .ref(.detachedHead): false
            default: true
            }
        }
        chips = primary + worktrees.map(Self.worktreeChip) + secondary
        subject = NSAttributedString(string: commit.subject.isEmpty ? " " : commit.subject, attributes: [
            .font: GraphStyle.subjectFont, .foregroundColor: GraphStyle.textColor, .paragraphStyle: GraphStyle.truncatingParagraph,
        ])
        authorInitial = CommitAuthors.initial(commit.author.name)
        coAuthorInitial = commit.coAuthors.first.map { CommitAuthors.initial($0.name) }
        author = NSAttributedString(string: CommitAuthors.attribution(commit), attributes: [
            .font: GraphStyle.metaFont, .foregroundColor: GraphStyle.secondaryColor, .paragraphStyle: GraphStyle.truncatingParagraph,
        ])
        date = NSAttributedString(string: UFormat.relative(commit.author.date), attributes: [
            .font: GraphStyle.metaFont, .foregroundColor: GraphStyle.secondaryColor, .paragraphStyle: GraphStyle.trailingParagraph,
        ])
        sha7 = NSAttributedString(string: commit.shortSHA, attributes: [.font: GraphStyle.shaFont, .foregroundColor: GraphStyle.tertiaryColor])
    }

    /// 描述列（芯片 + 标题）的起点：跟随这一行用到的最右泳道。
    var descriptionX: CGFloat {
        CGFloat(GraphStyle.geometry.descriptionLeadingPadding(for: row, columnCount: columnCount))
    }
}

/// 图谱行的绘制（`GraphCellView.draw` 调用；拆出来是为了结构测试能直接数画了什么）。
enum GraphRowPainter {
    /// 一次绘制的统计（结构测试用）。
    struct Stats: Equatable {
        var segments = 0
        var curves = 0
        var continuations = 0
        var nodes = 0
        var chips = 0
    }

    /// 画图谱区：线段（裁到本行）、延伸出屏幕的短线、节点。返回画了多少东西。
    @discardableResult
    static func drawGraph(_ content: GraphRowContent, in context: CGContext, bounds: CGRect, accent: NSColor) -> Stats {
        var stats = Stats()
        let geometry = GraphStyle.geometry
        let row = content.row
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height))
        context.setLineWidth(CGFloat(geometry.lineWidth))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        // 节点外圈要把穿过它的线「挖掉」，露出底下真实的行底（普通 / 悬停 / 选中各不相同）。
        // 线和节点画进一个透明层，外圈用 clear 混合擦掉，结束时再合成回去。
        if row.vertex != nil { context.beginTransparencyLayer(auxiliaryInfo: nil) }

        for segment in row.segments {
            let path = CGMutablePath()
            switch geometry.path(for: segment, inRow: row.row, columnCount: content.columnCount) {
            case .line(let from, let to):
                path.move(to: CGPoint(x: from.x, y: from.y))
                path.addLine(to: CGPoint(x: to.x, y: to.y))
            case .curve(let from, let control1, let control2, let to):
                path.move(to: CGPoint(x: from.x, y: from.y))
                path.addCurve(to: CGPoint(x: to.x, y: to.y),
                              control1: CGPoint(x: control1.x, y: control1.y),
                              control2: CGPoint(x: control2.x, y: control2.y))
                stats.curves += 1
            }
            context.addPath(path)
            context.setStrokeColor(GraphStyle.laneColor(segment.paletteIndex).cgColor)
            context.strokePath()
            stats.segments += 1
        }

        for continuation in row.continuations {
            guard case .line(let from, let to) = geometry.path(for: continuation, columnCount: content.columnCount) else { continue }
            context.move(to: CGPoint(x: from.x, y: from.y))
            context.addLine(to: CGPoint(x: to.x, y: to.y))
            context.setStrokeColor(GraphStyle.laneColor(continuation.paletteIndex).cgColor.copy(alpha: GraphStyle.continuationAlpha)
                ?? GraphStyle.laneColor(continuation.paletteIndex).cgColor)
            context.setLineDash(phase: 0, lengths: [2, 3])
            context.strokePath()
            context.setLineDash(phase: 0, lengths: [])
            stats.continuations += 1
        }

        if let vertex = row.vertex {
            let center = geometry.nodeCenter(vertex, columnCount: content.columnCount)
            let radius = CGFloat(geometry.nodeRadius)
            let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.setFillColor(GraphStyle.laneColor(vertex.paletteIndex).cgColor)
            context.fillEllipse(in: rect)
            // 描边以圆周为中线，内侧盖住一半。
            // 这里不画卡面色，而是清掉这一圈，选中 / 悬停行上也不会多出一圈深色。
            context.setBlendMode(.clear)
            context.setLineWidth(CGFloat(geometry.nodeStrokeWidth))
            context.strokeEllipse(in: rect)
            context.setBlendMode(.normal)
            if row.isCurrentBranchTip {
                // 当前分支 tip：同大小的节点外加一圈细强调色环（压着上面挖空的那一圈）。
                let ring = CGFloat(geometry.currentBranchRingRadius)
                context.setStrokeColor(accent.cgColor)
                context.setLineWidth(CGFloat(geometry.currentBranchRingWidth))
                context.strokeEllipse(in: CGRect(x: center.x - ring, y: center.y - ring, width: ring * 2, height: ring * 2))
            }
            stats.nodes += 1
            context.endTransparencyLayer()
        }
        context.restoreGState()
        return stats
    }
}
