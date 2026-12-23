import Foundation
@testable import Laze
import Testing

/// The template suite, compiled from its sources, and the templates of the program suite, from their programs.
struct TemplateTests {
    @Test(arguments: try files("template").filter { $0 != "escape-corpus.json" })
    func suite(file: String) throws {
        let suite = try read("template/" + file)
        let documents = try documents()
        var sets: [String: Loaded] = [:]
        var failures: [String] = []
        let cases = suite["cases"]!.array
        for c in cases {
            let name = c["set"]!.string!
            let set = try sets[name] ?? Loaded(suite["sets"]![name]!, documents)
            sets[name] = set
            if let failure = try run(c, set) {
                failures.append("\(c["name"]!.string!): \(failure.prefix(400))")
            }
        }
        report(failures, of: cases.count)
    }

    @Test func programs() throws {
        let suite = try read("program/template.json")
        let linked = link(suite["bundles"]!)
        var sets: [String: Loaded] = [:]
        for s in suite["sets"]!.array {
            let packages = s["bundles"]!.array.map { linked[Int($0.number!)] }
            sets[s["name"]!.string!] = try Loaded(TemplateSet(file: s["program"]!.hex, packages: packages))
        }
        var failures: [String] = []
        let cases = suite["cases"]!.array
        for (i, c) in cases.enumerated() {
            if let failure = try run(c, sets[c["set"]!.string!]!) {
                failures.append("case \(i): \(failure.prefix(400))")
            }
        }
        report(failures, of: cases.count)
    }

    @Test func escapes() throws {
        let suite = try read("template/escape-corpus.json")
        let documents = try documents()
        var failures: [String] = []
        var count = 0
        for group in suite["groups"]!.array {
            let set = try Loaded(suite["sets"]![group["set"]!.string!]!, documents)
            for input in group["inputs"]!.array {
                count += 1
                let value = group["constructor"].map { "{\"\($0.string!)\":\(input.array[0].source)}" } ?? input.array[0].source
                let got = try set.render("page.main", [JSON(Array(value.utf8))], [:], nil)
                if got.output != input.array[1].string || got.reports.isEmpty != (input.array.count == 2) {
                    failures.append("\(group["set"]!.string!) of \(value.prefix(100)): \(got)")
                }
            }
        }
        report(failures, of: count)
    }

    private func run(_ c: JSON, _ set: Loaded) throws -> String? {
        let got = try set.render(c["func"]!.string!, c["args"]?.array ?? [], c["answers"].map { Dictionary(uniqueKeysWithValues: $0.members) } ?? [:], c["limits"])
        let want = Rendered(
            output: c["output"]?.string, reports: c["filtered"]?.array.map { $0.string! } ?? [], error: c["error"]?.string,
            spent: c["steps"].map { Spent(steps: $0.number!, bytes: c["bytes"]!.number!) })
        return got == want ? nil : "got \(got), want \(want)"
    }

    /// The text of each schema of the suite, by its package.
    private func documents() throws -> [String: String] {
        let directory = conformance.appending(path: "template/schemas")
        var documents: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: directory.path) where path.hasSuffix(".json") {
            let document = try read("template/schemas/" + path)
            documents[document["$package"]!.string!] = document.source
        }
        return documents
    }
}

/// What a case gives. A render that fails has no output and no reports.
private struct Rendered: Equatable {
    var output: String?
    var reports: [String] = []
    var error: String?
    var spent: Spent?
}

private struct Loaded {
    let set: TemplateSet?
    /// The error of a set that does not compile.
    var error: String?

    init(_ set: TemplateSet) { self.set = set }

    init(_ s: JSON, _ documents: [String: String]) throws {
        let sources = s["sources"]!.strings.sorted { $0.key < $1.key }.map { TemplateSource(label: $0.key, text: $0.value) }
        do {
            let package = try build(s["package"]!.source, documents)
            let file = try compile(sources, as: s["mode"]!.string! == "html" ? .html : .text, for: package).file
            set = try TemplateSet(file: file, packages: [package])
        } catch let failure as SetError {
            // A case records the first error.
            (set, error) = (nil, "\(failure.diagnostics[0])")
        } catch let failure as BuildError {
            (set, error) = (nil, "\(failure)")
        }
    }

    func render(_ name: String, _ inputs: [JSON], _ answers: [String: JSON], _ limits: JSON?) throws -> Rendered {
        guard let set else { return Rendered(error: error) }
        let instance: Instance
        do {
            instance = try set.instantiate(with: set.imports.map { Host(interface: $0, answers: answers) })
        } catch {
            return Rendered(error: "\(error)")
        }
        let parts = name.split(separator: ".").map(String.init)
        let export = instance.export(named: parts[0])!
        guard let member = export.interface.member(named: parts[1]) else {
            return Rendered(error: "\(parts[0]) has no func \(parts[1])")
        }
        let params = export.interface.members[Int(member)].params
        var arguments: [Argument] = []
        var size: UInt64 = 0
        for (i, input) in inputs.enumerated() {
            guard i < params.count else {
                arguments.append(.scalar(0))
                continue
            }
            do {
                let value = try input.value(of: params[i].type, in: Arena())
                arguments.append(value.argument(params[i].type))
                if limits?["steps"] == nil || limits?["bytes"] == nil {
                    size += 8 + (params[i].type.passing == .scalar ? 0 : try value.validate(work: Arena()))
                }
            } catch let error as JSONError {
                return Rendered(error: "argument \(i + 1): \(error.code) at \"\(error.pointer)\"")
            }
        }
        var output: [UInt8] = []
        var reports: [String] = []
        arguments.append(.sink { output.append(copying: $0) })
        if params.last?.type.passing == .values {
            arguments.append(.values { reports.append("\(Html.Report($0))") })
        }
        let call = Call(out: Arena())
        if let limits {
            var l = Limits.untrusted(size)
            for (name, value) in limits.members {
                switch name {
                case "steps": l.steps = value.number!
                case "bytes": l.bytes = value.number!
                case "output": l.output = UInt32(value.number!)
                default: l.depth = UInt32(value.number!)
                }
            }
            call.limits = l
        }
        do {
            try export.render(member, arguments, call)
            return Rendered(output: String(decoding: output, as: UTF8.self), reports: reports, spent: call.spent)
        } catch CallError.render(let error) {
            return Rendered(error: "\(error)", spent: call.spent)
        }
    }
}

extension JSON {
    /// The value of the JSON as the type of a param of a member, or of its result.
    fileprivate func value(
        of type: LinkedType, in arena: Arena
    ) throws -> Value {
        guard type.node.kind == .trusted else {
            return try Value(json: Array(text).span, as: type, in: arena)
        }
        let out = RawView(arena: arena, offset: try arena.allocate(size: 8, alignment: 4))
        let text = members[0].value.string!
        switch members[0].key {
        case "escape": out.write(try Html.Html(escaping: text, in: arena), at: 0)
        case "sanitize": out.write(try Html.Url(sanitizing: text, in: arena), at: 0)
        default: out.write(try ArenaString(text, in: arena), at: 0)
        }
        return Value(type: type, view: out)
    }
}

extension Value {
    /// The value as an argument of a call.
    fileprivate func argument(_ type: LinkedType) -> Argument {
        switch type.passing {
        case .scalar: .scalar(bits)
        case .text: .text(view.read(0))
        case .bytes: .bytes(view.read(0))
        default: .value(view)
        }
    }

    /// The bits of a scalar.
    fileprivate var bits: UInt64 {
        (0..<type.size).reduce(0) { $0 | UInt64(view.load($1, as: UInt8.self)) << (8 * $1) }
    }
}

/// Answers the members of an interface with the answers of a case.
private struct Host: Implementation {
    let interface: Interface
    let answers: [String: JSON]
    var height: UInt32 { 0 }

    func call(_ member: UInt32, _: [Argument], _ call: Call) throws -> UInt64 {
        let m = interface.members[Int(member)]
        let key = "\(interface.name).\(m.name)"
        guard let answer = answers[key] else {
            throw CallError.failed("no answer for \(key)")
        }
        do {
            let value = try answer.value(of: m.type!, in: call.out)
            #expect(value.view.offset == Arena.reserved)
            return m.type!.passing == .scalar ? value.bits : 0
        } catch let error as JSONError {
            throw CallError.failed("\(error.code) at \"\(error.pointer)\"")
        }
    }
}
