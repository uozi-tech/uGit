import AppKit
import UDesignKit

/// 语法高亮的配色：直接取 UD 的代码配色 token（`UD.CodeSpec`，即 `UD.synKw` / `synStr` / … 的色值），
/// 按 `DiffSyntaxKind` 的顺序排。diff 区的底是 `udWell` 的 `UD.termBg`，这套 token 本来就是为它配的；
/// `PaletteTokenTests` 在深浅两种外观下对 diff 的各种行底（普通 / 新增 / 删除）做对比度守卫。
enum DiffSyntaxPalette {
    static let keyword = UD.dynNS(UD.CodeSpec.kw.dark, UD.CodeSpec.kw.light)
    static let string = UD.dynNS(UD.CodeSpec.str.dark, UD.CodeSpec.str.light)
    static let comment = UD.dynNS(UD.CodeSpec.comment.dark, UD.CodeSpec.comment.light)
    static let number = UD.dynNS(UD.CodeSpec.num.dark, UD.CodeSpec.num.light)
    static let type = UD.dynNS(UD.CodeSpec.fn.dark, UD.CodeSpec.fn.light)

    /// 按 `DiffSyntaxKind.rawValue` 取。
    static let colors: [NSColor] = DiffSyntaxKind.allCases.map { kind in
        switch kind {
        case .keyword: keyword
        case .string: string
        case .comment: comment
        case .number: number
        case .type: type
        }
    }
}
