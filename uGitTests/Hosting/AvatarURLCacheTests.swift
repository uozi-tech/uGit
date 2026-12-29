import AppKit
import Foundation
import Testing
@testable import uGit

/// 头像按 URL 缓存解码结果：第二次取不再请求，视图在 body 里能同步拿到（不闪首字母）。用 `data:` 地址，不联网。
@Suite("头像 URL 缓存")
@MainActor
struct AvatarURLCacheTests {
    private static func pngDataURL() throws -> URL {
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        return try #require(URL(string: "data:image/png;base64,\(png.base64EncodedString())"))
    }

    @Test("拉到后留在内存里，再取是同一张；并发的取共用一次请求")
    func cachesDecodedImage() async throws {
        let cache = AvatarURLCache()
        let url = try Self.pngDataURL()
        #expect(cache.image(for: url) == nil, "还没拉过：同步取不到，也不发请求")

        async let first = cache.load(url)
        async let second = cache.load(url)
        let (a, b) = await (first, second)
        let image = try #require(a)
        #expect(b === image, "并发的两次取共用同一次请求")
        #expect(cache.image(for: url) === image)
        #expect(await cache.load(url) === image)
    }

    @Test("拉不到（不是图片）返回 nil、不缓存")
    func failureIsNotCached() async throws {
        let cache = AvatarURLCache()
        let url = try #require(URL(string: "data:text/plain;base64,\(Data("not an image".utf8).base64EncodedString())"))
        #expect(await cache.load(url) == nil)
        #expect(cache.image(for: url) == nil)
    }
}
