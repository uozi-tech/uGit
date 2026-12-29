import Foundation

/// 更改页一个分区的目录树（纯值，可单测；照 Electron 版 `changes-tree-list.tsx`）。
///
/// - 文件挂在目录行下，目录可折叠，按深度缩进；
/// - 只有一个子目录、自己没有文件的目录链压成一行（`Sources/GitKit/Operations`），链上最深那一层的路径
///   当这一行的身份（折叠状态按它记）；
/// - 同一层里目录在前、文件在后，各自按名字（`localizedStandardCompare`）排。
///
/// 建树是线性的：`ChangesModel.sections(for:)` 已按 `treeOrder` 排好（前序、目录在前），这里按出现顺序挂进
/// 前缀树、一次深度优先展开成前序节点表；每个目录记下子树在节点表里的结束位置与文件区间，折叠时整段跳过。
struct ChangeTree {
    /// 本分区的文件，按树的前序（与列表从上到下的顺序一致）。目录的 `files` 是这里的区间。
    let items: [ChangeItem]
    /// 前序节点表（全展开时的行序）。
    let nodes: [Node]
    /// 有没有目录行：全是根目录下的文件时文件行不留折叠箭头的位置（和平铺列表一样）。
    let hasFolders: Bool
    /// 行 id（文件行是 `ChangeItem.id`，目录行是 `folderID`）→ 节点下标。
    private let nodeIndex: [String: Int]

    enum Node {
        /// `end`：子树之后的第一个节点下标（折叠时跳到这里）。
        case folder(ChangeTreeFolder, end: Int)
        /// `item`：在 `items` 里的下标；`parentID`：所在目录行的 id（根下为 nil）。
        case file(item: Int, depth: Int, parentID: String?)
    }

    static let folderIDPrefix = "dir:"

    /// 目录行的 id：`dir:<分区>:<路径>`（与文件行的 `<分区>:<路径>` 不会撞）。
    static func folderID(section: ChangeSection, path: String) -> String {
        "\(folderIDPrefix)\(section.rawValue):\(path)"
    }

    static func isFolderID(_ id: String) -> Bool { id.hasPrefix(folderIDPrefix) }

    init(section: ChangeSection, items input: [ChangeItem]) {
        var builder = Builder(section: section, input: input)
        builder.build()
        items = builder.ordered
        nodes = builder.nodes
        // 除了文件节点就是目录节点。
        hasFolders = builder.nodes.count > builder.ordered.count
        var index: [String: Int] = [:]
        index.reserveCapacity(builder.nodes.count)
        for (offset, node) in builder.nodes.enumerated() {
            switch node {
            case .folder(let folder, _): index[folder.id] = offset
            case .file(let item, _, _): index[builder.ordered[item].id] = offset
            }
        }
        nodeIndex = index
    }

    /// 按折叠状态展开成列表行（前序；折叠的目录只出它自己那一行）。线性。
    func rows(collapsed: Set<String>) -> [ChangeTreeRow] {
        var rows: [ChangeTreeRow] = []
        rows.reserveCapacity(nodes.count)
        var index = 0
        while index < nodes.count {
            switch nodes[index] {
            case .folder(let folder, let end):
                let isCollapsed = collapsed.contains(folder.id)
                rows.append(.folder(folder, collapsed: isCollapsed))
                index = isCollapsed ? end : index + 1
            case .file(let item, let depth, _):
                rows.append(.file(items[item], depth: depth))
                index += 1
            }
        }
        return rows
    }

    func folder(id: String) -> ChangeTreeFolder? {
        guard let index = nodeIndex[id], case .folder(let folder, _) = nodes[index] else { return nil }
        return folder
    }

    /// 目录下（含子目录）的全部文件，按列表顺序。
    func files(in folder: ChangeTreeFolder) -> ArraySlice<ChangeItem> {
        items[folder.files.clamped(to: items.indices)]
    }

    /// 一行（文件或目录）的全部祖先目录 id，由近到远。
    func ancestors(of id: String) -> [String] {
        guard let index = nodeIndex[id] else { return [] }
        var parent: String?
        switch nodes[index] {
        case .folder(let folder, _): parent = folder.parentID
        case .file(_, _, let parentID): parent = parentID
        }
        var result: [String] = []
        while let id = parent, let folder = folder(id: id) {
            result.append(id)
            parent = folder.parentID
        }
        return result
    }

    // MARK: 排序

    /// 树的前序：逐层比较，同一层目录在前、文件在后，再按名字（`localizedStandardCompare`，相同时按字节）。
    /// 每条路径只切一次、各段先转成 `String`（`localizedStandardCompare` 走 NSString，`Substring` 每比一次都要
    /// 先拷成 `String` 再桥接）；比较只看第一处不同的那一层。
    nonisolated static func treeOrder(_ items: [ChangeItem]) -> [ChangeItem] {
        let keyed = items.map { item in
            (item, item.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init))
        }
        return keyed.sorted { lhs, rhs in
            precedes(lhs.1, rhs.1)
        }.map(\.0)
    }

    /// `a` 是否排在 `b` 前面（路径分段）。第 i 段的「种类」：不是最后一段就是目录。
    nonisolated static func precedes(_ a: [String], _ b: [String]) -> Bool {
        let count = min(a.count, b.count)
        for i in 0..<count {
            let aIsFolder = i < a.count - 1
            let bIsFolder = i < b.count - 1
            if aIsFolder != bIsFolder { return aIsFolder }
            if a[i] == b[i] { continue }
            switch a[i].localizedStandardCompare(b[i]) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return a[i] < b[i]
            }
        }
        return a.count < b.count
    }

    // MARK: 建树

    private struct Builder {
        struct Directory {
            var name: Substring
            var path: String
            var folders: [Int] = []
            var folderByName: [Substring: Int] = [:]
            var files: [Int] = []
        }

        let section: ChangeSection
        let input: [ChangeItem]
        var directories = [Directory(name: "", path: "")]
        var ordered: [ChangeItem] = []
        var nodes: [Node] = []
        private var stagedCount = 0
        private var unstagedCount = 0

        init(section: ChangeSection, input: [ChangeItem]) {
            self.section = section
            self.input = input
        }

        mutating func build() {
            for (offset, item) in input.enumerated() {
                let path = item.path
                let parts = path.split(separator: "/", omittingEmptySubsequences: true)
                var current = 0
                if parts.count > 1 {
                    for part in parts.dropLast() {
                        if let next = directories[current].folderByName[part] {
                            current = next
                        } else {
                            let child = directories.count
                            directories.append(Directory(name: part, path: String(path[path.startIndex..<part.endIndex])))
                            directories[current].folders.append(child)
                            directories[current].folderByName[part] = child
                            current = child
                        }
                    }
                }
                directories[current].files.append(offset)
            }
            ordered.reserveCapacity(input.count)
            nodes.reserveCapacity(input.count + directories.count)
            emit(0, depth: 0, parentID: nil)
        }

        /// 深度优先：先子目录（单子目录链压成一行），再本层文件。
        private mutating func emit(_ directory: Int, depth: Int, parentID: String?) {
            for child in directories[directory].folders {
                var last = child
                var names = [directories[child].name]
                while directories[last].files.isEmpty, directories[last].folders.count == 1 {
                    last = directories[last].folders[0]
                    names.append(directories[last].name)
                }
                let node = nodes.count
                let id = ChangeTree.folderID(section: section, path: directories[last].path)
                nodes.append(.file(item: -1, depth: depth, parentID: nil))  // 占位，子树展开后回填
                let start = ordered.count
                let stagedBefore = stagedCount, unstagedBefore = unstagedCount
                emit(last, depth: depth + 1, parentID: id)
                let count = ordered.count - start
                let staged = stagedCount - stagedBefore, unstaged = unstagedCount - unstagedBefore
                let staging: ChangesModel.StagingState = staged == count && unstaged == 0
                    ? .on : (staged == 0 ? .off : .part)
                let folder = ChangeTreeFolder(id: id, section: section, path: directories[last].path,
                                              name: names.joined(separator: "/"), depth: depth, parentID: parentID,
                                              files: start..<ordered.count, staging: staging)
                nodes[node] = .folder(folder, end: nodes.count)
            }
            for file in directories[directory].files {
                let item = input[file]
                nodes.append(.file(item: ordered.count, depth: depth, parentID: parentID))
                ordered.append(item)
                // 目录的勾选状态：全部已暂存 / 全部未暂存 / 其余算部分（与文件行的三态同一判据）。
                switch ChangesModel.stagingState(of: item.entry) {
                case .on: stagedCount += 1
                case .part: stagedCount += 1; unstagedCount += 1
                case .off: break
                }
            }
        }
    }
}

/// 目录行。
struct ChangeTreeFolder: Equatable, Identifiable {
    var id: String
    var section: ChangeSection
    /// 压缩链最深一层的路径（相对仓库根）：右键、忽略、折叠状态都按它。
    var path: String
    /// 显示名：压缩后的整条链，如 `Sources/GitKit/Operations`。
    var name: String
    var depth: Int
    var parentID: String?
    /// 子树里的文件在 `ChangeTree.items` 里的区间。
    var files: Range<Int>
    /// 勾选框三态：子树全部已暂存 / 全部未暂存 / 其余。
    var staging: ChangesModel.StagingState

    var fileCount: Int { files.count }
}

/// 列表的一行：目录（带折叠状态）或文件（带缩进深度）。
enum ChangeTreeRow: Identifiable, Equatable {
    case folder(ChangeTreeFolder, collapsed: Bool)
    case file(ChangeItem, depth: Int)

    var id: String {
        switch self {
        case .folder(let folder, _): folder.id
        case .file(let item, _): item.id
        }
    }

    var isFolder: Bool {
        if case .folder = self { true } else { false }
    }
}
