import AppKit
import Foundation
import Testing
@testable import uGit

/// 界面画廊出图（照 uTable 的 `UICatalogSnapshotTests`）：把 `UICatalog.all` 每条记录浅 / 深各渲染一张 PNG，外加
/// `manifest.json`。只落图不断言界面内容，默认跳过；`make gallery` 设 `UI_GALLERY_OUT` 才跑。
///
/// 环境变量（经 xcodebuild 的 `TEST_RUNNER_` 前缀传进宿主进程）：
/// - `UI_GALLERY_OUT`：输出目录
/// - `UI_GALLERY_HOME`：假家目录（`scripts/ui-gallery/make-workspace.sh` 生成的演示仓库；同时设成宿主的
///   `CFFIXED_USER_HOME`，界面上路径显示为 `~/…`）
/// - `UI_GALLERY_FILTER`：只渲染 ID 含这些子串的记录（逗号分隔）
nonisolated enum UIGalleryConfig {
    static let enabled = ProcessInfo.processInfo.environment["UI_GALLERY_OUT"] != nil
}

@Suite("界面画廊", .serialized, .enabled(if: UIGalleryConfig.enabled))
@MainActor
struct UICatalogSnapshot {
    @Test("渲染全部目录")
    func renderCatalog() async throws {
        let env = ProcessInfo.processInfo.environment
        let outDir = URL(fileURLWithPath: try #require(env["UI_GALLERY_OUT"]), isDirectory: true)
        let home = URL(fileURLWithPath: try #require(env["UI_GALLERY_HOME"]), isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        // 兜底：`URLSession.shared` 上的 http(s) 请求一律拦下记账（托管请求都走 HostingStub）。
        URLProtocol.registerClass(PromoNetworkGuard.self)
        defer { URLProtocol.unregisterClass(PromoNetworkGuard.self) }

        let all = UICatalog.all
        let dupes = Dictionary(grouping: all, by: \.id).filter { $0.value.count > 1 }.keys.sorted()
        #expect(dupes.isEmpty, "目录里有重复 ID：\(dupes)")

        let filters = (env["UI_GALLERY_FILTER"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        let entries = all.filter { entry in filters.isEmpty || filters.contains { entry.id.contains($0) } }
        let stage = UICatalogStage(home: home)
        var shots: [UICatalogRenderer.Shot] = []
        for (index, entry) in entries.enumerated() {
            let shot = await UICatalogRenderer.render(entry, stage: stage, outDir: outDir)
            print("[ui-gallery] \(index + 1)/\(entries.count) \(entry.id) \(shot.millis)ms\(shot.error.map { " ERROR \($0)" } ?? "")")
            shots.append(shot)
            // 每条都落一次清单：哪条把宿主弄崩了，前面的图照样能拼页。
            try UICatalogRenderer.writeManifest(shots, to: outDir)
        }
        print("[ui-gallery] manifest → \(outDir.appendingPathComponent("manifest.json").path)")
        #expect(PromoNetworkGuard.attempts.isEmpty, "渲染期间有真实网络请求：\(PromoNetworkGuard.attempts)")
    }
}
