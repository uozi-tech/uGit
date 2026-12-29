import Foundation
import GitKit

/// 语法高亮的**行首状态**表（P2「整文件分词」）：每个 diff 行从哪种跨行结构里开始扫（块注释、三引号
/// 字符串……），让跨行的注释 / 字符串中间行也能正确上色。绘制时只按行查表（`DiffLayout.syntaxState(at:)`），
/// 每行仍只扫自己那一行。
///
/// 两种来源，旧 / 新两侧各推各的：
/// - **整份文件**（`fromBlobs`，同 GitHub Desktop 的 `highlightContents`：读新旧两侧全文，按行号对应）：每侧
///   不超过 `maxBlobBytes`，并逐行核对 diff 里该侧的行文本和全文对得上（工作区在读的间隙被改过、`-w` 下
///   上下文取自另一侧等情况会对不上），对不上的那侧整侧弃用；
/// - **hunk 内连续行**（`fromHunks`，退路）：每个 hunk 从普通状态起，旧侧走「上下文 + 删除」、新侧走
///   「上下文 + 新增」各自往下推。读不到全文（储藏页、超过上限、新增 / 删除文件只有一侧）时用它。
///
/// 每行一个字节，构建在后台，线性一遍。
nonisolated struct DiffSyntaxStates: Sendable {
    /// 每份表一个 id：同一版式换了表（后台读完全文升级上来）时，绘制层据此清行缓存。
    let id = UUID()
    /// 与 `file.hunks[h].lines` 平行：每个 hunk 行的行首状态（删除行取旧侧、上下文与新增取新侧）。
    let hunkLines: [[DiffSyntaxState]]
    /// 新侧全文每行的行首状态（下标 = 行号 - 1），给展开出来的上下文用；只有整份文件来源且新侧核对通过才有。
    let newLines: [DiffSyntaxState]?
    /// 哪一侧用上了整份文件（测试与日志用）。
    let usesOldBlob: Bool
    let usesNewBlob: Bool

    /// 单侧全文的读取上限（同 Desktop 的 `MaxHighlightContentLength`，1 MB）。超过的那侧走 hunk 退路。
    static let maxBlobBytes = 1024 * 1024
    /// diff 里出现的行号超过这么多就不去读全文（1 MB 的文件很难超过这么多行，省得把大文件整个读出来再扔）。
    static let maxBlobLines = 60_000

    /// 只按 hunk 内连续行推。语言没有跨行结构（JSON / YAML / shell）时为 `nil`。
    static func fromHunks(_ file: GitFileDiff, language: DiffSyntaxLanguage?) -> DiffSyntaxStates? {
        guard let language, language.carriesState else { return nil }
        return DiffSyntaxStates(hunkLines: hunkStates(file, language: language), newLines: nil,
                                usesOldBlob: false, usesNewBlob: false)
    }

    /// 用新旧两侧全文推；核对不过、读不到的那侧回到 hunk 退路。两侧都用不上时等同 `fromHunks`。
    static func fromBlobs(_ file: GitFileDiff, language: DiffSyntaxLanguage?, old: DiffSourceLines?, new: DiffSourceLines?) -> DiffSyntaxStates? {
        guard let language, language.carriesState else { return nil }
        let oldStates = old.flatMap { matches($0, file: file, side: .left) ? lineStartStates($0.lines, language: language) : nil }
        let newStates = new.flatMap { matches($0, file: file, side: .right) ? lineStartStates($0.lines, language: language) : nil }
        let fallback = hunkStates(file, language: language)
        guard oldStates != nil || newStates != nil else {
            return DiffSyntaxStates(hunkLines: fallback, newLines: nil, usesOldBlob: false, usesNewBlob: false)
        }
        var hunkLines = fallback
        for (h, hunk) in file.hunks.enumerated() {
            for (l, line) in hunk.lines.enumerated() {
                switch line.kind {
                case .removed:
                    if let oldStates, let number = line.oldLineNumber, number >= 1, number <= oldStates.count {
                        hunkLines[h][l] = oldStates[number - 1]
                    }
                case .added, .context:
                    if let newStates, let number = line.newLineNumber, number >= 1, number <= newStates.count {
                        hunkLines[h][l] = newStates[number - 1]
                    } else if line.kind == .context, let oldStates, let number = line.oldLineNumber,
                              number >= 1, number <= oldStates.count {
                        hunkLines[h][l] = oldStates[number - 1]
                    }
                }
            }
        }
        return DiffSyntaxStates(hunkLines: hunkLines, newLines: newStates,
                                usesOldBlob: oldStates != nil, usesNewBlob: newStates != nil)
    }

    /// 全文每行的行首状态（下标 = 行号 - 1）。
    static func lineStartStates(_ lines: [String], language: DiffSyntaxLanguage) -> [DiffSyntaxState] {
        var states: [DiffSyntaxState] = []
        states.reserveCapacity(lines.count)
        var state = DiffSyntaxState.normal
        for line in lines {
            states.append(state)
            state = DiffSyntaxHighlighter.endState(of: line, language: language, from: state)
        }
        return states
    }

    /// hunk 内连续行推出来的行首状态（退路）。
    static func hunkStates(_ file: GitFileDiff, language: DiffSyntaxLanguage) -> [[DiffSyntaxState]] {
        file.hunks.map { hunk in
            var states: [DiffSyntaxState] = []
            states.reserveCapacity(hunk.lines.count)
            var old = DiffSyntaxState.normal
            var new = DiffSyntaxState.normal
            for line in hunk.lines {
                switch line.kind {
                case .context:
                    states.append(new)
                    // 两侧状态通常一样（没有跨行结构被改动），扫一遍就够。
                    let isSame = old == new
                    new = DiffSyntaxHighlighter.endState(of: line.text, language: language, from: new)
                    old = isSame ? new : DiffSyntaxHighlighter.endState(of: line.text, language: language, from: old)
                case .removed:
                    states.append(old)
                    old = DiffSyntaxHighlighter.endState(of: line.text, language: language, from: old)
                case .added:
                    states.append(new)
                    new = DiffSyntaxHighlighter.endState(of: line.text, language: language, from: new)
                }
            }
            return states
        }
    }

    /// diff 里这一侧的每一行都和全文同一行号的内容一致。
    static func matches(_ source: DiffSourceLines, file: GitFileDiff, side: DiffSide) -> Bool {
        for hunk in file.hunks {
            for line in hunk.lines {
                let number: Int?
                switch (side, line.kind) {
                case (.left, .removed), (.left, .context): number = line.oldLineNumber
                case (.right, .added), (.right, .context): number = line.newLineNumber
                default: number = nil
                }
                guard let number else { continue }
                guard source.line(number) == line.text else { return false }
            }
        }
        return true
    }

    /// 这份 diff 值不值得去读全文：语言有跨行结构，且行号不太大（见 `maxBlobLines`）。
    static func wantsBlobs(_ file: GitFileDiff) -> Bool {
        guard let language = DiffSyntaxLanguage.forPath(file.path), language.carriesState, !file.hunks.isEmpty else { return false }
        let maxLine = file.hunks.map { max($0.oldStart + $0.oldCount, $0.newStart + $0.newCount) }.max() ?? 0
        return maxLine <= maxBlobLines
    }
}

nonisolated extension DiffLayout {
    /// 第 `index` 行开头的语法状态；没有状态表时一律普通（逐行扫）。
    func syntaxState(at index: Int) -> DiffSyntaxState {
        guard let syntax, index >= 0, index < rows.count else { return .normal }
        let row = rows[index]
        switch row.kind {
        case .context, .added, .removed:
            let hunk = Int(row.hunk), line = Int(row.line)
            guard hunk < syntax.hunkLines.count, line >= 0, line < syntax.hunkLines[hunk].count else { return .normal }
            return syntax.hunkLines[hunk][line]
        case .expanded:
            guard let lines = syntax.newLines, row.line >= 1, Int(row.line) <= lines.count else { return .normal }
            return lines[Int(row.line) - 1]
        case .hunkHeader, .gap:
            return .normal
        }
    }

    /// 换一份状态表（版式 id 不变：行没变，只是颜色更准）。
    func withSyntax(_ syntax: DiffSyntaxStates?) -> DiffLayout {
        var copy = self
        copy.syntax = syntax
        return copy
    }
}

nonisolated extension DiffLoader {
    /// 读新旧两侧全文推语法状态，把版式的状态表升级上去；不需要 / 读不到时原样返回。在后台读、推。
    @concurrent
    static func withBlobSyntax(_ content: DiffContent, request: Request, client: GitClient) async -> DiffContent {
        guard case .text(let layout) = content, DiffSyntaxStates.wantsBlobs(layout.file) else { return content }
        let file = layout.file
        let sides = DiffBlobSource.sides(for: request.target, file: file)
        // 新侧全文多半在加载时就读过了（`DiffLoader.load` 读末段行数 / 展开上下文），不再为它起一个 git。
        let loadedNew = layout.source.flatMap { $0.count <= DiffSyntaxStates.maxBlobLines ? $0 : nil }
        async let oldLines = read(sides.old, request: request, client: client)
        async let newLines = loadedNew == nil ? read(sides.new, request: request, client: client) : loadedNew
        let (old, new) = await (oldLines, newLines)
        guard !Task.isCancelled, old != nil || new != nil else { return content }
        let states = DiffSyntaxStates.fromBlobs(file, language: DiffSyntaxLanguage.forPath(file.path), old: old, new: new)
        return .text(layout.withSyntax(states))
    }

    private static func read(_ source: DiffBlobSource?, request: Request, client: GitClient) async -> DiffSourceLines? {
        guard let source, let data = try? await source.read(repository: request.repository, client: client),
              data.count <= DiffSyntaxStates.maxBlobBytes
        else { return nil }
        return DiffSourceLines(data: data)
    }
}
