#if os(Windows)
import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

@Suite("Windows 上启动 git")
struct WindowsProcessTests {
    @Test("参数原样传到：空格、引号、反斜杠、换行、中文、空串")
    func arguments() async throws {
        let repo = try await TemporaryRepository.make()
        let tricky = ["a b", "\"", "\\", "a\\", "a b\\", "a\\\\\"b", "\\\"", "1\r\n2", "中文 😀", "", "%PATH%", "^&|<>", "*", "'x'"]
        let output = try await repo.runner.run(["-c", "alias.each-argument=!f() { for a in \"$@\"; do printf '[%s]' \"$a\"; done; }; f", "each-argument"] + tricky, in: repo.url)
        #expect(output.stdoutString == tricky.map { "[\($0)]" }.joined())
        #expect(WindowsProcess.commandLine(["a", "", "b c", "d\\"]) == #"a "" "b c" d\"#)
    }

    @Test("同时启动很多个，谁也不占着别人的管道")
    func manyAtOnce() async throws {
        let repo = try await TemporaryRepository.make()
        let (runner, url) = (repo.runner, repo.url)
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<40 {
                group.addTask {
                    try await runner.run(["hash-object", "--stdin"], in: url, options: GitRunOptions(standardInput: Data("\(index)".utf8))).trimmedStdout
                }
            }
            var all: Set<String> = []
            for try await hash in group { all.insert(hash) }
            #expect(all.count == 40)
        }
    }

    @Test("环境变量块：按名字排序，两个零结尾")
    func environment() {
        #expect(WindowsProcess.environmentBlock(["b": "2", "A": "1"]) == Array("A=1".utf16) + [0] + Array("b=2".utf16) + [0, 0])
        #expect(WindowsProcess.environmentBlock([:]) == [0, 0])
    }
}
#endif
