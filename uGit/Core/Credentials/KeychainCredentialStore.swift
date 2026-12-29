import Foundation
import GitKit
import Security

/// 钥匙串里的 git 凭据：通用密码项，服务名 `uGit - Git 凭据`，账户为 `https://host[:port]`
/// （不含用户名，见 `GitCredentialHost.withoutUsername`），内容是 `{"username","password"}` 的 JSON。
///
/// 不用 internet password 类型：那是 git 自己的 osxkeychain helper 的地盘，读它的条目会弹钥匙串授权框。
@MainActor
final class KeychainCredentialStore: CredentialStore {
    static let service = "uGit - Git 凭据"

    private struct Payload: Codable {
        var username: String
        var password: String
    }

    private func baseQuery(for host: GitCredentialHost) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: host.withoutUsername.description,
        ]
    }

    func load(for host: GitCredentialHost) -> (username: String, password: String)? {
        var query = baseQuery(for: host)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let payload = try? JSONDecoder().decode(Payload.self, from: data)
        else { return nil }
        return (payload.username, payload.password)
    }

    func save(username: String, password: String, for host: GitCredentialHost) {
        guard let data = try? JSONEncoder().encode(Payload(username: username, password: password)) else { return }
        let query = baseQuery(for: host)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "uGit: \(host.withoutUsername.description)"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    func delete(for host: GitCredentialHost) {
        SecItemDelete(baseQuery(for: host) as CFDictionary)
    }
}

/// 只在内存里的存储（测试用）。
@MainActor
final class InMemoryCredentialStore: CredentialStore {
    private(set) var items: [GitCredentialHost: (username: String, password: String)] = [:]

    func load(for host: GitCredentialHost) -> (username: String, password: String)? {
        items[host.withoutUsername]
    }

    func save(username: String, password: String, for host: GitCredentialHost) {
        items[host.withoutUsername] = (username, password)
    }

    func delete(for host: GitCredentialHost) {
        items[host.withoutUsername] = nil
    }
}
