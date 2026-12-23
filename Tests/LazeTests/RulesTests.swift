import Foundation
import Laze
import Testing

struct RulesTests {
    /// The rules suite: each case's schema is built, and its value decoded and checked.
    @Test func suite() throws {
        var failures: [String] = []
        var count = 0
        let work = Arena()
        for file in try files("rules") {
            for c in try read("rules/" + file)["cases"]!.array {
                count += 1
                let type = try build(c["schema"]!.string!, c["imports"]?.strings ?? [:]).type(named: c["type"]!.string!)!
                let arena = Arena()
                let pad = c["pad"]?.array.map { Int($0.number!) } ?? [0, 0]
                _ = try ArenaList<UInt8>(count: pad[0], in: arena)
                let value = try Value(json: Array(c["input"]!.string!.utf8).span, as: type, in: arena)
                _ = try ArenaList<UInt8>(count: pad[1], in: arena)
                let got = try Checked(Rules(type), value, work: work)
                if got != Checked(c) {
                    failures.append("\(file): \(c["name"]!.string!): \(got), want \(Checked(c))")
                }
            }
        }
        report(failures, of: count)
    }

    /// The program suite but its templates: each case's value is checked by a compiled program.
    @Test func programs() throws {
        var failures: [String] = []
        var count = 0
        let work = Arena()
        for file in try files("program") where file != "file.json" && file != "template.json" {
            let suite = try read("program/" + file)
            let linked = link(suite["bundles"]!)
            for (i, c) in suite["cases"]!.array.enumerated() {
                count += 1
                let type = linked[Int(c["bundle"]!.number!)].type(named: c["type"]!.string!)!
                let value = Value(type: type, view: view(c["arena"]!.hex, UInt32(c["root"]!.number!)))
                let got = try Checked(Rules(type), value, work: work)
                if got != Checked(c) {
                    failures.append("\(file) case \(i): \(got), want \(Checked(c))")
                }
            }
        }
        report(failures, of: count)
    }

    /// Linking a file of another kind or version, or without its parts, traps.
    @Test(arguments: 0..<5)
    func header(i: Int) async throws {
        let cases = try read("program/file.json")["cases"]!.array
        #expect(cases.count == 5)
        let hex = cases[i]["file"]!.string!
        guard cases[i]["error"] != nil else {
            _ = Linked(file: unhex(hex), imports: [])
            return
        }
        await #expect(processExitsWith: .failure) { [hex = hex as String] in
            _ = Linked(file: unhex(hex), imports: [])
        }
    }
}

/// Links the bundles of a program suite, each after those it imports.
func link(_ bundles: JSON) -> [Linked] {
    var linked: [Linked] = []
    for b in bundles.array {
        linked.append(Linked(file: b["file"]!.hex, imports: b["imports"]!.array.map { linked[Int($0.number!)] }))
    }
    return linked
}
