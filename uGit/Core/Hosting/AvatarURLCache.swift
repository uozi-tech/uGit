import AppKit
import Foundation

/// 托管账号头像（PR / Issue 列表、评论、审查者、指派人里的 `AccountAvatar`）按 URL 缓存解码好的图。
///
/// `AsyncImage` 每次新建都从 `.empty` 开始：懒列表的行一被回收重建、换一个选中的 PR，头像就先闪一下首字母再重新
/// 解码（甚至重新请求）。这里在内存里留着解码结果，视图在 body 里同步取，取不到才去拉；同一个地址同时只拉一次。
/// HTTP 层照旧走 `URLSession` 自带的缓存。
final class AvatarURLCache {
    static let shared = AvatarURLCache()

    private let session: URLSession
    private let images = NSCache<NSURL, NSImage>()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]

    init(session: URLSession = .shared, countLimit: Int = 500) {
        self.session = session
        images.countLimit = countLimit
    }

    /// 已经解码好的图（没有就是 nil，不发请求）。
    func image(for url: URL) -> NSImage? {
        images.object(forKey: url as NSURL)
    }

    /// 取图：有缓存直接给；否则拉一次（同一地址并发的调用共用这一次）。失败返回 nil，下次再试。
    func load(_ url: URL) async -> NSImage? {
        if let cached = image(for: url) { return cached }
        if let task = inFlight[url] { return await task.value }
        let session = session
        let task = Task<NSImage?, Never> {
            guard let (data, _) = try? await session.data(from: url) else { return nil }
            return NSImage(data: data)
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { images.setObject(image, forKey: url as NSURL) }
        return image
    }
}
