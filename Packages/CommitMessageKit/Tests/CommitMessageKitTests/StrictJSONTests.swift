import Foundation
import Testing
@testable import CommitMessageKit

@Suite("严格 JSON（等同 JS JSON.parse）")
struct StrictJSONTests {
    @Test("合法输入")
    func accepts() {
        #expect(StrictJSON.parse(#" {"a": [1, -2.5e3, true, false, null, "x\n\u00e9\/"]} "#)
            == .object(["a": .array([.number(1), .number(-2500), .bool(true), .bool(false), .null, .string("x\né/")])]))
        #expect(StrictJSON.parse(#"{"k":1,"k":2}"#) == .object(["k": .number(2)]))
        #expect(StrictJSON.parse("0") == .number(0))
        #expect(StrictJSON.parse(#""""#) == .string(""))
    }

    @Test("JS 会拒绝的输入一律拒绝")
    func rejects() {
        for text in [
            #"{"a":1,}"#, "[1,]", "{a:1}", "{'a':1}", "01", "1.", ".5", "+1", "NaN",
            #""\x""#, "\"a\u{1}b\"", "{} x", "", " ", "// c\n{}", #"{"a":1"#, "tru",
        ] {
            #expect(StrictJSON.parse(text) == nil, "\(text.debugDescription)")
        }
    }
}
