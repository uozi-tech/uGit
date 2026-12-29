import Foundation

/// 新建仓库时可选的 .gitignore 模板（随 App 打包，见 `uGit/Resources/RepositoryTemplates/README.md`）。
nonisolated struct GitignoreTemplate: Hashable, Identifiable, Sendable {
    /// 资源文件名（不含扩展名），也是显示名。
    let name: String
    var id: String { name }

    /// 弹窗里的顺序：先 Apple 平台，再常见语言，最后编辑器 / 系统。
    static let all: [GitignoreTemplate] = ["Swift", "Xcode", "Node", "Python", "Go", "Rust", "Java", "C++", "Unity", "macOS"]
        .map(GitignoreTemplate.init(name:))

    /// 模板全文；资源缺失时为 `nil`。
    func contents(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: "gitignore") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

/// 新建仓库时可选的许可证（全文随 App 打包）。
nonisolated struct LicenseTemplate: Hashable, Identifiable, Sendable {
    /// SPDX 标识，也是资源文件名。
    let spdx: String
    /// 显示名。
    let title: String
    var id: String { spdx }

    static let all: [LicenseTemplate] = [
        LicenseTemplate(spdx: "MIT", title: "MIT License"),
        LicenseTemplate(spdx: "Apache-2.0", title: "Apache License 2.0"),
        LicenseTemplate(spdx: "GPL-3.0", title: "GNU GPLv3"),
        LicenseTemplate(spdx: "BSD-2-Clause", title: "BSD 2-Clause License"),
        LicenseTemplate(spdx: "BSD-3-Clause", title: "BSD 3-Clause License"),
        LicenseTemplate(spdx: "MPL-2.0", title: "Mozilla Public License 2.0"),
        LicenseTemplate(spdx: "Unlicense", title: "The Unlicense"),
    ]

    /// 写进许可证的字段（占位符 `[year]` / `{year}` 等）。
    struct Fields: Equatable, Sendable {
        var fullname: String
        var email: String = ""
        var project: String = ""
        var description: String = ""
        var year: String
    }

    func body(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: spdx, withExtension: "license") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 替换占位符。choosealicense 的模板有的写 `[year]`、有的写 `{year}`，两种都认（同 GitHub Desktop）。
    /// 没给值的字段（如姓名为空）照样替换成空串，不留下方括号。
    static func render(_ body: String, fields: Fields) -> String {
        let values: [(String, String)] = [
            ("fullname", fields.fullname),
            ("email", fields.email),
            ("project", fields.project),
            ("description", fields.description),
            ("year", fields.year),
        ]
        var result = body
        for (token, value) in values {
            result = result.replacingOccurrences(of: "[\(token)]", with: value)
            result = result.replacingOccurrences(of: "{\(token)}", with: value)
        }
        return result
    }
}

/// 新建仓库写入的 README：`# 名称`，有说明时空一行接说明。
nonisolated enum ReadmeTemplate {
    static func render(name: String, description: String) -> String {
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? "# \(name)\n" : "# \(name)\n\n\(description)\n"
    }
}
