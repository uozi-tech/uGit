import Foundation
import Testing
@testable import uGit

/// 「在浏览器中打开」的入口：没有 scheme 的地址不交给系统（会弹「应用程序无法打开 -50」）。
@Suite("打开网页")
@MainActor
struct OpenWebPageTests {
    @Test("完整地址照常打开；没有 scheme 的站内相对路径不交出去")
    func skipsSchemelessURLs() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        let repository = try await fixture.openRepository(url)
        defer { repository.stop() }
        var opened: [URL] = []
        repository.onOpenWebPage = { opened.append($0) }

        repository.openWebPage(try #require(URL(string: "/jacky/uGit/actions/runs/12/jobs/0")))
        #expect(opened.isEmpty)
        repository.openWebPage(try #require(URL(string: "https://git.example.com/jacky/uGit/actions/runs/12/jobs/0")))
        #expect(opened.map(\.absoluteString) == ["https://git.example.com/jacky/uGit/actions/runs/12/jobs/0"])
    }
}
