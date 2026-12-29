import Foundation
import Testing
import UDesignKit

/// 源码守卫：类型层面看不出来、只能盯住源文本的约定（做法同 uAppKit `UDComposerSourceGuardTests`）。
///
/// 路径从 `#filePath` 推出来，守卫跟着源码走；找不到源码就是守卫自己坏了，必须报错而不是静默通过。
@Suite("源码守卫")
struct SourceGuardTests {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // uGitTests
        .deletingLastPathComponent()   // 仓库根

    private static func swiftFiles(under relativePath: String) -> [URL] {
        let root = repositoryRoot.appendingPathComponent(relativePath)
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    /// 去掉行尾 `//` 注释（引号里的 `//` 不算）。
    private static func code(_ line: Substring) -> Substring {
        var inString = false
        var previous: Character?
        for index in line.indices {
            let character = line[index]
            if character == "\"" { inString.toggle() }
            if !inString, character == "/", previous == "/" {
                return line[..<line.index(before: index)]
            }
            previous = character
        }
        return line
    }

    @Test("守卫读得到源码")
    func sourcesAreReadable() {
        #expect(Self.swiftFiles(under: "uGit/UI").count >= 10, "uGit/UI 下找不到源码，源码守卫已失效：\(Self.repositoryRoot.path)")
        #expect(FileManager.default.fileExists(atPath: Self.repositoryRoot.appendingPathComponent("uGit/App/UGitApp.swift").path))
    }

    /// CLAUDE.md「不要在 body 里现建动态颜色」：动态颜色只能建在 `static let` 里（建一次、实例稳定），
    /// 写死的系统色（`Color.white` 之类）和旧的 `.foregroundColor(` 一律不用——它们不跟 UD 的深浅色走。
    @Test("uGit/UI 里动态颜色只建在 static let 中，不用写死的系统色与 .foregroundColor")
    func colorConstruction() throws {
        let constructors = try Regex(#"UD\.dyn\(|UD\.dynNS\(|Color\(nsColor:|NSColor\(red:|Color\((red|white|hue):"#)
        let staticLet = try Regex(#"\bstatic\s+let\b"#)
        let forbidden = try Regex(#"\bColor\.(white|black|gray|red|green|blue|orange|yellow|pink|purple|brown|cyan|mint|teal|indigo|primary|secondary)\b|\.foregroundColor\("#)

        var violations: [String] = []
        // AccentNSPalette 是强调色派生色的唯一建造处：按 `AccentColor` 预建一次、存在静态字典里，
        // 在 init 里建动态颜色符合「只建一次」的本意。IssueLabelPalette 同理：标签色来自平台数据，按色值建一次、
        // 存在静态字典里。
        let exempt: Set<String> = ["AccentNSPalette.swift", "IssueLabelPalette.swift"]
        for file in Self.swiftFiles(under: "uGit/UI") where !exempt.contains(file.lastPathComponent) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (number, rawLine) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = Self.code(rawLine)
                let location = "\(file.lastPathComponent):\(number + 1)"
                if let match = line.firstMatch(of: constructors) {
                    let prefix = line[..<match.range.lowerBound]
                    if prefix.firstMatch(of: staticLet) == nil {
                        violations.append("\(location) 动态颜色不在 static let 里：\(rawLine.trimmingCharacters(in: .whitespaces))")
                    }
                }
                if line.firstMatch(of: forbidden) != nil {
                    violations.append("\(location) 写死的系统色 / foregroundColor：\(rawLine.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
    }

    /// 跨屏拖窗口修正要在任何窗口创建之前注册（`NSScreenLayoutAdjustOnWindowMove`）：
    /// `UGitApp.init` 的第一条语句必须是它。运行时注册的结果另见 `MainWindowChromeTests`。
    @Test("UGitApp.init 第一条语句注册跨屏拖窗口修正")
    func windowMoveFixRegisteredFirst() throws {
        let source = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit/App/UGitApp.swift"), encoding: .utf8)
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        let appStart = try #require(lines.firstIndex { $0.contains("struct UGitApp: App") })
        let initLine = try #require(lines[appStart...].firstIndex { $0.trimmingCharacters(in: .whitespaces) == "init() {" })
        let firstStatement = lines[(initLine + 1)...]
            .map { Self.code($0).trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        #expect(firstStatement == "WindowMoveBehavior.disableScreenLayoutAdjustment()")
    }

    /// Q18：`uGit/UI` 里不允许直接写 `AccentColor.<具体颜色>`（`.blue` 等），只能经 `AccentState` /
    /// `AccentNSPalette` / `UD.accent*`，否则又会写死成一种颜色。注释里也不许写（整行匹配）。
    @Test("uGit/UI 没有 AccentColor.<颜色 case>")
    func noHardcodedAccentInUI() throws {
        let cases = AccentColor.allCases.map(\.rawValue).joined(separator: "|")
        let pattern = try Regex("AccentColor\\s*\\.\\s*(\(cases))\\b")
        let files = Self.swiftFiles(under: "uGit/UI")
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains(pattern) {
                offenders.append("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(files.count > 20, "没扫到 uGit/UI 的源码：\(Self.repositoryRoot.path)")
        #expect(offenders.isEmpty, "写死了强调色，改用 AccentNSPalette / UD.accent*：\n\(offenders.joined(separator: "\n"))")
    }

    /// `UD.accent` 只当实心底（规则见 uAppKit `UDColor.swift`，uTerm / uTable 有同款守卫）：暗夜下蓝字、蓝图标、
    /// 蓝淡底和蓝描边压在深底上又暗又糊。文字图标、状态点、进度用 `accentInk`，淡底用 `accentTint` / `accentSoft` /
    /// `rowSelected`，描边用 `accentLine`。放行的只有勾选框的 `tint:` 和窗口根上给系统控件的 `.tint(UD.accent)`。
    @Test("uGit/UI 里 UD.accent 只当实心底")
    func accentIsOnlySolidFill() throws {
        // 默认的 `\b` 按 Unicode 分词，`accent.opacity` 中间不算边界，会漏掉，所以用 `.simple`。
        let token = try Regex(#"\bUD\.accent(Default)?\b"#).wordBoundaryKind(.simple)
        let solid = try Regex(#"^\s*\.tint\(UD\.accent\)$|\btint: UD\.accent\b(?!\.)"#).wordBoundaryKind(.simple)
        func offends(_ line: String) -> Bool {
            let code = Self.code(line[...])
            return code.contains(token) && !code.contains(solid)
        }
        for line in [".foregroundStyle(UD.accent)", ".strokeBorder(UD.accent, lineWidth: 1)", ".fill(UD.accent.opacity(0.14))",
                     "ProgressView().tint(UD.accent)", "UDLinearBar(progress: p, color: UD.accent, height: 4)"] {
            #expect(offends(line), "该拦没拦：\(line)")
        }
        for line in ["        .tint(UD.accent)", "UDCheckbox(isOn: $on, tint: UD.accent)", ".foregroundStyle(UD.accentInk)"] {
            #expect(!offends(line), "不该拦：\(line)")
        }

        var offenders: [String] = []
        for file in Self.swiftFiles(under: "uGit/UI") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where offends(line) {
                offenders.append("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(offenders.isEmpty, "UD.accent 只当实心底，改用 accentInk / accentTint / accentLine：\n\(offenders.joined(separator: "\n"))")
    }

    /// U29：uTable / uTerm 踩过的交互坑，源文本层面直接拦（`docs/ux-lessons.md`）：
    /// - `.repeatForever` 动画（常驻 CPU、离屏也跑）；
    /// - SwiftUI `Menu(` / `.popover(`（用 `UDMenu` / `UDDropdown` / `UDAnchoredPanel`）；
    /// - `onTapGesture(count: 2)`：单击会被拖到双击超时之后（U32），双击用 `.onDoubleClick` / `doubleAction`；
    ///   只有整块区域只认双击、没有单击语义的地方能例外（标题栏空白处的缩放）；
    /// - `withAnimation` 包 `scrollTo`（滚动跟随不做动画，连按方向键时会排队抖动）。
    @Test("uGit 里没有 repeatForever / SwiftUI Menu / popover / 双击手势 / 带动画的 scrollTo")
    func interactionPitfalls() throws {
        let rules: [(Regex<AnyRegexOutput>, String)] = [
            (try Regex(#"\.repeatForever\("#), "repeatForever 动画"),
            (try Regex(#"\.popover\("#), "SwiftUI .popover（用 UDAnchoredPanel / UDDropdown）"),
            (try Regex(#"(^|[^\w.])Menu\s*\("#), "SwiftUI Menu（用 UDMenu / .contextMenu）"),
            (try Regex(#"onTapGesture\(count:\s*2"#), "onTapGesture(count: 2)（用 .onDoubleClick）"),
        ]
        /// 只认双击、没有单击语义的区域：标题栏空白处（双击缩放窗口）。
        let doubleTapAllowed: Set<String> = ["TitleBar.swift"]
        let scrollTo = try Regex(#"\bscrollTo\("#)
        let files = Self.swiftFiles(under: "uGit")
        var offenders: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { Self.code($0) }
            for (index, line) in lines.enumerated() {
                let location = "\(file.lastPathComponent):\(index + 1)"
                for (pattern, reason) in rules where line.contains(pattern) {
                    if reason.hasPrefix("onTapGesture"), doubleTapAllowed.contains(file.lastPathComponent) { continue }
                    offenders.append("\(location) \(reason)：\(line.trimmingCharacters(in: .whitespaces))")
                }
                // `withAnimation { … scrollTo … }`：同一行或之后三行内出现 scrollTo。
                if line.contains("withAnimation"), !line.contains("withAnimation:"),
                   lines[index..<min(index + 4, lines.count)].contains(where: { $0.contains(scrollTo) }) {
                    offenders.append("\(location) withAnimation 包了 scrollTo")
                }
            }
        }
        #expect(files.count > 60, "没扫到 uGit 的源码：\(Self.repositoryRoot.path)")
        #expect(offenders.isEmpty, "\(offenders.joined(separator: "\n"))")
    }

    /// CLAUDE.md「偏好键收在一张 `DefaultsKey` 表里」：生产代码不写裸字符串键，一律引用 `DefaultsKey`。
    @Test("uGit 里没有裸字符串偏好键（forKey: \"…\" / @AppStorage(\"…\") / @SceneStorage(\"…\")）")
    func noRawDefaultsKeys() throws {
        let pattern = try Regex(#"forKey:\s*"|@(AppStorage|SceneStorage)\(\s*""#)
        let files = Self.swiftFiles(under: "uGit").filter { $0.lastPathComponent != "DefaultsKey.swift" }
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = Self.code(rawLine)
                guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("///"), line.contains(pattern) else { continue }
                offenders.append("\(file.lastPathComponent):\(index + 1): \(rawLine.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(files.count > 60, "没扫到 uGit 的源码：\(Self.repositoryRoot.path)")
        #expect(offenders.isEmpty, "偏好键要加进 DefaultsKey 再引用常量：\n\(offenders.joined(separator: "\n"))")
    }

    /// 助手 / AI 入口统一用消息气泡（`AssistantSymbol`，同 uTerm 的 Agent 开关）；`sparkles` 只留给「AI 生成」这类
    /// 动作（提交框「生成」提交说明，`CommitEditor.swift`）。
    @Test("uGit 里 sparkles 只用在 AI 生成动作上，助手入口走 AssistantSymbol")
    func assistantSymbol() throws {
        let allowed: Set<String> = ["CommitEditor.swift"]
        let files = Self.swiftFiles(under: "uGit")
        var offenders: [String] = []
        for file in files where !allowed.contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where Self.code(rawLine).contains("\"sparkles") {
                offenders.append("\(file.lastPathComponent):\(index + 1): \(rawLine.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(files.count > 60, "没扫到 uGit 的源码：\(Self.repositoryRoot.path)")
        #expect(offenders.isEmpty, "助手入口用 AssistantSymbol：\n\(offenders.joined(separator: "\n"))")
        let editor = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit/UI/Changes/CommitEditor.swift"), encoding: .utf8)
        #expect(editor.contains("systemImage: \"sparkles\""), "「生成」提交说明的 sparkles 不动")
    }

    /// Q18 / U21：`UDTriCheckbox` / `UDCheckbox` 的 `tint` 默认是固定蓝（`UD.accentDefault`），不传就不跟强调色。
    /// 每个调用都必须显式传 `tint:`（按括号配对取整个参数表，跨行也算）。
    @Test("uGit/UI 里 UDTriCheckbox / UDCheckbox 都传了 tint")
    func checkboxesPassTint() throws {
        let call = try Regex(#"\bUD(Tri)?Checkbox\("#)
        let files = Self.swiftFiles(under: "uGit/UI")
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in text.matches(of: call) {
                let arguments = Self.balancedArguments(in: text, from: match.range.upperBound)
                if !arguments.contains("tint:") {
                    let line = text[..<match.range.lowerBound].filter { $0 == "\n" }.count + 1
                    offenders.append("\(file.lastPathComponent):\(line)")
                }
            }
        }
        // 勾选框大多已换成 AppKit 的 `UDCheckboxView`（默认就跟强调色），SwiftUI 的只剩清理窗口。
        #expect(files.count > 50, "扫到的文件太少，守卫可能失效")
        #expect(offenders.isEmpty, "勾选框没传 tint: UD.accent：\(offenders.joined(separator: ", "))")
    }

    /// U19 / B1：AppKit 自绘取字体一律经 `DrawFont`（拿不到等宽 / 带 weight 的系统字体时有兜底，不让 nil 进
    /// attributes 字典）。
    @Test("uGit/UI 里不直接调 NSFont.*SystemFont，经 DrawFont 取字体")
    func fontsGoThroughDrawFont() throws {
        let pattern = try Regex(#"NSFont\.(monospacedSystemFont|systemFont|boldSystemFont|monospacedDigitSystemFont)\("#)
        let files = Self.swiftFiles(under: "uGit/UI").filter { $0.lastPathComponent != "DrawFont.swift" }
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where Self.code(line).contains(pattern) {
                offenders.append("\(file.lastPathComponent):\(index + 1)")
            }
        }
        #expect(files.count > 20)
        #expect(offenders.isEmpty, "改用 DrawFont.mono / DrawFont.system：\(offenders.joined(separator: ", "))")
    }

    /// `addCursorRect` 收到 `CGRect.null` / NaN / 无穷的矩形会抛 NSInternalInconsistencyException，Swift 接不住，
    /// 整个 App 闪退（点开 PR 正文时撞到过）。自己算矩形挂光标的视图一律先过 `CursorRects.clipped`。
    @Test("uGit 里调 addCursorRect 的文件都经 CursorRects.clipped 取矩形")
    func cursorRectsAreClipped() throws {
        let files = Self.swiftFiles(under: "uGit").filter { $0.lastPathComponent != "CursorRects.swift" }
        var calls = 0
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { Self.code($0) }
            let callLines = lines.indices.filter { lines[$0].contains("addCursorRect(") }
            guard !callLines.isEmpty else { continue }
            calls += callLines.count
            if !lines.contains(where: { $0.contains("CursorRects.clipped(") }) {
                offenders += callLines.map { "\(file.lastPathComponent):\($0 + 1)" }
            }
        }
        #expect(files.count > 100, "uGit 下源码太少，守卫可能失效")
        #expect(calls >= 1, "没找到 addCursorRect 调用，守卫可能失效")
        #expect(offenders.isEmpty, "addCursorRect 的矩形先过 CursorRects.clipped：\(offenders.joined(separator: ", "))")
    }

    /// 所有模态框都要能按 ESC 关：窗口内弹层一律用 `UDModal` / `UDConfirmModal`（背板自带 ESC，只关最上面一层），
    /// 不用系统 `.sheet` / `.alert` / `.confirmationDialog`，也不自己拼背板 + 卡片（那样没有 ESC）。
    @Test("uGit 的模态框都走 UDModal / AppKitModal（自带 ESC 关闭）")
    func modalsCloseOnEscape() throws {
        let rules: [(Regex<AnyRegexOutput>, String)] = [
            (try Regex(#"\.sheet\("#), "系统 .sheet"),
            (try Regex(#"\.fullScreenCover\("#), "系统 .fullScreenCover"),
            (try Regex(#"\.alert\("#), "系统 .alert"),
            (try Regex(#"\.confirmationDialog\("#), "系统 .confirmationDialog"),
            (try Regex(#"UDModalBackdrop\("#), "手拼背板（用 UDModal）"),
            (try Regex(#"\.udModalCard\("#), "手拼模态卡片（用 UDModal）"),
        ]
        let files = Self.swiftFiles(under: "uGit")
        var modals = 0
        var offenders: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { Self.code($0) }
            for (index, line) in lines.enumerated() {
                if ["UDModal(", "UDConfirmModal(", "AppKitModal(", "AppKitConfirmModal("].contains(where: line.contains) { modals += 1 }
                for (pattern, reason) in rules where line.contains(pattern) {
                    offenders.append("\(file.lastPathComponent):\(index + 1) \(reason)：\(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(modals >= 20, "UDModal 调用太少（\(modals)），守卫可能失效")
        #expect(offenders.isEmpty, "\(offenders.joined(separator: "\n"))")
    }

    /// U25：切换器开关的动画只挂在浮层上。挂在 `MainWindowView` 根上会把同帧整棵树的布局变化都带上动画。
    @Test("MainWindowView 的 .animation 只挂在 modals 浮层上")
    func animationScopedToOverlay() throws {
        let source = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit/UI/Shell/MainWindowView.swift"), encoding: .utf8)
        let lines = source.split(separator: "\n").map { Self.code($0) }.filter { $0.contains(".animation(") }
        #expect(!lines.isEmpty, "没找到切换器的动画，守卫可能失效")
        #expect(lines.allSatisfy { $0.contains("modals.animation(") }, "\(lines)")
    }

    /// U20 / F3：标题栏的分支标签是纯展示，不接收点击（双击能落到下面的拖动区缩放窗口），因此也不挂 `.help`。
    @Test("TitleBar 的当前分支是分支下拉（BranchSelector），拣选落点只在拖拽中出现")
    func titleBarBranchIsSelector() throws {
        let source = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit/UI/Shell/TitleBar.swift"), encoding: .utf8)
        #expect(source.contains("BranchSelector(window: window, repository: repository, branch: branch)"))
        #expect(!source.contains("struct BranchLabel"))
        #expect(source.contains("if CommitDragSession.shared.isDragging"))
    }

    /// U9：文件行、仓库行都有原生右键菜单：`NativeList` 的行传 `menu:`，原生表格覆写 `menu(for:)`。
    @Test("文件行 / 仓库行 / 提交表格都有右键菜单")
    func rowsHaveContextMenus() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: Self.repositoryRoot.appendingPathComponent(path), encoding: .utf8)
        }
        // 更改页的行在 `NativeList` 里：菜单打开时才算这一行（或整个多选、整个目录）的操作。
        #expect(try source("uGit/UI/Changes/ChangesTreeList.swift").contains("menu: { ChangeRowActions.menu(actions(for: $0)"))
        #expect(try source("uGit/UI/Common/NativeList/NativeListTable.swift").contains("override func menu(for event: NSEvent) -> NSMenu?"))
        #expect(try source("uGit/UI/Library/RepositoryLibraryList.swift").contains("menu: { menu($0.item) }"))
        #expect(try source("uGit/UI/History/CommitTableView.swift").contains("override func menu(for event: NSEvent) -> NSMenu?"))
    }

    /// 历史 / 储藏 / 图谱的文件行（`FileListTable`）都有 `FileRowMenu` 右键菜单：每个调用处都传 `repository:`。
    @Test("FileListTable 的每个调用处都传了 repository（右键菜单），表格的菜单是 FileRowMenu")
    func fileListRowsHaveContextMenus() throws {
        let list = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit/UI/History/CommitFileList.swift"), encoding: .utf8)
        #expect(list.contains("menu: { ChangeRowActions.menu(actions($0)) }"))
        #expect(list.contains("FileRowMenu.actions(repository: $0, path: entry.path)"))

        var callSites = 0
        var missing: [String] = []
        for file in Self.swiftFiles(under: "uGit/UI") {
            let source = try String(contentsOf: file, encoding: .utf8)
            var searchStart = source.startIndex
            while let call = source.range(of: "FileListTable(", range: searchStart..<source.endIndex) {
                searchStart = call.upperBound
                callSites += 1
                if !source[call.upperBound...].hasPrefix("repository:") { missing.append(file.lastPathComponent) }
            }
        }
        #expect(callSites >= 2, "只找到 \(callSites) 处 FileListTable 调用（CommitFileList：历史 / 比较 / 图谱共用 1、储藏 1）")
        #expect(missing.isEmpty, "这些 FileListTable 没传 repository（没有右键菜单）：\(missing)")
    }

    /// M7 / Q14：Sparkle 只在 `SparkleUpdaterDriver` 里出现，别处只认 `UpdaterDriver` / `SoftwareUpdater`
    /// （Debug 与测试宿主里根本不建 Sparkle 的 updater，靠的就是这层隔离）。
    @Test("uGit/UI 里裸 .onHover 只出现在不在滚动列表里的白名单控件上；列表行用 .hoverGated（U7）")
    func listRowsUseGatedHover() throws {
        // 这些都不在滚动容器里：导航轨按钮、标题栏的仓库 / 分支触发器与下拉底部动作行、同步按钮、栏宽拖柄。
        let allowed: Set<String> = ["NavRail.swift", "TitleBar.swift", "BranchPicker.swift", "ResizablePane.swift"]
        let files = Self.swiftFiles(under: "uGit/UI")
        #expect(files.count >= 10)
        var offenders: [String] = []
        for file in files where !allowed.contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where Self.code(line).contains(".onHover {") || Self.code(line).contains(".onHover(") {
                offenders.append("\(file.lastPathComponent):\(number + 1)")
            }
        }
        #expect(offenders.isEmpty, "列表行改用 .hoverGated，滚动内容挂 .scrollHoverGate()：\(offenders)")
        // AppKit 表靠 ScrollHoverSuppression 门控 mouseMoved。
        for path in ["uGit/UI/History/CommitTableView.swift", "uGit/UI/Graph/GraphTableView.swift",
                     "uGit/UI/Common/NativeList/NativeListTable.swift"] {
            let text = try String(contentsOf: Self.repositoryRoot.appendingPathComponent(path), encoding: .utf8)
            #expect(text.contains("guard !scrollHover.isScrolling else { return }"), "\(path) 的 mouseMoved 没有滚动门控")
            #expect(text.contains("scrollHover.attach(to: enclosingScrollView)"), "\(path) 没有挂滚动悬停门控")
        }
    }

    @Test("uGit/UI 里每个 LazyVStack 都直接包在 LazyScrollView 里（不显示会跳的滚动条）")
    func lazyStacksHideScrollIndicators() throws {
        var checked = 0
        var offenders: [String] = []
        for file in Self.swiftFiles(under: "uGit/UI") {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                let code = Self.code(line).trimmingCharacters(in: .whitespaces)
                guard code.hasPrefix("LazyVStack(") || code.hasPrefix("LazyHStack(") else { continue }
                checked += 1
                let previous = index > 0 ? Self.code(lines[index - 1]).trimmingCharacters(in: .whitespaces) : ""
                if !previous.hasPrefix("LazyScrollView") { offenders.append("\(file.lastPathComponent):\(index + 1)") }
            }
        }
        // 剩下的懒列表只有详情栏的讨论，其余会变多的列表都在 `NativeList`（`NSTableView`）上。
        #expect(checked >= 1, "没找到 LazyVStack，守卫可能失效")
        #expect(offenders.isEmpty, "LazyVStack 换进 LazyScrollView：\(offenders)")
    }

    @Test("只有 SparkleUpdaterDriver.swift import Sparkle")
    func sparkleImportedOnlyByDriver() throws {
        let pattern = try Regex(#"^\s*(@testable\s+|@_implementationOnly\s+)?import\s+(class\s+|struct\s+|enum\s+|func\s+)?Sparkle\b"#)
        let files = Self.swiftFiles(under: "uGit") + Self.swiftFiles(under: "uGitTests")
        let importing = try files.filter { file in
            try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .contains { $0.contains(pattern) }
        }.map(\.lastPathComponent)
        #expect(files.count > 100, "没扫到源码：\(Self.repositoryRoot.path)")
        #expect(importing == ["SparkleUpdaterDriver.swift"])
    }

    /// Sparkle 包钉的版本要和 Makefile 的 `SPARKLE_VERSION`（`generate_appcast` / `generate_keys` 的版本）一致。
    @Test("pbxproj 里 Sparkle 包钉死的版本等于 Makefile 的 SPARKLE_VERSION")
    func sparklePinMatchesMakefile() throws {
        let makefile = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("Makefile"), encoding: .utf8)
        let project = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("uGit.xcodeproj/project.pbxproj"), encoding: .utf8)
        let makeVersion = try #require(makefile.firstMatch(of: try Regex(#"(?m)^SPARKLE_VERSION \?= (\S+)$"#))?.output[1].substring)
        let reference = try #require(project.range(of: #"XCRemoteSwiftPackageReference "Sparkle" */ = {"#))
        let block = project[reference.upperBound...].prefix(400)
        #expect(block.contains("kind = exactVersion;"))
        #expect(block.contains("version = \(makeVersion);"), "pbxproj：\(block)")
    }

    /// `start` 指向左括号之后：取到配对的右括号为止的参数文本。
    private static func balancedArguments(in text: String, from start: String.Index) -> Substring {
        var depth = 1
        var index = start
        while index < text.endIndex {
            switch text[index] {
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 { return text[start..<index] }
            default: break
            }
            index = text.index(after: index)
        }
        return text[start...]
    }
}
