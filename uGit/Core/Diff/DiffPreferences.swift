import Foundation
import GitKit
import Observation
import SwiftUI

/// diff 的统一 / 并排视图。
nonisolated enum DiffViewMode: String, Sendable, CaseIterable {
    case unified
    case split
}

/// 图片 diff 的四种看法（同 GitHub Desktop）。
nonisolated enum DiffImageMode: String, Sendable, CaseIterable {
    /// 左右并排。
    case twoUp
    /// 新图盖在旧图上，拖分割线看左旧右新。
    case swipe
    /// 新图半透明叠在旧图上。
    case onionSkin
    /// 逐像素差（Core Image 的 difference 混合）。
    case difference
}

/// diff 区的显示偏好（工具栏开关 / 设置页），全应用共享一份，存在 `DefaultsKey.diff*`。
///
/// 默认用 `.shared`（`UserDefaults.standard`）；测试换成私有 suite 的实例，经环境 `\.diffPreferences`
/// 注入视图、经 `DiffSlot(preferences:)` 注入加载，不写用户的偏好。
@Observable
final class DiffPreferences {
    /// App 用 `UserDefaults.standard`；测试宿主里换成一次性的私有域（同 `AppServices` 里草稿 / 只读表的做法），
    /// 用户在真 App 里设的「并排」「忽略空白」不会带进测试，测试也写不坏用户的偏好。
    static let shared = DiffPreferences(defaults: AppServices.isRunningTests
        ? UserDefaults(suiteName: "uGitTests.diffPreferences.\(UUID().uuidString)") ?? .standard
        : .standard)

    @ObservationIgnored private let defaults: UserDefaults

    var viewMode: DiffViewMode {
        didSet { defaults.set(viewMode.rawValue, forKey: DefaultsKey.diffViewMode) }
    }

    /// 忽略空白。改动后各 diff 区重新跑 diff（`DiffSlot.setWhitespace`）。
    var whitespace: GitDiffWhitespace {
        didSet { defaults.set(whitespace.rawValue, forKey: DefaultsKey.diffWhitespace) }
    }

    var imageMode: DiffImageMode {
        didSet { defaults.set(imageMode.rawValue, forKey: DefaultsKey.diffImageMode) }
    }

    var syntaxHighlighting: Bool {
        didSet { defaults.set(syntaxHighlighting, forKey: DefaultsKey.diffSyntaxHighlighting) }
    }

    /// 制表符宽度（`DiffLayout.tabWidthChoices` 之一）。改动后各 diff 区就地重排版（`DiffSlot.setTabWidth`），不重跑 git。
    var tabWidth: Int {
        didSet { defaults.set(tabWidth, forKey: DefaultsKey.diffTabWidth) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        viewMode = defaults.string(forKey: DefaultsKey.diffViewMode).flatMap(DiffViewMode.init(rawValue:)) ?? .unified
        whitespace = defaults.string(forKey: DefaultsKey.diffWhitespace).flatMap(GitDiffWhitespace.init(rawValue:)) ?? .none
        imageMode = defaults.string(forKey: DefaultsKey.diffImageMode).flatMap(DiffImageMode.init(rawValue:)) ?? .twoUp
        syntaxHighlighting = defaults.object(forKey: DefaultsKey.diffSyntaxHighlighting) as? Bool ?? true
        let storedTabWidth = defaults.integer(forKey: DefaultsKey.diffTabWidth)
        tabWidth = DiffLayout.tabWidthChoices.contains(storedTabWidth) ? storedTabWidth : DiffLayout.tabWidth
    }
}

extension EnvironmentValues {
    /// diff 区读的偏好；默认全应用那一份。
    @Entry var diffPreferences: DiffPreferences = .shared
}

extension GitDiffWhitespace {
    var title: String {
        switch self {
        case .none: String(localized: "不忽略空白")
        case .ignoreAll: String(localized: "忽略全部空白（-w）")
        case .ignoreChange: String(localized: "忽略空白数量变化（-b）")
        }
    }
}

extension DiffImageMode {
    var title: String {
        switch self {
        case .twoUp: String(localized: "并排")
        case .swipe: String(localized: "滑动")
        case .onionSkin: String(localized: "叠加")
        case .difference: String(localized: "差异")
        }
    }
}
