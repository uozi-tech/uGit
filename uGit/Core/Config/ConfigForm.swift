import Foundation
import GitKit

/// 配置页左侧表单里的一个远端。
struct ConfigFormRemote: Identifiable, Equatable {
    let id: UUID
    /// 草稿里对应的节名（`remote.<名字>`）；新加、还没写进草稿的为 `nil`。
    var originalName: String?
    var name: String
    var url: String

    init(id: UUID = UUID(), originalName: String?, name: String, url: String) {
        self.id = id
        self.originalName = originalName
        self.name = name
        self.url = url
    }

    /// 名字、URL 都填了（新远端要两样齐了才写进草稿）。
    fileprivate var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    fileprivate var trimmedURL: String { url.trimmingCharacters(in: .whitespaces) }

    /// 这一行的修改能不能写进草稿：名字非空，且是已有远端或 URL 也填了。
    fileprivate var isApplicable: Bool { !trimmedName.isEmpty && (originalName != nil || !trimmedURL.isEmpty) }
}

/// 表单的值（user.name / user.email / 远端），以及它和草稿之间的换算。纯值，可单测。
///
/// 表单 → 草稿：`edits(against:)` 算出相对草稿解析结果的修改，交给 git 改写草稿文本（转义、节的位置都按 git 的规矩）。
/// 草稿 → 表单：`init(entries:reusing:)` 从解析结果重建，保留行的 id（SwiftUI 不重建文本框）和还没填完的新远端行。
struct ConfigFormValues: Equatable {
    var name = ""
    var email = ""
    var remotes: [ConfigFormRemote] = []

    init(name: String = "", email: String = "", remotes: [ConfigFormRemote] = []) {
        self.name = name
        self.email = email
        self.remotes = remotes
    }

    init(entries: [GitConfigEntry], reusing previous: ConfigFormValues? = nil) {
        name = Self.value("user.name", in: entries) ?? ""
        email = Self.value("user.email", in: entries) ?? ""
        let previousIDs = Dictionary((previous?.remotes ?? []).compactMap { remote in remote.originalName.map { ($0, remote.id) } },
                                     uniquingKeysWith: { first, _ in first })
        remotes = Self.remotes(in: entries).map { remote in
            ConfigFormRemote(id: previousIDs[remote.name] ?? UUID(), originalName: remote.name, name: remote.name, url: remote.url)
        }
        // 新加、还没写进草稿的行（名字或 URL 没填完）留着，用户接着填。
        remotes += (previous?.remotes ?? []).filter { $0.originalName == nil && !$0.isApplicable }
    }

    // MARK: - 解析结果

    /// 一项配置的值（同名多项取最后一个，和 git 一样）。布尔简写返回 `nil`。
    static func value(_ key: String, in entries: [GitConfigEntry]) -> String? {
        entries.last { $0.key == key }?.value
    }

    /// 草稿里的远端（按出现顺序；URL 取第一个）。
    static func remotes(in entries: [GitConfigEntry]) -> [ConfigEditorModel.Remote] {
        var names: [String] = []
        var urls: [String: String] = [:]
        for entry in entries where entry.section == "remote" {
            guard let name = entry.subsection else { continue }
            if !names.contains(name) { names.append(name) }
            if entry.name == "url", urls[name] == nil { urls[name] = entry.value ?? "" }
        }
        return names.map { ConfigEditorModel.Remote(name: $0, url: urls[$0] ?? "") }
    }

    // MARK: - 表单 → 草稿

    /// 表单相对草稿（`entries`）的修改。空身份 = 删除这一项（回落到全局配置）。
    func edits(against entries: [GitConfigEntry]) -> [GitConfigEdit] {
        var edits: [GitConfigEdit] = []
        func identity(_ key: String, _ value: String) {
            let current = Self.value(key, in: entries) ?? ""
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard trimmed != current else { return }
            edits.append(trimmed.isEmpty ? .unset(key: key) : .set(key: key, value: trimmed))
        }
        identity("user.name", name)
        identity("user.email", email)

        let original = Self.remotes(in: entries)
        let originalURLs = Dictionary(original.map { ($0.name, $0.url) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(remotes.compactMap(\.originalName))
        for removed in original.map(\.name) where !kept.contains(removed) {
            edits.append(.removeSection("remote.\(removed)"))
        }
        for remote in remotes where remote.isApplicable {
            let name = remote.trimmedName
            let url = remote.trimmedURL
            if let originalName = remote.originalName {
                guard originalURLs[originalName] != nil else { continue }
                if originalName != name { edits.append(.renameSection(from: "remote.\(originalName)", to: "remote.\(name)")) }
                if originalURLs[originalName] != url { edits.append(.set(key: "remote.\(name).url", value: url)) }
            } else {
                edits.append(.set(key: "remote.\(name).url", value: url))
                edits.append(.set(key: "remote.\(name).fetch", value: "+refs/heads/*:refs/remotes/\(name)/*"))
            }
        }
        return edits
    }

    /// `applied`（写进草稿那一刻的表单）已经由 git 写进草稿之后：对应的行记下新的节名。
    /// `self` 是现在的表单（写草稿期间用户可能接着改了），只改 `originalName`，不动用户看得见的值。
    func markingApplied(_ applied: ConfigFormValues) -> ConfigFormValues {
        let appliedNames = Dictionary(applied.remotes.filter(\.isApplicable).map { ($0.id, $0.trimmedName) },
                                      uniquingKeysWith: { first, _ in first })
        var result = self
        for index in result.remotes.indices {
            if let name = appliedNames[result.remotes[index].id] { result.remotes[index].originalName = name }
        }
        return result
    }
}
