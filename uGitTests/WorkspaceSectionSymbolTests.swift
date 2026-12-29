import AppKit
import Testing
@testable import uGit

@Suite("导航栏图标")
struct WorkspaceSectionSymbolTests {
    @Test("每个分区的线框 / 选中图标都是系统里存在的 SF Symbol（写错名字导航栏会是空白）")
    func symbolsExist() {
        for section in WorkspaceSection.allCases {
            for name in [section.symbol.outline, section.symbol.filled] {
                #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(section)：\(name) 不存在")
            }
        }
    }
}
