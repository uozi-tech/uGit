import Foundation
import Testing
@testable import HostingKit

/// 评论里贴图：Gitea 附件接口、GitHub `user-attachments`，以及不支持时的分类。
@Suite("评论贴图上传")
struct CommentImageUploadTests {
    private static let png = CommentImage(data: Data([0x89, 0x50, 0x4E, 0x47]), filename: "截图 1.png", contentType: "image/png")

    @Test("Gitea：multipart 发到 issues/{n}/assets?name=，字段 attachment；返回 browser_download_url")
    func gitea() async throws {
        let server = StubServer()
        let path = "/api/v1/repos/uApps/uGit/issues/448/assets"
        server.on("POST", path, status: 201, body: """
        {"id": 1, "name": "截图 1.png", "uuid": "abc", "browser_download_url": "https://git.example.com:3000/attachments/abc"}
        """)
        let url = try await TestEndpoints.giteaClient(server).uploadCommentImage(owner: "uApps", name: "uGit", number: 448, Self.png)
        #expect(url.absoluteString == "https://git.example.com:3000/attachments/abc")

        let request = try #require(server.requests(to: path).first)
        #expect(request.query["name"] == "截图 1.png")
        let contentType = try #require(request.header("Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let body = try #require(request.body)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains(#"name="attachment"; filename="截图 1.png""#))
        #expect(text.contains("Content-Type: image/png"))
        #expect(body.range(of: Self.png.data) != nil)
    }

    @Test("Gitea：旧版没有附件接口（404）→ unsupported；文件太大（413）带平台原话")
    func giteaFailures() async throws {
        let server = StubServer()
        let path = "/api/v1/repos/uApps/uGit/issues/448/assets"
        let client = TestEndpoints.giteaClient(server)
        server.on("POST", path, status: 404, body: #"{"message": "not found"}"#)
        await #expect(throws: CommentImageUploadError.unsupported) {
            _ = try await client.uploadCommentImage(owner: "uApps", name: "uGit", number: 448, Self.png)
        }
        server.on("POST", path, status: 413, body: #"{"message": "file too large"}"#)
        await #expect(throws: HostingError.http(status: 413, message: "file too large")) {
            _ = try await client.uploadCommentImage(owner: "uApps", name: "uGit", number: 448, Self.png)
        }
    }

    @Test("GitHub：先取仓库数字 id，再把裸字节发到 uploads.github.com/user-attachments/assets；Enterprise 直接 unsupported")
    func gitHub() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World", body: #"{"id": 1296269}"#)
        server.on("POST", "/user-attachments/assets", status: 201, body: #"{"url": "https://github.com/user-attachments/assets/1-2-3"}"#)
        let url = try await TestEndpoints.gitHubClient(server).uploadCommentImage(owner: "octocat", name: "Hello-World", number: 1, Self.png)
        #expect(url.absoluteString == "https://github.com/user-attachments/assets/1-2-3")

        let request = try #require(server.requests(to: "/user-attachments/assets").first)
        #expect(request.url.host() == "uploads.github.com")
        #expect(request.query["repository_id"] == "1296269")
        #expect(request.query["content_type"] == "image/png")
        #expect(request.header("Content-Type") == "image/png")
        #expect(request.body == Self.png.data)

        let enterprise = TestEndpoints.gitHubClient(server, endpoint: TestEndpoints.ghes)
        await #expect(throws: CommentImageUploadError.unsupported) {
            _ = try await enterprise.uploadCommentImage(owner: "octocat", name: "Hello-World", number: 1, Self.png)
        }
    }
}
