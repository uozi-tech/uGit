import Foundation

/// 从托管仓库选择器克隆时用哪种地址。默认 HTTPS（凭据经 askpass → uGit 账号自动认证）；
/// 选 SSH 时用平台给的 ssh 地址（走用户自己的密钥），平台没给时退回 HTTPS。
enum CloneRemoteProtocol: String, CaseIterable, Identifiable {
    case https
    case ssh

    static let defaultsKey = DefaultsKey.cloneRemoteProtocol

    var id: String { rawValue }

    var title: String {
        switch self {
        case .https: "HTTPS"
        case .ssh: "SSH"
        }
    }
}

extension HostedRepositorySelection {
    /// 按偏好取克隆地址。
    func remoteURL(preferring preference: CloneRemoteProtocol) -> String {
        if preference == .ssh, let sshURL, !sshURL.isEmpty { return sshURL }
        return cloneURL.absoluteString
    }
}
