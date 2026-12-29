import Foundation

/// 要贴进评论的一张图。
public struct CommentImage: Sendable, Hashable {
    public var data: Data
    /// 文件名（带扩展名），也用作 Markdown 里的替代文字。
    public var filename: String
    /// MIME，如 `image/png`。
    public var contentType: String

    public init(data: Data, filename: String, contentType: String) {
        self.data = data
        self.filename = filename
        self.contentType = contentType
    }
}

/// 平台不提供能用的图片上传接口。
public enum CommentImageUploadError: Error, Sendable, Hashable {
    /// GitHub Enterprise Server 没有 `user-attachments` 上传；旧版 Gitea 没有附件接口。
    case unsupported
}

// MARK: - Gitea

extension GiteaClient {
    /// `POST issues/{index}/assets?name=`（multipart，字段 `attachment`）：图挂在 Issue / PR 上，返回能直接引用的下载地址。
    /// 附件大小、类型受站点配置限制，超了平台回 413 / 422，原话带给用户。旧版没有这个接口时回 404 → `unsupported`。
    public func uploadCommentImage(owner: String, name: String, number: Int, _ image: CommentImage) async throws -> URL {
        let url = api.url(["repos", owner, name, "issues", String(number), "assets"],
                          query: [URLQueryItem(name: "name", value: image.filename)])
        let boundary = "uGit-\(UUID().uuidString)"
        let body = Self.multipart(image, field: "attachment", boundary: boundary)
        let response: HTTPResponse
        do {
            response = try await api.send("POST", url, data: body, contentType: "multipart/form-data; boundary=\(boundary)")
        } catch HostingError.notFound {
            throw CommentImageUploadError.unsupported
        }
        let attachment = try JSONCoding.decode(GiteaDTO.Attachment.self, from: response.body)
        guard let link = JSONCoding.url(attachment.browserDownloadUrl) else {
            throw HostingError.decoding("附件响应缺少 browser_download_url")
        }
        return link
    }

    static func multipart(_ image: CommentImage, field: String, boundary: String) -> Data {
        // 文件名里的引号、换行会破坏头部：换成下划线。
        let filename = image.filename.map { "\"\r\n".contains($0) ? "_" : String($0) }.joined()
        var data = Data()
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(Data("Content-Disposition: form-data; name=\"\(field)\"; filename=\"\(filename)\"\r\n".utf8))
        data.append(Data("Content-Type: \(image.contentType)\r\n\r\n".utf8))
        data.append(image.data)
        data.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return data
    }
}

extension GiteaDTO {
    struct Attachment: Decodable, Sendable {
        var browserDownloadUrl: String?
    }
}

// MARK: - GitHub

extension GitHubClient {
    /// GitHub 没有文档化的评论附件接口。这里走 gh 2.99（`--attach`）用的 `uploads.github.com/user-attachments/assets`：
    /// 裸字节、带仓库的数字 id，回 `{ "url": … }`。只有 github.com 有；令牌没有写权限或不被接受时回 404 / 403 / 422，
    /// 调用方据此退回「在浏览器里贴」。GitHub Enterprise（Server 与 ghe.com）直接 `unsupported`。
    public func uploadCommentImage(owner: String, name: String, number: Int, _ image: CommentImage) async throws -> URL {
        guard endpoint.platform == .github else { throw CommentImageUploadError.unsupported }
        let repository = try await api.get(GitHubDTO.RepositoryID.self, api.url(["repos", owner, name]))
        var components = URLComponents(string: "https://uploads.github.com/user-attachments/assets")!
        components.queryItems = [
            URLQueryItem(name: "name", value: image.filename),
            URLQueryItem(name: "content_type", value: image.contentType),
            URLQueryItem(name: "repository_id", value: String(repository.id)),
        ]
        let response = try await api.send("POST", components.url!, data: image.data, contentType: image.contentType)
        let uploaded = try JSONCoding.decode(GitHubDTO.UploadedAsset.self, from: response.body)
        guard let link = JSONCoding.url(uploaded.url) else {
            throw HostingError.decoding("上传响应缺少 url")
        }
        return link
    }
}

extension GitHubDTO {
    struct RepositoryID: Decodable, Sendable { var id: Int64 }
    struct UploadedAsset: Decodable, Sendable { var url: String? }
}
