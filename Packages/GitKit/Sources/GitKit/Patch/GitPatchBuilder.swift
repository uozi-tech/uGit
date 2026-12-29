import Foundation

/// diff 里一行的位置：`GitFileDiff.hunks[hunk].lines[line]`。按行暂存时用它标记选中的行。
public struct GitDiffLineID: Hashable, Sendable, Comparable {
    public var hunk: Int
    public var line: Int

    public init(hunk: Int, line: Int) {
        self.hunk = hunk
        self.line = line
    }

    public static func < (lhs: GitDiffLineID, rhs: GitDiffLineID) -> Bool {
        (lhs.hunk, lhs.line) < (rhs.hunk, rhs.line)
    }
}

extension GitFileDiff {
    /// 某个 hunk 里所有改动行（新增 / 删除）的位置，「暂存此块」用。
    public func changeLineIDs(inHunk hunkIndex: Int) -> Set<GitDiffLineID> {
        guard hunks.indices.contains(hunkIndex) else { return [] }
        var ids: Set<GitDiffLineID> = []
        for (lineIndex, line) in hunks[hunkIndex].lines.enumerated() where line.kind != .context {
            ids.insert(GitDiffLineID(hunk: hunkIndex, line: lineIndex))
        }
        return ids
    }

    /// 全部改动行的位置。
    public var allChangeLineIDs: Set<GitDiffLineID> {
        hunks.indices.reduce(into: []) { $0.formUnion(changeLineIDs(inHunk: $1)) }
    }
}

/// 生成的补丁要怎么用。
public enum GitPatchDirection: Sendable, Equatable {
    /// 正向应用：按行**暂存**（diff 来自「工作区 vs 暂存区」或未跟踪文件，`git apply --cached`）。
    case forward
    /// 反向应用：按行**取消暂存**（diff 来自「暂存区 vs HEAD」，`git apply --cached --reverse`）
    /// 或按行**丢弃**（diff 来自「工作区 vs 暂存区」，`git apply --reverse` 作用于工作区）。
    case reverse
}

public enum GitPatchError: Error, Sendable, Equatable {
    /// 二进制文件没有行可选。
    case binaryFile
    /// diff 文本里有非 UTF-8 字节（解析时被替换成了 U+FFFD），还原不出原始字节，不能按行生成补丁。
    case undecodableText(path: String)
}

/// 按行暂存 / 取消暂存 / 丢弃的补丁生成（纯函数）。
///
/// 输入是解析好的单文件 diff 和选中的改动行，输出一份能被 `git apply` 接受的补丁。思路同
/// GitHub Desktop 的 `formatPatch`：
///
/// - **正向**（暂存）：补丁按「旧侧 = 暂存区」应用。旧侧必须原样保留，所以上下文行照抄；
///   选中的 `+` / `-` 照抄；**未选中的 `-` 改成上下文**（这行还留在暂存区里）；**未选中的 `+`
///   直接丢掉**（不进暂存区）。
/// - **反向**（取消暂存 / 丢弃）：补丁按「新侧 = 目标（暂存区或工作区）」反向应用。新侧必须原样
///   保留：**未选中的 `+` 改成上下文**（这行留在目标里）；**未选中的 `-` 丢掉**。
///
/// 这样「被应用的那一侧」（正向的旧侧、反向的新侧）与原 diff 完全一致，起始行号直接沿用原值；
/// 另一侧的行数重新计算，起始行号按前面各块累计的行数差推出（git 应用时不看它，只校验行数）。
/// 没有选中任何改动行的 hunk 整块省略。
///
/// 文件头：
/// - 新增文件：正向时保留 `new file mode`（只暂存了部分行也是新文件）；反向时只有**全部**行都
///   选中才保留（整文件取消暂存 / 丢弃 = 删除），否则写成普通修改，文件留着。
/// - 删除文件：反向时保留 `deleted file mode`（恢复选中的行，即重建一个只含这些行的文件）；
///   正向时只有全部选中才是删除，否则写成普通修改。
/// - 重命名 / 复制：正向时带 `rename from / to`（暂存区里一并改名）；反向时只对新路径做内容
///   修改，改名本身保留（要撤销改名请整文件取消暂存）。
/// - 模式变化不进按行补丁：只处理内容。
///
/// 末尾无换行（`\ No newline at end of file`）：选择改变了某一侧的最后一行时，标记要跟着挪。
/// 规则是「被推导的那一侧」上只有最后一行能缺换行：
/// - 推导侧独有的行（正向的 `+`、反向的 `-`）不是最后一行时，去掉缺换行标记；
/// - 上下文行（两侧都有）缺换行却不是推导侧最后一行时，拆成一对 `-` / `+`：被应用的那一侧
///   保持缺换行，推导侧补上换行。
public enum GitPatchBuilder {
    /// - Returns: 补丁文本；选中的行里没有任何新增 / 删除行时返回 `nil`。
    public static func patch(
        for file: GitFileDiff,
        selecting selection: Set<GitDiffLineID>,
        direction: GitPatchDirection
    ) throws -> String? {
        if file.isBinary { throw GitPatchError.binaryFile }

        var body = ""
        var delta = 0  // 前面已输出的块里「推导侧行数 − 被应用侧行数」的累计
        var derivedLineCount = 0
        var allChangesSelected = true

        for (hunkIndex, hunk) in file.hunks.enumerated() {
            var lines: [PatchLine] = []
            var hasChange = false
            for (lineIndex, line) in hunk.lines.enumerated() {
                let selected = selection.contains(GitDiffLineID(hunk: hunkIndex, line: lineIndex))
                if line.kind != .context, !selected { allChangesSelected = false }
                switch (line.kind, direction) {
                case (.context, _):
                    lines.append(PatchLine(marker: " ", text: line.text, missingNewline: line.missingNewlineAtEnd))
                case (.added, .forward), (.removed, .reverse):
                    // 推导侧独有：选中则保留，否则丢掉。
                    if selected {
                        lines.append(PatchLine(marker: line.kind == .added ? "+" : "-", text: line.text, missingNewline: line.missingNewlineAtEnd))
                        hasChange = true
                    }
                case (.removed, .forward), (.added, .reverse):
                    // 被应用侧的行：选中则保留改动，否则变成上下文。
                    if selected {
                        lines.append(PatchLine(marker: line.kind == .added ? "+" : "-", text: line.text, missingNewline: line.missingNewlineAtEnd))
                        hasChange = true
                    } else {
                        lines.append(PatchLine(marker: " ", text: line.text, missingNewline: line.missingNewlineAtEnd))
                    }
                }
            }
            guard hasChange else { continue }
            if lines.contains(where: { $0.text.unicodeScalars.contains("\u{FFFD}") }) {
                throw GitPatchError.undecodableText(path: file.path)
            }
            normalizeMissingNewlines(&lines, direction: direction)

            let oldCount = lines.count(where: { $0.marker != "+" })
            let newCount = lines.count(where: { $0.marker != "-" })
            let oldStart: Int
            let newStart: Int
            switch direction {
            case .forward:
                oldStart = hunk.oldStart
                newStart = derivedStart(relevantStart: hunk.oldStart, relevantCount: oldCount, derivedCount: newCount, delta: delta)
                delta += newCount - oldCount
                derivedLineCount += newCount
            case .reverse:
                newStart = hunk.newStart
                oldStart = derivedStart(relevantStart: hunk.newStart, relevantCount: newCount, derivedCount: oldCount, delta: delta)
                delta += oldCount - newCount
                derivedLineCount += oldCount
            }

            body += "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@\n"
            for line in lines {
                body += String(line.marker) + line.text + "\n"
                if line.missingNewline {
                    body += "\\ No newline at end of file\n"
                }
            }
        }

        guard !body.isEmpty else { return nil }
        return header(for: file, direction: direction, wholeFile: allChangesSelected, derivedEmpty: derivedLineCount == 0) + body
    }

    // MARK: - 内部

    private struct PatchLine {
        var marker: Character
        var text: String
        var missingNewline: Bool
    }

    /// 推导侧的起始行号。行数为 0 的一侧，起始行号指「插入点之前那一行」，所以和行数非 0 的一侧差 1。
    static func derivedStart(relevantStart: Int, relevantCount: Int, derivedCount: Int, delta: Int) -> Int {
        var start = relevantStart + delta
        if relevantCount == 0, derivedCount > 0 { start += 1 }
        if relevantCount > 0, derivedCount == 0 { start -= 1 }
        return max(start, 0)
    }

    /// 让推导侧只有最后一行可以缺换行（见类型文档）。
    private static func normalizeMissingNewlines(_ lines: inout [PatchLine], direction: GitPatchDirection) {
        let derivedOnly: Character = direction == .forward ? "+" : "-"
        let derivedIndices = lines.indices.filter { lines[$0].marker == " " || lines[$0].marker == derivedOnly }
        guard let lastDerived = derivedIndices.last else { return }

        var appended: [PatchLine] = []
        var result: [PatchLine] = []
        result.reserveCapacity(lines.count + 1)
        for index in lines.indices {
            var line = lines[index]
            guard line.missingNewline, index != lastDerived, derivedIndices.contains(index) else {
                result.append(line)
                continue
            }
            if line.marker == derivedOnly {
                line.missingNewline = false
                result.append(line)
                continue
            }
            // 上下文行：拆成一对。被应用的一侧保持缺换行，推导侧补换行。
            switch direction {
            case .forward:
                // 它是旧侧最后一行，后面只剩 `+` 行：`-X`（缺换行）紧跟 `+X`。
                result.append(PatchLine(marker: "-", text: line.text, missingNewline: true))
                result.append(PatchLine(marker: "+", text: line.text, missingNewline: false))
            case .reverse:
                // 它是新侧最后一行，后面只剩 `-` 行：`-X` 留在原位，`+X`（缺换行）放到块末尾。
                result.append(PatchLine(marker: "-", text: line.text, missingNewline: false))
                appended.append(PatchLine(marker: "+", text: line.text, missingNewline: true))
            }
        }
        lines = result + appended
    }

    private static func header(for file: GitFileDiff, direction: GitPatchDirection, wholeFile: Bool, derivedEmpty: Bool) -> String {
        let oldPath = file.oldPath ?? file.path
        let newPath = file.newPath ?? file.path
        var lines: [String] = []

        func modification(_ path: String) {
            lines.append("diff --git \(quote("a/" + path)) \(quote("b/" + path))")
            lines.append("--- \(quote("a/" + path))")
            lines.append("+++ \(quote("b/" + path))")
        }

        switch file.change {
        case .added:
            if direction == .forward || (wholeFile && derivedEmpty) {
                lines.append("diff --git \(quote("a/" + newPath)) \(quote("b/" + newPath))")
                lines.append("new file mode \(file.newMode ?? "100644")")
                lines.append("--- /dev/null")
                lines.append("+++ \(quote("b/" + newPath))")
            } else {
                modification(newPath)
            }
        case .deleted:
            if direction == .reverse || (wholeFile && derivedEmpty) {
                lines.append("diff --git \(quote("a/" + oldPath)) \(quote("b/" + oldPath))")
                lines.append("deleted file mode \(file.oldMode ?? "100644")")
                lines.append("--- \(quote("a/" + oldPath))")
                lines.append("+++ /dev/null")
            } else {
                modification(oldPath)
            }
        case .renamed, .copied:
            if direction == .forward, oldPath != newPath {
                let verb = if case .copied = file.change { "copy" } else { "rename" }
                lines.append("diff --git \(quote("a/" + oldPath)) \(quote("b/" + newPath))")
                lines.append("\(verb) from \(quote(oldPath))")
                lines.append("\(verb) to \(quote(newPath))")
                lines.append("--- \(quote("a/" + oldPath))")
                lines.append("+++ \(quote("b/" + newPath))")
            } else {
                modification(newPath)
            }
        case .modified, .modeChanged:
            modification(newPath)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 补丁里的路径：含空格、引号、反斜杠或控制字符时按 git 的 C 风格加引号（`git apply` 能识别），
    /// 其余原样输出（非 ASCII 字节不转义，`git apply` 按字节处理）。
    static func quote(_ path: String) -> String {
        let needsQuoting = path.unicodeScalars.contains { scalar in
            scalar == " " || scalar == "\"" || scalar == "\\" || scalar.value < 0x20 || scalar.value == 0x7F
        }
        guard needsQuoting else { return path }
        var bytes: [UInt8] = [UInt8(ascii: "\"")]
        func append(_ text: String) { bytes.append(contentsOf: text.utf8) }
        for byte in path.utf8 {
            switch byte {
            case UInt8(ascii: "\""): append("\\\"")
            case UInt8(ascii: "\\"): append("\\\\")
            case 0x09: append("\\t")
            case 0x0A: append("\\n")
            case 0x0D: append("\\r")
            case 0x00..<0x20, 0x7F: append(String(format: "\\%03o", byte))
            default: bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "\""))
        return String(decoding: bytes, as: UTF8.self)
    }
}
