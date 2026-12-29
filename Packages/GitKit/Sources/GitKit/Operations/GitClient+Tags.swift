import Foundation

/// tag 的删除与推送（创建在 `GitClient+Commits.swift`）。
extension GitClient {
    /// 删除本地 tag。
    public func deleteTag(_ name: String, in repository: URL) async throws {
        try await runner.run(["tag", "--delete", name], in: repository)
    }

    /// 推送一个 tag（`git push <remote> refs/tags/<name>`）。
    public func pushTag(_ name: String, remote: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        try await runNetwork(["push", "--progress", remote, "refs/tags/\(name)"], in: repository, kind: .push, options: options)
    }

    /// 推送全部本地 tag（`git push <remote> --tags`）。
    public func pushAllTags(remote: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        try await runNetwork(["push", "--progress", remote, "--tags"], in: repository, kind: .push, options: options)
    }

    /// 删除远端的 tag（`git push <remote> --delete refs/tags/<name>`）。本地 tag 不动。
    public func deleteRemoteTag(_ name: String, remote: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        try await runNetwork(["push", "--progress", remote, "--delete", "refs/tags/\(name)"], in: repository, kind: .push, options: options)
    }

    /// 远端上的 tag 名（`git ls-remote --tags --refs <remote>`，联网）。用于判断某个 tag 是否已推送。
    public func remoteTagNames(remote: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws -> Set<String> {
        let output = try await runner.run(
            options.globalArguments + ["ls-remote", "--tags", "--refs", remote], in: repository,
            options: GitRunOptions(environment: options.environment, optionalLocks: false)
        )
        var names = Set<String>()
        for line in output.stdoutString.split(whereSeparator: \.isNewline) {
            guard let ref = line.split(separator: "\t").last, ref.hasPrefix("refs/tags/") else { continue }
            names.insert(String(ref.dropFirst("refs/tags/".count)))
        }
        return names
    }
}
