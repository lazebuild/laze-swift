import Foundation
@testable import Laze
import Testing

/// The suites of laze's `conformance` directory, which their READMEs describe, but those of rules and templates.
struct SuiteTests {
    @Test func values() throws {
        let models = try read("values/schemas.json")["schemas"]!.array.map { try build($0.string!) }
        let cases = try read("values/cases.json")["cases"]!.array
        let work = Arena()
        var failures: [String] = []
        for (i, c) in cases.enumerated() {
            let type = models[Int(c["schema"]!.number!)].type(named: c["type"]!.string!)!
            let value = Value(type: type, view: view(c["arena"]!.hex, UInt32(c["root"]!.number!)))
            var got = "valid"
            do {
                try value.validate(work: work)
            } catch {
                got = "\(error.code) at \(error.offset)"
            }
            let want = c["invalid"].map { "\($0["code"]!.string!) at \($0["off"]!.source)" } ?? "valid"
            if got != want {
                failures.append("case \(i): \(got), want \(want)")
            }
            guard let copy = c["copy"], got == "valid" else { continue }
            let target = Arena(copy["arenaBefore"]!.hex)
            let copied = try value.copy(to: target)
            if bytes(target) != copy["arena"]!.hex || copied.view.offset != UInt32(copy["root"]!.number!) {
                failures.append("case \(i): the copy differs")
            }
        }
        report(failures, of: cases.count)
    }

    @Test func resolve() throws {
        var failures: [String] = []
        var count = 0
        for file in try files("resolve") {
            // Another `laze:schema` than the built-in gets as far as its check only in a compile of one package, which
            // no port offers.
            for c in try read("resolve/" + file)["cases"]!.array where c["error"]?["code"]?.string != "meta_package" || c["given"] == nil {
                count += 1
                var got: String
                var want = "ok"
                do {
                    let linked = try build(c["schema"]!.string!, (c["imports"] ?? c["given"])?.strings ?? [:])
                    got = "ok"
                    if let file = c["file"], linked.file != file.hex {
                        got = "another file"
                    }
                } catch let error as BuildError {
                    got = "\(error.code) \(error.package)#\(error.pointer)"
                } catch let error as CodecError {
                    got = "\(error.code) \(c["package"]?.string ?? "example:case")#\(error.pointer)"
                }
                if let error = c["error"] {
                    want = "\(error["code"]!.string!) \(error["package"]!.string!)#\(error["pointer"]!.string!)"
                }
                if got != want {
                    failures.append("\(file): \(c["name"]!.string!): \(got), want \(want)")
                }
            }
        }
        report(failures, of: count)
    }

    @Test func layoutHashes() throws {
        let cases = try read("names/layout-hash.json")["cases"]!.array
        var failures: [String] = []
        for c in cases {
            let linked = try build(c["schema"]!.string!, c["imports"]?.strings ?? [:])
            for (name, hash) in c["hashes"]!.strings {
                // A rule, an interface and a world are no types.
                let want = hash.allSatisfy { $0 == "0" } ? nil : unhex(hash)
                if linked.layoutHash(of: name) != want {
                    failures.append("\(c["name"]!.string!): \(name)")
                }
            }
        }
        report(failures, of: cases.count)
    }

    /// The JSON mapping of each node of a layout, and the JSON of a layout.
    @Test func layouts() throws {
        let cases = try read("names/layouts.json")["cases"]!.array
        var failures: [String] = []
        for c in cases {
            let linked = try build(c["schema"]!.string!)
            let layout = try JSON(Value(type: Linked.builtIn[1].type(named: "layout")!, view: linked.layout).json(work: Arena()))
            let nodes = layout["types"]!.array
            let object = { (json: JSON?) in
                try JSONSerialization.jsonObject(with: Data(json?.bytes ?? Array("null".utf8)), options: .fragmentsAllowed) as! NSObject
            }
            for (i, want) in c["json"]!.array.enumerated() where try object(nodes[i]["json"]) != object(want) {
                failures.append("\(c["name"]!.string!): node \(i): \(nodes[i].source), want \(want.source)")
            }
        }
        report(failures, of: cases.count)
    }

    @Test func interfaceHashes() throws {
        let cases = try read("interfaces/hashes.json")["cases"]!.array
        var failures: [String] = []
        for c in cases {
            let linked = try build(c["schema"]!.string!, c["imports"]?.strings ?? [:])
            for (name, hash) in c["hashes"]!.strings {
                let parts = name.split(separator: ".").map(String.init)
                let member = linked.interface(named: parts[0])?.members.first { $0.name == parts[1] }
                if member?.hash != unhex(hash) {
                    failures.append("\(c["name"]!.string!): \(name)")
                }
            }
        }
        report(failures, of: cases.count)
    }

    @Test func bindings() throws {
        struct Given: Implementation {
            let interface: Interface
            let height: UInt32
            func call(_: UInt32, _: [Argument], _: Call) -> UInt64 { 0 }
        }
        let suite = try read("interfaces/bind.json")
        let models = try suite["schemas"]!.array.map { try build($0.string ?? $0.source) }
        let cases = suite["cases"]!.array
        var failures: [String] = []
        for c in cases {
            func interface(_ x: JSON) -> Interface {
                models[Int(x["schema"]!.number!)].interface(named: x["interface"]!.string!)!
            }
            let needs = c["imports"]!.array.map { x in
                Need(interface: interface(x), members: x["members"]!.array.map { interface(x).member(named: $0.string!)! })
            }
            let given = c["given"]!.array.map { Given(interface: interface($0), height: UInt32($0["height"]?.number ?? 0)) }
            var got: String
            do {
                got = try bind(needs, to: given).map { "\($0.members)" }.joined(separator: ", ")
            } catch {
                got = "\(error)"
            }
            let want = c["error"].map { e in
                "\(e["code"]!.string!): \(e["package"]!.string!) \(e["interface"]!.string!)\(e["member"].map { "." + $0.string! } ?? "")"
            } ?? c["bound"]!.array.map { "\($0.array.map { $0.number! })" }.joined(separator: ", ")
            if got != want {
                failures.append("\(c["name"]!.string!): \(got), want \(want)")
            }
        }
        report(failures, of: cases.count)
    }
}
