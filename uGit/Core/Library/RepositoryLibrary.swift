import Foundation
import Observation
import SwiftData
import GitKit

/// 本地仓库列表：增删改查 + 分组。全 App 一份，各窗口共享。
///
/// 持久化在 SwiftData（`RepositoryRecord`），界面只读值快照 `items`。添加时用 GitKit 校验
/// 是不是仓库、取工作区根目录去重，并顺手缓存分组用的 remote / git 目录。
@Observable
final class RepositoryLibrary {
    struct AddResult: Equatable {
        /// 新加入的仓库根路径（按传入顺序）。
        var added: [String] = []
        /// 已在列表里的仓库根路径。
        var existing: [String] = []
        /// 不是 git 仓库（或读不到）的路径。
        var invalid: [String] = []

        /// 本次涉及的所有有效仓库，新加的在前。
        var resolved: [String] { added + existing }
    }

    private(set) var items: [RepositoryListItem] = []
    private(set) var groups: [RepositoryGrouping.Group] = []
    /// 各仓库「有未提交的改动 / 领先落后」指示器（标题栏下拉、欢迎页、⌘K 的仓库行）。
    let indicators: RepositoryIndicatorStore

    /// 主仓库在列表里时 linked worktree 的显示方式（隐藏 / 挂在主仓库下），本机偏好。
    var worktreeDisplay: RepositoryGrouping.WorktreeDisplay {
        didSet {
            guard worktreeDisplay != oldValue else { return }
            defaults.set(worktreeDisplay.rawValue, forKey: Self.worktreeDisplayKey)
            groups = RepositoryGrouping.groups(for: items, worktreeDisplay: worktreeDisplay)
        }
    }

    /// 偏好键（值发布后不改）；待并进 `DefaultsKey` 表（U27）。
    static let worktreeDisplayKey = DefaultsKey.libraryWorktreeDisplay

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let persistence: any RepositoryLibraryPersistence
    /// 上一次写盘失败的原因（还没被发起这次改动的窗口取走）；见 `takeSaveFailure()`。
    @ObservationIgnored private var saveFailure: String?
    @ObservationIgnored private let environment: GitEnvironment
    @ObservationIgnored private let defaults: UserDefaults

    /// - Parameter persistence: 写盘方式；默认 SwiftData 上下文自己的 `save()`，测试注入会失败的实现。
    init(context: ModelContext, environment: GitEnvironment, defaults: UserDefaults = .standard,
         indicators: RepositoryIndicatorStore? = nil,
         persistence: any RepositoryLibraryPersistence = SwiftDataLibraryPersistence()) {
        self.context = context
        self.persistence = persistence
        self.environment = environment
        self.defaults = defaults
        self.indicators = indicators ?? RepositoryIndicatorStore(environment: environment)
        worktreeDisplay = defaults.string(forKey: Self.worktreeDisplayKey).flatMap(RepositoryGrouping.WorktreeDisplay.init(rawValue:)) ?? .hidden
        reload()
        // 指示器按最近打开的顺序排队：下拉最上面「最近」组的仓库先有结果。
        self.indicators.paths = { [weak self] in
            guard let self else { return [] }
            return self.items
                .sorted { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
                .map(\.path)
        }
    }

    func item(forPath path: String) -> RepositoryListItem? {
        items.first { $0.path == path }
    }

    /// 最近打开的一个（启动时自动打开它）。
    var mostRecentlyOpened: RepositoryListItem? {
        items.filter { $0.lastOpenedAt != nil }.max { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }
    }

    // MARK: - 增删改

    /// 校验并加入一批目录。目录可以是仓库里的任意子目录，实际存的是工作区根目录。
    /// 并发校验（最多 8 个 git 进程同时跑）。
    func add(_ urls: [URL]) async -> AddResult {
        let client = environment.client
        let layouts = await Self.inspect(urls, client: client)
        var result = AddResult()
        var seenInBatch: Set<String> = []
        var nextOrder = (items.map(\.sortOrder).max() ?? -1) + 1
        for (url, inspection) in zip(urls, layouts) {
            guard let inspection else {
                result.invalid.append(url.path)
                continue
            }
            let path = inspection.layout.root.path
            guard seenInBatch.insert(path).inserted else { continue }
            if let record = record(forPath: path) {
                apply(inspection, to: record)
                result.existing.append(path)
                continue
            }
            let record = RepositoryRecord(path: path, sortOrder: nextOrder)
            nextOrder += 1
            apply(inspection, to: record)
            context.insert(record)
            result.added.append(path)
        }
        save()
        return result
    }

    func remove(path: String) {
        guard let record = record(forPath: path) else { return }
        context.delete(record)
        save()
    }

    func rename(path: String, alias: String?) {
        guard let record = record(forPath: path) else { return }
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        record.alias = (trimmed?.isEmpty ?? true) ? nil : trimmed
        save()
    }

    func markOpened(path: String, at date: Date = Date()) {
        guard let record = record(forPath: path) else { return }
        record.lastOpenedAt = date
        save()
    }

    /// 刷新某个仓库缓存的 remote / git 目录（打开仓库时调用）。
    func refreshMetadata(path: String) async {
        let client = environment.client
        guard let inspection = await Self.inspect([URL(fileURLWithPath: path)], client: client).first ?? nil,
              let record = record(forPath: path)
        else { return }
        let before = RepositoryListItem(record)
        apply(inspection, to: record)
        if RepositoryListItem(record) != before {
            save()
        }
    }

    // MARK: - 内部

    nonisolated struct Inspection: Sendable {
        var layout: GitRepositoryLayout
        var remoteURL: String?
    }

    @concurrent
    private static func inspect(_ urls: [URL], client: GitClient) async -> [Inspection?] {
        await withTaskGroup(of: (Int, Inspection?).self) { group in
            var results = [Inspection?](repeating: nil, count: urls.count)
            var next = 0
            func enqueue() {
                guard next < urls.count else { return }
                let index = next
                let url = urls[index]
                next += 1
                group.addTask {
                    guard let layout = try? await client.layout(of: url) else { return (index, nil) }
                    let remotes = (try? await client.remotes(in: layout.root)) ?? []
                    let preferred = remotes.first { $0.name == "origin" } ?? remotes.first
                    return (index, Inspection(layout: layout, remoteURL: preferred?.url))
                }
            }
            for _ in 0..<8 { enqueue() }
            while let (index, inspection) = await group.next() {
                results[index] = inspection
                enqueue()
            }
            return results
        }
    }

    private func apply(_ inspection: Inspection, to record: RepositoryRecord) {
        record.remoteURL = inspection.remoteURL
        record.gitDirectory = inspection.layout.gitDirectory.path
        record.commonDirectory = inspection.layout.commonDirectory.path
    }

    private func record(forPath path: String) -> RepositoryRecord? {
        var descriptor = FetchDescriptor<RepositoryRecord>(predicate: #Predicate { $0.path == path })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// 写盘；失败时撤回这次没存下的改动（界面只显示真正存下的），记日志，并留下原因给发起的窗口提示。
    private func save() {
        do {
            try persistence.save(context)
        } catch {
            persistence.logSaveFailure(error.localizedDescription)
            context.rollback()
            saveFailure = error.localizedDescription
        }
        reload()
    }

    /// 取走上一次写盘失败的原因（没有失败为 nil）。增删改都在主线程上同步写盘，调用方改完立刻取，拿到的就是自己这次的。
    func takeSaveFailure() -> String? {
        defer { saveFailure = nil }
        return saveFailure
    }

    func reload() {
        let descriptor = FetchDescriptor<RepositoryRecord>(sortBy: [SortDescriptor(\.sortOrder)])
        let records = (try? context.fetch(descriptor)) ?? []
        items = records.map(RepositoryListItem.init)
        groups = RepositoryGrouping.groups(for: items, worktreeDisplay: worktreeDisplay)
    }
}

extension RepositoryLibrary {
    /// App 的本地仓库库存储：`~/Library/Application Support/uGit/Library.store`
    /// （Debug 构建用 `Library-Debug.store`，不和正式版混用）。测试里传 `inMemory: true`。
    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema([RepositoryRecord.self])
        if inMemory {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("uGit", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
#if DEBUG
        let fileName = "Library-Debug.store"
#else
        let fileName = "Library.store"
#endif
        let configuration = ModelConfiguration(schema: schema, url: support.appendingPathComponent(fileName), cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: configuration)
    }
}
