import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-17 offline CLI contract")
struct XYZAXITests {
    @Test func offlineHomeAndJSONHelp() throws {
        let home = CLI.run(["--format", "json"])
        #expect(home.exitCode == 0)
        let object = try #require(JSONSerialization.jsonObject(with: Data(home.output.utf8)) as? [String: Any])
        #expect(object["bin"] as? String == "xyz-axi")
        #expect(object["network"] as? String == "offline")
        #expect(object["account"] as? String == "not_checked")
        let help = CLI.run(["--help", "--format", "json"])
        let helpObject = try #require(JSONSerialization.jsonObject(with: Data(help.output.utf8)) as? [String: Any])
        #expect(help.exitCode == 0)
        #expect((helpObject["options"] as? [[String: Any]])?.count == 3)
        #expect((helpObject["examples"] as? [String])?.count == 3)
    }

    @Test func officialTOONExamples() {
        // These examples exercise the TOON specification 4.4.0 encoding rules.
        let value: Value = .object([
            ("pairs", .array([.array([.string("a"), .string("b")]), .array([.string("c,d"), .string("e:f"), .string("true")])])),
            ("empty", .array([])),
            ("nested", .object([("text", .string("中文\n\"quoted\"")), ("present", .bool(false)), ("missing", .null)])),
        ])
        #expect(Renderer.render(value, format: .toon) == "pairs[2]:\n  - [2]: a,b\n  - [3]: \"c,d\",\"e:f\",\"true\"\nempty: []\nnested:\n  text: \"中文\\n\\\"quoted\\\"\"\n  present: false\n  missing: null\n")
    }

    @Test func officialTableExamples() {
        let ada: Value = .object([("city", .string("London")), ("active", .bool(true))])
        let lin: Value = .object([("city", .string("Taipei")), ("active", .bool(false))])
        let table: Value = .object([("people", .array([
            .object([("name", .string("Ada")), ("profile", ada)]),
            .object([("name", .string("Lin")), ("profile", lin)]),
        ]))])
        #expect(Renderer.render(table, format: .toon) == "people[2]{name,profile{city,active}}:\n  Ada,London,true\n  Lin,Taipei,false\n")
        let keyed: Value = .object([("people", .object([("ada", ada), ("lin", lin)]))])
        #expect(Renderer.render(keyed, format: .toon) == "people[2:]{city,active}:\n  ada: London,true\n  lin: Taipei,false\n")
    }

    @Test func skillExamplesAreAvailable() throws {
        let text = try String(contentsOfFile: "skills/xiaoyuzhou/SKILL.md", encoding: .utf8)
        #expect(text == CLI.skillDocument)
        let snippets = text.split(separator: "`").map(String.init).filter { $0.hasPrefix("xyz-axi ") }
        #expect(!snippets.isEmpty)
        for snippet in snippets {
            let args = snippet.split(separator: " ").dropFirst().map(String.init)
            #expect(CLI.run(args).exitCode == 0)
        }
    }

    @Test func officialNumberAndUnicodeExamples() {
        #expect(Renderer.render(.number(123456789012345680000), format: .toon) == "123456789012345680000\n")
        #expect(Renderer.render(.string("\u{feff}8"), format: .toon) == "\"\u{feff}8\"\n")
        #expect(Renderer.render(.string("\u{8}\u{c}"), format: .toon) == "\"\\u0008\\u000c\"\n")
    }

    @Test func versionsAndValidation() throws {
        for flag in ["-v", "-V", "--version"] {
            let result = CLI.run([flag])
            #expect(result.exitCode == 0)
            #expect(result.output == "1.0.0\n")
        }
        let invalid = CLI.run(["--format", "json", "--limt"])
        #expect(invalid.exitCode == 2)
        let object = try #require(JSONSerialization.jsonObject(with: Data(invalid.output.utf8)) as? [String: Any])
        #expect(object["code"] as? String == "VALIDATION_ERROR")
        for arguments in [["--format"], ["--format", "xml"], ["--format", "json", "--format", "toon"]] {
            let result = CLI.run(arguments)
            #expect(result.exitCode == 2)
            #expect(result.output.contains("code: VALIDATION_ERROR"))
        }
    }
}
