import Foundation

/// 提交上挂的一个引用（分支、远端分支、tag、HEAD）。
///
/// 图谱只用它显示芯片和做过滤，不关心它从哪条 git 命令来。
public struct GraphRef: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        /// 本地分支。
        case head
        /// 远端分支。
        case remote
        case tag
        /// `HEAD` 本身。
        case headRef
    }

    public var kind: Kind
    /// 显示名，如 `main`、`origin/main`、`v1.0`。分支过滤和搜索都匹配这个字段。
    public var name: String
    /// 完整引用名，如 `refs/heads/main`。
    public var fullName: String

    public init(kind: Kind, name: String, fullName: String) {
        self.kind = kind
        self.name = name
        self.fullName = fullName
    }
}

/// 布局和过滤的输入：一行一个提交，按 `git log --topo-order` 的顺序给出（子提交在父提交之前）。
///
/// 只有 `sha` 和 `parents` 参与布局；其余字段给搜索、过滤和节点样式用。
public struct GraphCommitInput: Sendable, Hashable {
    public var sha: String
    /// 父提交 SHA，第一个是 first parent。不在已加载集合里的父提交画成「延伸出屏幕」。
    public var parents: [String]
    public var refs: [GraphRef]
    /// 是否当前分支的 tip（节点外多一圈强调色）。
    public var isCurrentBranchTip: Bool
    /// 提交标题，供搜索。
    public var summary: String
    /// 作者名，供搜索。
    public var authorName: String

    public init(
        sha: String,
        parents: [String],
        refs: [GraphRef] = [],
        isCurrentBranchTip: Bool = false,
        summary: String = "",
        authorName: String = ""
    ) {
        self.sha = sha
        self.parents = parents
        self.refs = refs
        self.isCurrentBranchTip = isCurrentBranchTip
        self.summary = summary
        self.authorName = authorName
    }
}
