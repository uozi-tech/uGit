import Foundation
import HostingKit

/// 从 Info.plist 读 GitHub OAuth App 的 client id（值来自 `Config/OAuth.xcconfig` → 不入库的 `OAuth.local.xcconfig`）。
///
/// 设备码流程只要 client id，不需要 secret 与回调地址。没配置（空串、xcconfig 变量未展开留下 `$(…)`、
/// 示例占位 `your-…`）时 `configuration` 为 nil：账号页提示「未配置 GitHub OAuth App」并只提供令牌登录。
enum GitHubOAuthSettings {
    static let clientIDKey = "UGitGitHubClientID"

    static func configuration(infoDictionary: [String: Any]?) -> GitHubOAuthConfiguration? {
        guard let clientID = value(infoDictionary?[clientIDKey]) else { return nil }
        return GitHubOAuthConfiguration(clientID: clientID)
    }

    private static func value(_ raw: Any?) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.hasPrefix("$("), !text.hasPrefix("your-") else { return nil }
        return text
    }
}
