import AppKit
import Foundation

/// 外部应用的用途：编辑器打开文件或文件夹，终端在目录里开一个窗口。
nonisolated enum ExternalAppRole: String, CaseIterable, Sendable {
    case editor, terminal

    /// 设置里存选择的键（`DefaultsKey`）。
    var defaultsKey: String {
        switch self {
        case .editor: DefaultsKey.integrationEditor
        case .terminal: DefaultsKey.integrationTerminal
        }
    }
}

/// 一个已知外部应用怎么认、怎么打开（清单照 GitHub Desktop 的 `lib/editors/darwin.ts`、`lib/shells/darwin.ts`）。
nonisolated struct ExternalAppDefinition: Equatable, Sendable {
    /// 怎么把目标交给应用。
    enum Launch: Equatable, Sendable {
        /// `NSWorkspace.open(_:withApplicationAt:)`，等于 `open -a <应用> <路径>`：编辑器、Terminal、iTerm2、
        /// Ghostty、Warp 等都按这种方式接收文件夹。
        case openWith
        /// 直接运行包内的可执行文件（`Contents/MacOS/<executable>`）：用 `open` 交文件夹时不会进到那个目录的终端
        /// （kitty、Alacritty、WezTerm、Tabby）。参数里的 `{path}` 换成目标目录。
        case executable(String, arguments: [String])
    }

    var name: String
    /// 按顺序找，第一个装了的算数（同一应用不同渠道 / 版本的 bundle id）。
    var bundleIdentifiers: [String]
    var launch: Launch = .openWith

    static let pathPlaceholder = "{path}"
}

/// 已知编辑器与终端。顺序即「自动」时的优先顺序：常用的放前面。
nonisolated enum ExternalAppCatalog {
    static func definitions(for role: ExternalAppRole) -> [ExternalAppDefinition] {
        switch role {
        case .editor: editors
        case .terminal: terminals
        }
    }

    static let editors: [ExternalAppDefinition] = [
        .init(name: "Visual Studio Code", bundleIdentifiers: ["com.microsoft.VSCode"]),
        .init(name: "Cursor", bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"]),
        .init(name: "Windsurf", bundleIdentifiers: ["com.exafunction.windsurf"]),
        .init(name: "Zed", bundleIdentifiers: ["dev.zed.Zed"]),
        .init(name: "Sublime Text", bundleIdentifiers: ["com.sublimetext.4", "com.sublimetext.3", "com.sublimetext.2"]),
        .init(name: "Nova", bundleIdentifiers: ["com.panic.Nova"]),
        .init(name: "BBEdit", bundleIdentifiers: ["com.barebones.bbedit"]),
        .init(name: "TextMate", bundleIdentifiers: ["com.macromates.TextMate"]),
        .init(name: "Xcode", bundleIdentifiers: ["com.apple.dt.Xcode"]),
        .init(name: "IntelliJ IDEA", bundleIdentifiers: ["com.jetbrains.intellij"]),
        .init(name: "IntelliJ IDEA CE", bundleIdentifiers: ["com.jetbrains.intellij.ce"]),
        .init(name: "WebStorm", bundleIdentifiers: ["com.jetbrains.WebStorm"]),
        .init(name: "GoLand", bundleIdentifiers: ["com.jetbrains.goland"]),
        .init(name: "PyCharm", bundleIdentifiers: ["com.jetbrains.PyCharm"]),
        .init(name: "PyCharm CE", bundleIdentifiers: ["com.jetbrains.pycharm.ce"]),
        .init(name: "PhpStorm", bundleIdentifiers: ["com.jetbrains.PhpStorm"]),
        .init(name: "RubyMine", bundleIdentifiers: ["com.jetbrains.RubyMine"]),
        .init(name: "CLion", bundleIdentifiers: ["com.jetbrains.CLion"]),
        .init(name: "Rider", bundleIdentifiers: ["com.jetbrains.rider"]),
        .init(name: "RustRover", bundleIdentifiers: ["com.jetbrains.RustRover"]),
        .init(name: "DataSpell", bundleIdentifiers: ["com.jetbrains.DataSpell"]),
        .init(name: "Fleet", bundleIdentifiers: ["Fleet.app"]),
        .init(name: "Android Studio", bundleIdentifiers: ["com.google.android.studio"]),
        .init(name: "Visual Studio Code (Insiders)", bundleIdentifiers: ["com.microsoft.VSCodeInsiders"]),
        .init(name: "VSCodium", bundleIdentifiers: ["com.vscodium", "com.visualstudio.code.oss"]),
        .init(name: "Zed (Preview)", bundleIdentifiers: ["dev.zed.Zed-Preview"]),
        .init(name: "MacVim", bundleIdentifiers: ["org.vim.MacVim"]),
        .init(name: "Neovide", bundleIdentifiers: ["com.neovide.neovide"]),
        .init(name: "VimR", bundleIdentifiers: ["com.qvacua.VimR"]),
        .init(name: "Emacs", bundleIdentifiers: ["org.gnu.Emacs"]),
        .init(name: "Pulsar", bundleIdentifiers: ["dev.pulsar-edit.pulsar"]),
        .init(name: "Lite XL", bundleIdentifiers: ["com.lite-xl"]),
        .init(name: "CodeRunner", bundleIdentifiers: ["com.krill.CodeRunner"]),
        .init(name: "RStudio", bundleIdentifiers: ["org.rstudio.RStudio", "com.rstudio.desktop"]),
    ]

    static let terminals: [ExternalAppDefinition] = [
        .init(name: "Terminal", bundleIdentifiers: ["com.apple.Terminal"]),
        .init(name: "iTerm2", bundleIdentifiers: ["com.googlecode.iterm2"]),
        .init(name: "Ghostty", bundleIdentifiers: ["com.mitchellh.ghostty"]),
        .init(name: "Warp", bundleIdentifiers: ["dev.warp.Warp-Stable"]),
        .init(name: "uTerm", bundleIdentifiers: ["com.uozi.uTerm"]),
        // kitty 用 `open` 交目录时，已有实例会回到上一次的目录：直接起包内的 kitty（同 Desktop）。
        .init(name: "kitty", bundleIdentifiers: ["net.kovidgoyal.kitty"],
              launch: .executable("kitty", arguments: ["--single-instance", "--directory", ExternalAppDefinition.pathPlaceholder])),
        .init(name: "Alacritty", bundleIdentifiers: ["org.alacritty", "io.alacritty"],
              launch: .executable("alacritty", arguments: ["--working-directory", ExternalAppDefinition.pathPlaceholder])),
        .init(name: "WezTerm", bundleIdentifiers: ["com.github.wez.wezterm"],
              launch: .executable("wezterm", arguments: ["start", "--cwd", ExternalAppDefinition.pathPlaceholder])),
        .init(name: "Hyper", bundleIdentifiers: ["co.zeit.hyper"]),
        .init(name: "Tabby", bundleIdentifiers: ["org.tabby"],
              launch: .executable("Tabby", arguments: ["open", ExternalAppDefinition.pathPlaceholder])),
    ]
}

/// 本机找到的一个外部应用（已知的，或用户在设置里自选的）。
nonisolated struct ExternalApp: Equatable, Identifiable, Sendable {
    var name: String
    /// `.app` 包的位置。
    var url: URL
    /// 已知应用的 bundle id；自选的应用为 nil。
    var bundleIdentifier: String?
    var launch: ExternalAppDefinition.Launch = .openWith

    var id: String { bundleIdentifier ?? url.path }
    /// 存进设置的值。
    var choice: ExternalAppChoice {
        bundleIdentifier.map(ExternalAppChoice.bundle) ?? .custom(path: url.path)
    }
}

/// 设置里存的选择。`rawValue`：空串 = 自动（第一个检测到的）、`bundle:<id>`、`path:<.app 绝对路径>`。
nonisolated enum ExternalAppChoice: Hashable, Sendable, RawRepresentable {
    case automatic
    case bundle(String)
    case custom(path: String)

    init(rawValue: String) {
        if rawValue.hasPrefix("bundle:"), rawValue.count > 7 {
            self = .bundle(String(rawValue.dropFirst(7)))
        } else if rawValue.hasPrefix("path:"), rawValue.count > 5 {
            self = .custom(path: String(rawValue.dropFirst(5)))
        } else {
            self = .automatic
        }
    }

    var rawValue: String {
        switch self {
        case .automatic: ""
        case .bundle(let id): "bundle:\(id)"
        case .custom(let path): "path:\(path)"
        }
    }
}

/// 打开外部应用失败。
nonisolated enum ExternalAppLaunchError: LocalizedError, Equatable {
    case missingExecutable(String)

    var errorDescription: String? {
        switch self {
        case .missingExecutable(let path): String(localized: "找不到可执行文件 \(path)")
        }
    }
}

/// 外部编辑器 / 终端：检测、读取设置里的选择、打开。
///
/// 查找（`lookup`：bundle id → 应用位置）和启动（`launcher`）都可注入：单测给假的，不碰真实应用、不启动任何东西。
/// 选择存在 `defaults` 里（设置 › 集成 用 `@AppStorage` 写同一个键）。
final class ExternalAppIntegration {
    /// 启动一个外部应用：应用、要交给它的目标（文件或目录）、启动方式。
    typealias Launcher = @MainActor (ExternalApp, URL) async throws -> Void

    let lookup: (String) -> URL?
    let fileExists: (String) -> Bool
    let launcher: Launcher
    let defaults: UserDefaults

    init(
        lookup: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        launcher: @escaping Launcher = ExternalAppIntegration.launchWithWorkspace,
        defaults: UserDefaults = .standard
    ) {
        self.lookup = lookup
        self.fileExists = fileExists
        self.launcher = launcher
        self.defaults = defaults
    }

    /// 已安装的已知应用（清单顺序）。
    func availableApps(_ role: ExternalAppRole) -> [ExternalApp] {
        ExternalAppCatalog.definitions(for: role).compactMap(detect)
    }

    /// 本机装的 uService（管理工作区服务进程的姊妹应用）；没装为 nil。
    var uService: ExternalApp? {
        detect(.init(name: "uService", bundleIdentifiers: ["com.uozi.uService"]))
    }

    private func detect(_ definition: ExternalAppDefinition) -> ExternalApp? {
        for identifier in definition.bundleIdentifiers {
            if let url = lookup(identifier) {
                return ExternalApp(name: definition.name, url: url, bundleIdentifier: identifier, launch: definition.launch)
            }
        }
        return nil
    }

    func choice(_ role: ExternalAppRole) -> ExternalAppChoice {
        ExternalAppChoice(rawValue: defaults.string(forKey: role.defaultsKey) ?? "")
    }

    /// 按选择找到要用的应用。选的应用已卸载、自选的 `.app` 不在了都返回 nil（界面提示去设置 › 集成）。
    func resolvedApp(_ role: ExternalAppRole) -> ExternalApp? {
        app(for: choice(role), role: role)
    }

    func app(for choice: ExternalAppChoice, role: ExternalAppRole) -> ExternalApp? {
        switch choice {
        case .automatic:
            return availableApps(role).first
        case .bundle(let identifier):
            if let definition = ExternalAppCatalog.definitions(for: role).first(where: { $0.bundleIdentifiers.contains(identifier) }) {
                guard let url = lookup(identifier) else { return nil }
                return ExternalApp(name: definition.name, url: url, bundleIdentifier: identifier, launch: definition.launch)
            }
            // 清单里没有的 bundle id（以后的版本删掉了某项）：按普通应用打开。
            return lookup(identifier).map { ExternalApp(name: Self.displayName(of: $0), url: $0, bundleIdentifier: identifier) }
        case .custom(let path):
            guard fileExists(path) else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            return ExternalApp(name: Self.displayName(of: url), url: url, bundleIdentifier: nil)
        }
    }

    /// 打开：终端只收目录，传进文件时改用它所在的目录。
    func open(_ target: URL, with app: ExternalApp, role: ExternalAppRole) async throws {
        var target = target
        if role == .terminal, !target.hasDirectoryPath {
            target = target.deletingLastPathComponent()
        }
        try await launcher(app, target)
    }

    static func displayName(of appURL: URL) -> String {
        appURL.deletingPathExtension().lastPathComponent
    }

    /// 运行包内可执行文件的参数：`{path}` 换成目标路径。
    nonisolated static func arguments(_ template: [String], target: URL) -> [String] {
        template.map { $0 == ExternalAppDefinition.pathPlaceholder ? target.path : $0 }
    }

    /// 默认启动方式：`NSWorkspace`（等于 `open -a`），或直接运行包内的可执行文件。
    static func launchWithWorkspace(_ app: ExternalApp, _ target: URL) async throws {
        switch app.launch {
        case .openWith:
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open([target], withApplicationAt: app.url, configuration: configuration)
        case .executable(let name, let template):
            let executable = app.url.appending(path: "Contents/MacOS/\(name)")
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw ExternalAppLaunchError.missingExecutable(executable.path)
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments(template, target: target)
            process.currentDirectoryURL = target
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
    }

    /// 测试宿主里用：什么都找不到、什么都不启动。
    static func inert(defaults: UserDefaults) -> ExternalAppIntegration {
        ExternalAppIntegration(lookup: { _ in nil }, fileExists: { _ in false }, launcher: { _, _ in }, defaults: defaults)
    }
}
