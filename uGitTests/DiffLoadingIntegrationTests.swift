import AppKit
import Foundation
import GitKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import uGit

/// M6 diff 的加载链路，对真实临时仓库（`UIFixture` 的隔离 git）：图片新旧两侧的读取（工作区 / 暂存区 /
/// 提交）、大图降采样、展开上下文按需补读文件（三种比较对象各从哪读）、重载保留展开、忽略空白重跑与禁用按行暂存。
@MainActor
@Suite("diff 加载集成", .serialized)
struct DiffLoadingIntegrationTests {
    /// 纯色 PNG。
    static func png(width: Int, height: Int, gray: CGFloat = 0.5) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func load(_ slot: DiffSlot, _ request: DiffLoader.Request, _ fixture: UIFixture) async -> DiffContent? {
        slot.load(request, client: fixture.environment.client)
        await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isLoading }
        if case .loaded(let content) = slot.state { return content }
        Issue.record("没加载出来：\(slot.state)")
        return nil
    }

    @Test("图片：工作区（旧 = 暂存区）、暂存区（旧 = HEAD）、提交（旧 = 父提交）各自读到对的两侧；新增文件只有新侧")
    func imageSides() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("img")
        let file = repo.appendingPathComponent("logo.png")
        let v1 = try Self.png(width: 40, height: 30)
        let v2 = try Self.png(width: 64, height: 48, gray: 0.2)
        let v3 = try Self.png(width: 20, height: 10, gray: 0.8)
        try v1.write(to: file)
        try await fixture.git("add", "--all", in: repo)
        try await fixture.git("commit", "--quiet", "-m", "v1", in: repo)
        try v2.write(to: file)
        try await fixture.git("add", "logo.png", in: repo)
        try v3.write(to: file)
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))

        func sizes(_ content: DiffContent?) -> [Int]? {
            guard case .image(let pair) = content else { return nil }
            return [pair.old?.pixelWidth ?? -1, pair.old?.pixelHeight ?? -1, pair.new?.pixelWidth ?? -1, pair.new?.pixelHeight ?? -1]
        }

        let working = await load(slot, DiffLoader.Request(repository: repo, target: .workingTree, paths: ["logo.png"]), fixture)
        #expect(sizes(working) == [64, 48, 20, 10])
        if case .image(let pair) = working {
            #expect(pair.old?.byteCount == v2.count)
            #expect(pair.new?.byteCount == v3.count)
            #expect(pair.byteDelta == v3.count - v2.count)
            #expect(pair.old?.decoded == true && pair.new?.decoded == true)
        }
        let staged = await load(slot, DiffLoader.Request(repository: repo, target: .staged, paths: ["logo.png"]), fixture)
        #expect(sizes(staged) == [40, 30, 64, 48])

        try await fixture.git("commit", "--quiet", "-m", "v2", in: repo)
        let commit = await load(slot, DiffLoader.Request(repository: repo, target: .commit("HEAD"), paths: ["logo.png"]), fixture)
        #expect(sizes(commit) == [40, 30, 64, 48])
        // 根提交：图片是新增的，没有旧侧。
        let root = await load(slot, DiffLoader.Request(repository: repo, target: .commit("HEAD~1"), paths: ["logo.png"]), fixture)
        if case .image(let pair) = root {
            #expect(pair.old == nil)
            #expect(pair.new?.pixelWidth == 40)
        } else {
            Issue.record("根提交里的图片应显示为图片：\(String(describing: root))")
        }
    }

    @Test("大图降采样：位图长边不超过上限，尺寸仍报原图像素")
    func downsample() throws {
        let data = try Self.png(width: 4000, height: 1000)
        let side = DiffImageDecoder.decode(data, path: "big.png")
        #expect(side.pixelWidth == 4000)
        #expect(side.pixelHeight == 1000)
        let image = try #require(side.image?.cgImage)
        #expect(max(image.width, image.height) <= DiffImageDecoder.maxPixelSize)
        #expect(!DiffImageDecoder.decode(Data("not an image".utf8), path: "x.png").decoded)
    }

    @Test("SVG：默认按文本 diff；切到图片后按图片读两侧")
    func svgToggle() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("svg")
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="20"><rect width="10" height="20" fill="red"/></svg>"#
        try await fixture.commit(["a.svg": svg + "\n"], message: "init", in: repo)
        try (svg.replacingOccurrences(of: "red", with: "blue") + "\n").write(to: repo.appendingPathComponent("a.svg"), atomically: true, encoding: .utf8)
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        let text = await load(slot, DiffLoader.Request(repository: repo, target: .workingTree, paths: ["a.svg"]), fixture)
        #expect(text?.textLayout != nil)
        slot.setPrefersImage(true)
        await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isLoading }
        guard case .loaded(.image(let pair)) = slot.state else {
            Issue.record("切到图片后应是图片：\(slot.state)")
            return
        }
        #expect(pair.old?.byteCount ?? 0 > 0)
        #expect(pair.new?.byteCount ?? 0 > 0)
    }

    /// 60 行的文件改第 30 行：上下各 3 行上下文，前面隐藏 26 行、后面隐藏 27 行（未知，读文件后得知）。
    private func makeLongFile(_ fixture: UIFixture) async throws -> URL {
        let repo = try await fixture.makeRepository("long")
        let lines = (1...60).map { "line \($0)" }
        try await fixture.commit(["f.txt": lines.joined(separator: "\n") + "\n"], message: "init", in: repo)
        return repo
    }

    private func write(_ repo: URL, _ transform: (Int) -> String) throws {
        let text = (1...60).map(transform).joined(separator: "\n") + "\n"
        try text.write(to: repo.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
    }

    private func expand(_ slot: DiffSlot, _ action: DiffExpandAction) async {
        slot.expand(action)
        await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isExpanding }
    }

    @Test("展开上下文（工作区）：先读磁盘全文，向下 / 向上 / 全部，末段读完后知道行数；diff 本身不重跑")
    func expandWorkingTree() async throws {
        let fixture = try UIFixture()
        let repo = try await makeLongFile(fixture)
        try write(repo) { $0 == 30 ? "LINE 30" : "line \($0)" }
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        let request = DiffLoader.Request(repository: repo, target: .workingTree, paths: ["f.txt"])
        let initial = try #require(await load(slot, request, fixture)?.textLayout)
        #expect(initial.options.expandable)
        // 新侧不大：首次加载就预读了全文，末段行数已知（34...60 共 27 行）。
        #expect(initial.gaps.map(\.count) == [26, 27])
        #expect(initial.source?.count == 60)

        await expand(slot, .up(gap: 0, count: 20))
        let afterUp = try #require(slot.state.textLayout)
        #expect(afterUp.source?.count == 60)
        #expect(afterUp.revealed == IndexSet(integersIn: 7..<27))
        #expect(afterUp.gaps.first?.count == 6)
        // 露出的行紧挨着 hunk 头之前，行号对得上。
        let header = afterUp.hunkHeaderRows[0]
        #expect(afterUp.text(at: header - 1) == "line 26")
        #expect(afterUp.lineNumbers(at: header - 1).old == 26)
        // 末段：读过文件后知道还剩 27 行（34...60）。
        #expect(afterUp.gaps.last?.count == 27)
        await expand(slot, .all(gap: afterUp.gaps.count - 1))
        let afterAll = try #require(slot.state.textLayout)
        #expect(afterAll.text(at: afterAll.rowCount - 1) == "line 60")
        #expect(afterAll.gaps.count == 1)
        // 文件监听式重载（同一请求）：展开的行保留。
        slot.load(request, client: fixture.environment.client)
        await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isLoading }
        let reloaded = try #require(slot.state.textLayout)
        #expect(reloaded.id != afterAll.id)
        #expect(reloaded.revealed == afterAll.revealed)
        #expect(reloaded.text(at: reloaded.rowCount - 1) == "line 60")
        // 换了文件：展开清零。
        try (Array(repeating: "x", count: 3).joined(separator: "\n") + "\n").write(to: repo.appendingPathComponent("g.txt"), atomically: true, encoding: .utf8)
        _ = await load(slot, DiffLoader.Request(repository: repo, target: .untracked(path: "g.txt"), paths: []), fixture)
        #expect(slot.state.textLayout?.revealed.isEmpty == true)
        #expect(slot.state.textLayout?.options.expandable == false)
    }

    @Test("文件末尾：改的就是最后几行时首次显示就没有「后面还有内容」；新侧超过 1 MB 时照旧未知")
    func trailingGapKnownOnFirstLoad() async throws {
        let fixture = try UIFixture()
        let client = fixture.environment.client
        let repo = try await makeLongFile(fixture)
        // 改第 60 行（最后一行，文件以换行结尾）：hunk 已到文件末尾，末段为空。
        try write(repo) { $0 == 60 ? "LINE 60" : "line \($0)" }
        let last = try #require(try await DiffLoader.load(DiffLoader.Request(repository: repo, target: .workingTree, paths: ["f.txt"]),
                                                          client: client).textLayout)
        #expect(!last.hasUnknownTrailingGap)
        #expect(last.gaps.allSatisfy { $0.upper != nil })
        #expect(!last.rows.suffix(1).contains { $0.kind == .gap }, "最后一行不该是折叠行")

        // 提交里的版本（读 blob）同样已知。
        try await fixture.git("commit", "--quiet", "-am", "last", in: repo)
        let commit = try #require(try await DiffLoader.load(DiffLoader.Request(repository: repo, target: .commit("HEAD"), paths: ["f.txt"]),
                                                            client: client).textLayout)
        #expect(!commit.hasUnknownTrailingGap)

        // 新侧超过上限：不预读，末段仍未知（等展开时再读）。
        let big = try await fixture.makeRepository("big")
        let filler = String(repeating: "x", count: 100)
        let lines = (1...12_000).map { "\($0) \(filler)" }
        try await fixture.commit(["b.txt": lines.joined(separator: "\n") + "\n"], message: "init", in: big)
        var changed = lines
        changed[10] = "changed"
        try (changed.joined(separator: "\n") + "\n").write(to: big.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let large = try #require(try await DiffLoader.load(DiffLoader.Request(repository: big, target: .workingTree, paths: ["b.txt"]),
                                                           client: client).textLayout)
        #expect(large.hasUnknownTrailingGap)
        #expect(large.source == nil)
    }

    @Test("展开上下文（暂存区 / 提交）：新侧分别从暂存区、该提交读，不读磁盘")
    func expandStagedAndCommit() async throws {
        let fixture = try UIFixture()
        let repo = try await makeLongFile(fixture)
        try write(repo) { $0 == 30 ? "STAGED 30" : ($0 == 5 ? "staged 5" : "line \($0)") }
        try await fixture.git("add", "f.txt", in: repo)
        // 磁盘上再改，和暂存区不同：读错了一眼就能看出来。
        try write(repo) { "disk \($0)" }
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        let staged = try #require(await load(slot, DiffLoader.Request(repository: repo, target: .staged, paths: ["f.txt"]), fixture)?.textLayout)
        let gap = try #require(staged.gaps.firstIndex { $0.precedesHunk && $0.followsHunk })
        await expand(slot, .all(gap: gap))
        let expanded = try #require(slot.state.textLayout)
        let texts = expanded.rows.indices.filter { expanded.rows[$0].kind == .expanded }.map { expanded.text(at: $0) }
        #expect(texts.contains("line 10"))
        #expect(!texts.contains { $0.hasPrefix("disk") })

        try await fixture.git("commit", "--quiet", "-m", "two", in: repo)
        let commit = try #require(await load(slot, DiffLoader.Request(repository: repo, target: .commit("HEAD"), paths: ["f.txt"]), fixture)?.textLayout)
        await expand(slot, .all(gap: commit.gaps.count - 1))
        let tail = try #require(slot.state.textLayout)
        #expect(tail.text(at: tail.rowCount - 1) == "line 60")
    }

    @Test("比较（历史页多选）：两点旧侧 = base、三点旧侧 = merge-base，新侧 = head；能展开上下文、显示图片两侧")
    func compareSides() async throws {
        let fixture = try UIFixture()
        let repo = try await makeLongFile(fixture)
        let file = repo.appendingPathComponent("logo.png")
        try Self.png(width: 10, height: 10).write(to: file)
        try await fixture.git("add", "--all", in: repo)
        try await fixture.git("commit", "--quiet", "-m", "image", in: repo)
        let fork = try await fixture.git("rev-parse", "HEAD", in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        // feature：改第 30 行、图片换成 30×30。
        try await fixture.git("checkout", "--quiet", "-b", "feature", in: repo)
        try write(repo) { $0 == 30 ? "FEATURE 30" : "line \($0)" }
        try Self.png(width: 30, height: 30, gray: 0.2).write(to: file)
        try await fixture.git("commit", "--quiet", "-am", "feature", in: repo)
        let feature = try await fixture.git("rev-parse", "HEAD", in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        // main：图片换成 20×20，文本另改开头（三点比较时不该出现在旧侧）。
        try await fixture.git("checkout", "--quiet", "main", in: repo)
        try write(repo) { $0 == 1 ? "MAIN 1" : "line \($0)" }
        try Self.png(width: 20, height: 20, gray: 0.8).write(to: file)
        try await fixture.git("commit", "--quiet", "-am", "main", in: repo)
        let main = try await fixture.git("rev-parse", "HEAD", in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try await fixture.environment.client.mergeBase(main, feature, in: repo) == fork)

        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        func widths(_ threeDot: Bool) async -> [Int]? {
            let content = await load(slot, DiffLoader.Request(repository: repo, target: .compare(base: main, head: feature, threeDot: threeDot),
                                                              paths: ["logo.png"]), fixture)
            guard case .image(let pair) = content else { return nil }
            return [pair.old?.pixelWidth ?? -1, pair.new?.pixelWidth ?? -1]
        }
        #expect(await widths(false) == [20, 30], "两点：旧侧是 main 的图")
        #expect(await widths(true) == [10, 30], "三点：旧侧是分叉点的图")

        let threeDot = try #require(await load(slot, DiffLoader.Request(repository: repo, target: .compare(base: main, head: feature, threeDot: true),
                                                                          paths: ["f.txt"]), fixture)?.textLayout)
        #expect(threeDot.options.expandable)
        #expect(threeDot.removedCount == 1, "三点只有 feature 的改动")
        await expand(slot, .all(gap: threeDot.gaps.count - 1))
        await expand(slot, .all(gap: 0))
        let expanded = try #require(slot.state.textLayout)
        let texts = expanded.rows.indices.filter { expanded.rows[$0].kind == .expanded }.map { expanded.text(at: $0) }
        #expect(texts.contains("line 1"), "新侧读 feature（没有 main 的 MAIN 1）")
        #expect(!texts.contains("MAIN 1"))
        #expect(expanded.text(at: expanded.rowCount - 1) == "line 60")

        let twoDot = try #require(await load(slot, DiffLoader.Request(repository: repo, target: .compare(base: main, head: feature, threeDot: false),
                                                                        paths: ["f.txt"]), fixture)?.textLayout)
        #expect(twoDot.options.expandable)
        #expect(twoDot.removedCount == 2, "两点含 main 自己的改动（MAIN 1 → line 1）")
    }

    @Test("忽略空白：只改缩进时 -w 下没有改动，切回来又有；按行暂存被拦下并提示原因")
    func ignoreWhitespace() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("ws")
        try await fixture.commit(["a.txt": "a\nb\nc\n"], message: "init", in: repo)
        try "a\n    b\nC\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let model = RepositoryModel(root: repo, environment: fixture.environment, credentials: fixture.credentials)
        await model.start()
        defer { model.stop() }
        await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .unstaged } }
        let item = try #require(model.changes.sections.first { $0.kind == .unstaged }?.items.first)
        model.changes.diff.setWhitespace(.none)
        model.changes.select(item, repository: model.root, client: model.client)
        await UIProbe.waitUntil(timeout: .seconds(20)) { model.changes.diff.state.textLayout != nil }
        let plain = try #require(model.changes.diff.state.textLayout)
        #expect(plain.removedCount == 2)
        #expect(plain.lineStagingBlock == nil)

        model.changes.diff.setWhitespace(.ignoreAll)
        await UIProbe.waitUntil(timeout: .seconds(20)) {
            !model.changes.diff.isLoading && model.changes.diff.state.textLayout?.options.whitespace == .ignoreAll
        }
        let ignoring = try #require(model.changes.diff.state.textLayout)
        // 缩进那行不再算改动，c → C 还在。
        #expect(ignoring.removedCount == 1)
        #expect(ignoring.lineStagingBlock == .ignoringWhitespace)

        model.applyLines(ignoring.file.allChangeLineIDs, action: .stage)
        #expect(model.alert?.message == DiffLineStagingBlock.ignoringWhitespace.message)
        #expect(model.activity == nil)
        model.alert = nil
        model.changes.diff.setWhitespace(.none)
        await UIProbe.waitUntil(timeout: .seconds(20)) { model.changes.diff.state.textLayout?.options.whitespace == GitDiffWhitespace.none }
        #expect(model.changes.diff.state.textLayout?.removedCount == 2)
    }

    /// 头部有 12 行块注释的 Swift 文件；改注释里的第 10 行（hunk 从注释中间开始，只看 hunk 认不出来）。
    private func makeCommentedSwift(_ fixture: UIFixture, padding: Int = 0) async throws -> URL {
        let repo = try await fixture.makeRepository("syntax")
        let pad = String(repeating: "// padding line to make the file larger than the blob cap\n", count: padding)
        func body(_ line10: String) -> String {
            "/*\n" + (2...11).map { $0 == 10 ? " * \(line10)" : " * note \($0)" }.joined(separator: "\n") + "\n */\nlet x = 1\n" + pad
        }
        try body("old").write(to: repo.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "--all", in: repo)
        try await fixture.git("commit", "--quiet", "-m", "v1", in: repo)
        try body("new").write(to: repo.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        return repo
    }

    @Test("跨行语法：首次显示用 hunk 退路，后台读完新旧全文把状态表升级上来（版式 id 不变）")
    func blobSyntaxUpgrade() async throws {
        let fixture = try UIFixture()
        let repo = try await makeCommentedSwift(fixture)
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        let request = DiffLoader.Request(repository: repo, target: .workingTree, paths: ["a.swift"])
        let initial = try #require(await load(slot, request, fixture)?.textLayout)
        let removed = try #require(initial.rows.firstIndex { $0.kind == .removed })
        await UIProbe.waitUntil(timeout: .seconds(20)) { slot.state.textLayout?.syntax?.usesNewBlob == true }
        let upgraded = try #require(slot.state.textLayout)
        #expect(upgraded.id == initial.id)
        #expect(upgraded.syntax?.usesOldBlob == true)
        #expect(upgraded.syntaxState(at: removed) == .blockComment)
        #expect(upgraded.syntaxState(at: removed + 1) == .blockComment)
        // hunk 后的 " */" 之后回到普通。
        let code = try #require(upgraded.rows.lastIndex { $0.kind == .context })
        #expect(upgraded.text(at: code) == "let x = 1")
        #expect(upgraded.syntaxState(at: code) == .normal)
        // 重载：等全文状态一起换上来，不先退回 hunk 推法。
        slot.load(request, client: fixture.environment.client)
        await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isLoading }
        #expect(slot.state.textLayout?.syntax?.usesNewBlob == true)
    }

    @Test("跨行语法：全文超过 1 MB 不用，走 hunk 退路")
    func blobSyntaxCap() async throws {
        let fixture = try UIFixture()
        let repo = try await makeCommentedSwift(fixture, padding: 20_000)
        let request = DiffLoader.Request(repository: repo, target: .workingTree, paths: ["a.swift"])
        let content = try await DiffLoader.load(request, client: fixture.environment.client)
        let layout = try #require(content.textLayout)
        #expect(layout.syntax != nil)
        let upgraded = try #require(await DiffLoader.withBlobSyntax(content, request: request, client: fixture.environment.client).textLayout)
        #expect(upgraded.syntax?.usesOldBlob == false)
        #expect(upgraded.syntax?.usesNewBlob == false)
    }
}
