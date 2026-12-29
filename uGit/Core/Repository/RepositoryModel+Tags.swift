import Foundation
import GitKit

/// tag 的删除与推送（M6；创建在 `RepositoryModel+M4.swift`）。
extension RepositoryModel {
    /// 删除本地 tag；`alsoRemote` 时再删默认 remote 上的同名 tag（联网，走凭据）。
    func deleteTag(_ tag: GitTag, alsoRemote: Bool) {
        let remote = alsoRemote ? defaultRemote : nil
        perform(String(localized: "正在删除 tag \(tag.name)…"), kind: remote == nil ? .other : .push, cancellable: remote != nil,
                failureTitle: String(localized: "删除 tag 失败")) { [weak self, client, root] in
            try await client.deleteTag(tag.name, in: root)
            if let remote, let self {
                try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                    try await client.deleteRemoteTag(tag.name, remote: remote, options: options, in: root)
                }
                self.onNotice?(String(localized: "已删除 tag \(tag.name)（本地与 \(remote)）"), .success)
            } else {
                self?.onNotice?(String(localized: "已删除本地 tag \(tag.name)"), .success)
            }
        }
    }

    /// 只删远端的 tag（本地保留），先确认。
    func confirmDeleteRemoteTag(_ tag: GitTag) {
        guard let remote = defaultRemote else { return }
        confirmation = RepositoryConfirmation(
            title: String(localized: "删除 \(remote) 上的 tag「\(tag.name)」？"),
            message: String(localized: "只删除远端的 tag，本地 tag 保留（之后可重新推送）。其他人已获取的这个 tag 不受影响。"),
            confirmTitle: String(localized: "删除远端 tag"),
            action: { [weak self] in self?.deleteRemoteTag(tag, remote: remote) }
        )
    }

    private func deleteRemoteTag(_ tag: GitTag, remote: String) {
        perform(String(localized: "正在删除远端 tag \(tag.name)…"), kind: .push, cancellable: true,
                failureTitle: String(localized: "删除远端 tag 失败")) { [weak self, client, root] in
            guard let self else { return }
            try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                try await client.deleteRemoteTag(tag.name, remote: remote, options: options, in: root)
            }
            self.onNotice?(String(localized: "已删除 \(remote) 上的 tag \(tag.name)"), .success)
        }
    }

    /// 推送一个 tag 到默认 remote。
    func pushTag(_ tag: GitTag) {
        guard let remote = defaultRemote else {
            onNotice?(String(localized: "没有可推送的远端"), .warning)
            return
        }
        perform(String(localized: "正在推送 tag \(tag.name)…"), kind: .push, cancellable: true,
                failureTitle: String(localized: "推送 tag 失败")) { [weak self, client, root] in
            guard let self else { return }
            try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                try await client.pushTag(tag.name, remote: remote, options: options, in: root)
            }
            self.onNotice?(String(localized: "已推送 tag \(tag.name) 到 \(remote)"), .success)
        }
    }

    /// 推送全部本地 tag（`git push <remote> --tags`）。
    func pushAllTags() {
        guard let remote = defaultRemote else {
            onNotice?(String(localized: "没有可推送的远端"), .warning)
            return
        }
        perform(String(localized: "正在推送全部 tag…"), kind: .push, cancellable: true,
                failureTitle: String(localized: "推送 tag 失败")) { [weak self, client, root] in
            guard let self else { return }
            try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                try await client.pushAllTags(remote: remote, options: options, in: root)
            }
            self.onNotice?(String(localized: "已把全部 tag 推送到 \(remote)"), .success)
        }
    }

    /// 在 tag 指向的提交上检出（分离头指针，先确认）。
    func checkoutTag(_ tag: GitTag) {
        confirmation = RepositoryConfirmation(
            title: String(localized: "检出 tag \(tag.name)？"),
            message: String(localized: "会进入「分离头指针」状态：之后的提交不属于任何分支。"),
            confirmTitle: String(localized: "检出"),
            action: { [weak self] in self?.checkoutDetached("refs/tags/\(tag.name)", label: tag.name) }
        )
    }
}
