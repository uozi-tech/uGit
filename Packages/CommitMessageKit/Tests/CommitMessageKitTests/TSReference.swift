import Foundation
import Testing

/// 原版 TS 实现跑出来的对拍数据（生成脚本见 `Scripts/generate-reference.mts`）。
struct TSReference: Decodable {
    struct PromptCase: Decodable {
        var name: String
        var diff: String
        var rules: [String]
        var prompt: String?
        var token: String
        var expectedSystem: String
        var expectedUser: String
    }

    struct ParseCase: Decodable {
        var raw: String
        var title: String?
        var description: String?
        var error: String?
    }

    var prompts: [PromptCase]
    var parses: [ParseCase]

    static func load() throws -> TSReference {
        let url = try #require(Bundle.module.url(forResource: "ts-reference", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(TSReference.self, from: Data(contentsOf: url))
    }
}
