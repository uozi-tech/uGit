import Foundation
import HostingKit
import Security

/// 账号 token 的存取。App 用 `KeychainTokenStore`，单测用 `InMemoryTokenStore`（不碰真实钥匙串）。
///
/// 键是（服务名，账号名）：服务名 `uGit - <endpoint>`（Debug 构建 `uGit Dev - <endpoint>`），
/// 账号名是 login —— 与 Electron 版（keytar）完全一致，M7 迁移时能直接读到旧 token。
protocol TokenStore: AnyObject {
    func token(service: String, account: String) -> String?
    func setToken(_ token: String, service: String, account: String) throws
    func deleteToken(service: String, account: String)
}

extension TokenStore {
    func token(for account: HostingAccount, isDevelopmentBuild: Bool) -> String? {
        token(service: account.keychainService(isDevelopmentBuild: isDevelopmentBuild), account: account.login)
    }
}

/// 钥匙串写入失败（用户拒绝访问、钥匙串被锁等）。
struct TokenStoreError: Error, Equatable {
    var status: OSStatus

    var message: String {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return String(localized: "无法把令牌保存到钥匙串：\(detail)")
    }
}

/// 登录钥匙串里的通用密码条目（`kSecClassGenericPassword`）。
///
/// 用传统（文件型）钥匙串而不是 data protection keychain：后者需要 keychain-access-groups
/// entitlement 与描述文件，而 uGit 刻意不带任何需要描述文件的 entitlement；Electron 版的条目也在这里。
final class KeychainTokenStore: TokenStore {
    func token(service: String, account: String) -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
        return token
    }

    func setToken(_ token: String, service: String, account: String) throws {
        let data = Data(token.utf8)
        let query = baseQuery(service: service, account: account)
        let update = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(query as CFDictionary, update)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = service
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw TokenStoreError(status: status) }
    }

    func deleteToken(service: String, account: String) {
        SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// 内存实现：单测，以及作为测试宿主运行时的 App。
final class InMemoryTokenStore: TokenStore {
    private var tokens: [String: String] = [:]

    func token(service: String, account: String) -> String? { tokens[key(service, account)] }

    func setToken(_ token: String, service: String, account: String) throws {
        tokens[key(service, account)] = token
    }

    func deleteToken(service: String, account: String) {
        tokens[key(service, account)] = nil
    }

    private func key(_ service: String, _ account: String) -> String { "\(service)\u{0}\(account)" }
}
