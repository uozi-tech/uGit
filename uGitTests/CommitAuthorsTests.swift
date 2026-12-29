import AppKit
import Foundation
import GitKit
import HostingKit
import Synchronization
import Testing
@testable import uGit

@Suite("提交署名与共同作者头像")
struct CommitAuthorsTests {
    private static func commit(author: String = "张三", email: String = "zs@example.com", coAuthors: [(String, String)] = []) -> GitCommit {
        let signature = GitSignature(name: author, email: email, date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        let trailers = coAuthors.map { "Co-Authored-By: \($0.0) <\($0.1)>" }.joined(separator: "\n")
        return GitCommit(sha: "abc", parents: [], author: signature, committer: signature, refs: [], subject: "s",
                         body: trailers.isEmpty ? "" : "正文\n\n" + trailers)
    }

    @Test("署名：一人 / 两人 / 多人（同 Desktop）；悬停列出全部")
    func attribution() {
        #expect(CommitAuthors.attribution(Self.commit()) == "张三")
        #expect(CommitAuthors.attribution(Self.commit(coAuthors: [("Claude", "noreply@anthropic.com")])) == "张三 和 Claude")
        let many = Self.commit(coAuthors: [("A", "a@x.com"), ("B", "b@x.com")])
        #expect(CommitAuthors.attribution(many) == "张三 和另外 2 人")
        #expect(CommitAuthors.fullList(many) == "张三 <zs@example.com>\nA <a@x.com>\nB <b@x.com>")
        #expect(CommitAuthors.initial(" li si") == "L")
    }

    @Test("可见行请求作者与第一位共同作者的头像，取得到后两边都有图")
    func requestsAuthorAndFirstCoAuthor() async {
        let loads = Mutex<[String]>([])
        let store = AvatarImageStore(resolver: AvatarResolver(accounts: []) { _, _ in nil }) { url in
            loads.withLock { $0.append(url.absoluteString) }
            return AvatarImageStoreTests.png
        }
        let provider = CommitAvatarProvider()
        provider.bind(store: store, model: nil)
        let commit = Self.commit(coAuthors: [("Claude", "noreply@anthropic.com"), ("B", "b@x.com")])

        provider.request([commit])
        await store.waitUntilIdle()

        let urls = loads.withLock { $0 }
        #expect(urls.count == 2)
        #expect(urls.contains { $0.contains("zs@example.com") })
        #expect(urls.contains { $0.contains("noreply@anthropic.com") })
        #expect(!urls.contains { $0.contains("b@x.com") }, "只叠第一位共同作者，其余不请求")
        #expect(provider.author(of: commit) != nil)
        #expect(provider.coAuthor(of: commit) != nil)
        #expect(provider.coAuthor(of: Self.commit()) == nil)
    }

    @Test("叠放头像：共同作者小圆在右下，作者头像在叠放处挖出一圈透明缝")
    func pairedDrawing() throws {
        func solid(_ color: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
        }
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 26, pixelsHigh: 26, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // 不翻转的坐标：作者在左下，共同作者在右上（行里是翻转坐标，视觉上落在右下）。
        CommitRowDecoration.drawAvatars(author: solid(.red), authorFallback: "Z", coAuthor: solid(.blue), coAuthorFallback: "C",
                                        in: NSRect(x: 0, y: 0, width: 26, height: 26))
        NSGraphicsContext.restoreGraphicsState()

        // 像素坐标原点在左上：作者中心 (10, 16)，共同作者中心 (20, 6)，两者之间缝的中线 (15, 10)。
        let author = try #require(rep.colorAt(x: 10, y: 16))
        let coAuthor = try #require(rep.colorAt(x: 20, y: 6))
        let gap = try #require(rep.colorAt(x: 15, y: 10))
        #expect(author.redComponent > 0.8 && author.blueComponent < 0.2)
        #expect(coAuthor.blueComponent > 0.8 && coAuthor.redComponent < 0.2)
        #expect(gap.alphaComponent < 0.1, "叠放处应挖空：\(gap)")
    }
}
