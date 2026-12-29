import AppKit
import Foundation
import HostingKit
import Observation

/// 提交作者头像：`AvatarResolver`（HostingKit）给出有序候选地址，这里逐个下载、取第一张能解码的图，
/// 内存缓存。只为可见行请求，并发上限 `maxConcurrent`。
///
/// 候选顺序（见 `AvatarResolver`）：已登录账号头像 → Gitea `users/{作者名}` → Gravatar（`d=404`）
/// → GitHub 邮箱头像。全部失败时记为「无头像」，界面画首字母占位，过一段时间才会重试。
@Observable
final class AvatarImageStore {
    typealias LoadData = @Sendable (_ url: URL) async -> Data?

    /// 有新头像到达时 +1，列表据此重画可见行。
    private(set) var version = 0

    @ObservationIgnored private let resolver: AvatarResolver
    @ObservationIgnored private let loadData: LoadData
    @ObservationIgnored private var images: [String: NSImage] = [:]
    @ObservationIgnored private var missing: [String: Date] = [:]
    @ObservationIgnored private var queue: [AvatarIdentity] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored let maxConcurrent: Int
    /// 像素边长（行里 26pt 头像 × 2 倍屏）。
    @ObservationIgnored let pixelSize: Int
    private static let missingRetryInterval: TimeInterval = 10 * 60
    private static let capacity = 2000

    init(resolver: AvatarResolver, maxConcurrent: Int = 4, pixelSize: Int = 64, loadData: @escaping LoadData = AvatarImageStore.download) {
        self.resolver = resolver
        self.maxConcurrent = maxConcurrent
        self.pixelSize = pixelSize
        self.loadData = loadData
    }

    func updateAccounts(_ accounts: [HostingAccount]) {
        let resolver = resolver
        Task { await resolver.updateAccounts(accounts) }
    }

    static func key(_ identity: AvatarIdentity) -> String {
        "\(identity.endpoint?.endpointString ?? "-")|\(identity.email.lowercased())|\(identity.name)"
    }

    func image(for identity: AvatarIdentity) -> NSImage? { images[Self.key(identity)] }

    /// 请求一批（通常是可见行）。已有、进行中、近期失败过的跳过；替换掉尚未开始的旧队列。
    func request(_ identities: [AvatarIdentity]) {
        let date = Date()
        var seen: Set<String> = []
        queue = identities.filter { identity in
            let key = Self.key(identity)
            guard !identity.email.isEmpty, seen.insert(key).inserted,
                  images[key] == nil, !inFlight.contains(key) else { return false }
            if let failedAt = missing[key], date.timeIntervalSince(failedAt) < Self.missingRetryInterval { return false }
            return true
        }
        pump()
    }

    /// 测试用。
    func waitUntilIdle() async {
        while !queue.isEmpty || !inFlight.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func pump() {
        while inFlight.count < maxConcurrent, !queue.isEmpty {
            let identity = queue.removeFirst()
            let key = Self.key(identity)
            inFlight.insert(key)
            let resolver = resolver
            let loadData = loadData
            let size = pixelSize
            Task { [weak self] in
                let candidates = await resolver.candidates(for: identity, size: size)
                var image: NSImage?
                for url in candidates {
                    if let data = await loadData(url), let decoded = NSImage(data: data), decoded.isValid {
                        image = decoded
                        break
                    }
                }
                self?.finish(key, image: image)
            }
        }
    }

    private func finish(_ key: String, image: NSImage?) {
        inFlight.remove(key)
        if images.count > Self.capacity { images.removeAll(keepingCapacity: true) }
        if let image {
            images[key] = image
            missing[key] = nil
            version += 1
        } else {
            missing[key] = Date()
        }
        pump()
    }

    /// 默认下载：只认 2xx 且是图片的响应（Gravatar `d=404` 查不到时返回 404）。
    nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpCookieStorage = nil
        configuration.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 0)
        return URLSession(configuration: configuration)
    }()

    nonisolated static let download: LoadData = { url in
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.mimeType?.hasPrefix("image/") ?? true else { return nil }
        return data
    }
}
