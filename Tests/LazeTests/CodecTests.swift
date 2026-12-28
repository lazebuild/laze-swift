import Foundation
import Laze
import Testing

/// JSON, or CBOR in one of its forms. Each has the name that a case of `conformance/cbor` gives it.
enum Format: String, CaseIterable {
    case json, map, array

    /// The bytes of a message of a suite, which has CBOR in hex.
    func bytes(_ text: String) -> [UInt8] { self == .json ? Array(text.utf8) : unhex(text) }

    /// A message as a suite has it.
    func text(_ bytes: [UInt8]) -> String {
        self == .json
            ? String(decoding: bytes, as: UTF8.self) : bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    func decode(_ message: [UInt8], as type: LinkedType, in arena: Arena) throws(CodecError) -> Value {
        self == .json ? try Value(json: message.span, as: type, in: arena) : try Value(cbor: message.span, as: type, in: arena)
    }

    func decode(_ source: Source, as type: LinkedType, in arena: Arena, work: Arena) throws -> Value {
        self == .json
            ? try Value(json: source, as: type, in: arena, work: work) : try Value(cbor: source, as: type, in: arena, work: work)
    }

    func encode(_ value: Value, work: Arena) throws(CodecError) -> [UInt8] {
        switch self {
        case .json: try value.json(work: work)
        case .map: try value.cbor(work: work)
        case .array: try value.cbor(options: CBOREncodeOptions(form: .array), work: work)
        }
    }

    func encode(_ value: Value, to sink: Sink, work: Arena) throws {
        switch self {
        case .json: try value.json(to: sink, work: work)
        case .map: try value.cbor(to: sink, work: work)
        case .array: try value.cbor(to: sink, options: CBOREncodeOptions(form: .array), work: work)
        }
    }
}

struct CodecTests {
    private let work = Arena()

    /// The offset of the value that `message` decodes to, or its error. A source that gives a byte at a time must
    /// do the same. A failure must leave the arena as it was, and a value must be valid.
    private func decode(_ format: Format, _ type: LinkedType, _ message: [UInt8], _ arena: Arena) throws -> Result<UInt32, CodecError> {
        let before = bytes(arena)
        let other = Arena(before)
        var at = 0
        let source: Source = { span in
            guard at < message.count else { return 0 }
            span[0] = message[at]
            at += 1
            return 1
        }
        do {
            let value = try format.decode(message, as: type, in: arena)
            let read = try format.decode(source, as: type, in: other, work: work)
            #expect(read.view.offset == value.view.offset && bytes(other) == bytes(arena))
            try value.validate(work: work)
            return .success(value.view.offset)
        } catch let error as CodecError {
            let read = #expect(throws: CodecError.self) { try format.decode(source, as: type, in: other, work: work) }
            #expect(read?.code == error.code && read?.offset == error.offset)
            #expect(bytes(arena) == before && bytes(other) == before)
            return .failure(error)
        }
    }

    private struct Gone: Error {}

    /// The value as a suite has it, or the code and pointer of its error. A sink must take the same, and one that
    /// throws must end the encode.
    private func encode(_ format: Format, _ value: Value) throws -> String {
        var written: [UInt8] = []
        var calls = 0
        do {
            let message = try format.encode(value, work: work)
            try format.encode(value, to: { written.append(copying: $0) }, work: work)
            #expect(written == message)
            #expect(throws: Gone.self) {
                try format.encode(value, to: { _ in
                    calls += 1
                    throw Gone()
                }, work: work)
            }
            #expect(calls == 1)
            return format.text(message)
        } catch let error as CodecError {
            #expect(throws: error) { try format.encode(value, to: { _ in }, work: work) }
            return "\(error.code) \(error.pointer)"
        }
    }

    /// The code and pointer of an error of a suite.
    private func fault(_ error: JSON) -> String { "\(error["code"]!.string!) \(error["pointer"]!.string!)" }

    private func runJSON(_ c: JSON, _ linked: Linked) throws -> String? {
        let type = linked.type(named: c["type"]!.string!)!
        let to = c["encodeAs"].map { linked.type(named: $0.string!)! } ?? type
        let error = c["error"].map(fault)
        let want = error ?? c["output"]?.string ?? ""
        let input = c["inputHex"]?.hex ?? c["input"].map { Array($0.string!.utf8) }
        guard let input else {
            let value = Value(type: type, view: view(c["arena"]!.hex, UInt32(c["root"]!.number!)))
            if let invalid = c["invalid"] {
                let error = #expect(throws: ValidationError.self) { try value.validate(work: work) }
                let got = "\(error?.code ?? "") \(error?.offset ?? 0)"
                let want = "\(invalid["code"]!.string!) \(invalid["off"]!.source)"
                return got == want ? nil : "validate: \(got), want \(want)"
            }
            try value.validate(work: work)
            let got = try encode(.json, value)
            return got == want ? nil : "\(got), want \(want)"
        }
        let arena = Arena()
        switch try decode(.json, type, input, arena) {
        case .failure(let error):
            let got = "\(error.code) \(error.pointer)"
            if got != want {
                return "\(got), want \(want)"
            }
        case .success(let offset):
            let got = try encode(.json, Value(type: to, view: RawView(arena: arena, offset: offset)))
            if got != want {
                return "\(got), want \(want)"
            }
        }
        if let after = c["arena"] {
            // Decoding after other values gives exactly these bytes.
            let arena = c["arenaBefore"].map { Arena($0.hex) } ?? Arena()
            guard try decode(.json, type, input, arena) == .success(UInt32(c["root"]!.number!)), bytes(arena) == after.hex else {
                return "another arena"
            }
        }
        if error == nil, c["encodeAs"] == nil {
            let arena = Arena()
            guard case .success(let offset) = try decode(.json, type, Array(want.utf8), arena),
                try encode(.json, Value(type: type, view: RawView(arena: arena, offset: offset))) == want
            else {
                return "the output decodes to another value"
            }
        }
        // No proper prefix of a container or a string is a value.
        let end = input.lastIndex { !" \t\r\n".utf8.contains($0) } ?? 0
        if input.count < 1 << 10, let first = input.first, "[{\"".utf8.contains(first), error?.hasPrefix("syntax") != true {
            for i in 0..<end {
                if case .success = try decode(.json, type, Array(input[..<i]), arena) {
                    return "a prefix of \(i) bytes decodes"
                }
            }
        }
        return nil
    }

    private func runCBOR(_ c: JSON, _ linked: Linked) throws -> String? {
        let type = linked.type(named: c["type"]!.string!)!
        if let message = c["cbor"]?.hex {
            let arena = Arena()
            var got: String
            // The form is that of an encode. A decode takes both.
            switch try decode(.array, type, message, arena) {
            case .failure(let error): got = "\(error.code) \(error.pointer) at \(error.offset)"
            case .success(let offset): got = try encode(.array, Value(type: type, view: RawView(arena: arena, offset: offset)))
            }
            let want = c["error"].map { "\(fault($0)) at \($0["offset"]!.source)" } ?? c["array"]!.string!
            return got == want ? nil : "\(got), want \(want)"
        }
        var values: [(name: String, value: Value)] = []
        if let given = c["arena"] {
            values.append(("arena", Value(type: type, view: view(given.hex, UInt32(c["root"]!.number!)))))
            try values[0].value.validate(work: work)
        } else {
            for format in Format.allCases {
                guard let text = c[format.rawValue]?.string else { continue }
                let arena = Arena()
                switch try decode(format, type, format.bytes(text), arena) {
                case .failure(let error): return "\(format): \(error)"
                case .success(let offset): values.append((format.rawValue, Value(type: type, view: RawView(arena: arena, offset: offset))))
                }
            }
        }
        let first = values[0].value
        for (name, value) in values.dropFirst() {
            // The array form may have the parts of a value in another order, and then leaves another arena. A copy has
            // one order.
            let same = name == "array"
                ? bytes(try value.copy(to: Arena()).view.arena) == bytes(try first.copy(to: Arena()).view.arena)
                : value.view.offset == first.view.offset && bytes(value.view.arena) == bytes(first.view.arena)
            if !same {
                return "\(name) decodes to another value than \(values[0].name)"
            }
        }
        for format in Format.allCases {
            guard let member = c[format.rawValue] else { continue }
            let want = member.string ?? fault(member)
            for (name, value) in values {
                let got = try encode(format, value)
                if got != want {
                    return "\(format) of \(name): \(got), want \(want)"
                }
            }
            guard format != .json, let message = member.string.map(unhex) else { continue }
            // No proper prefix is a message, and nothing follows one.
            for end in 0...message.count {
                let data = end < message.count ? Array(message[..<end]) : message + [0]
                guard case .failure(let error) = try decode(format, type, data, first.view.arena), error.code == "syntax",
                    end < message.count || error.offset == end
                else {
                    return "\(format): \(format.text(data)) does not fail as it should"
                }
            }
        }
        return nil
    }

    /// Runs the cases of a file of a suite on the schema that it names.
    private func run(_ suite: String, _ file: String, _ run: (JSON, Linked) throws -> String?) throws {
        let cases = try read("\(suite)/\(file)")
        let text = { (path: String) in
            String(decoding: try Data(contentsOf: conformance.appending(path: "\(suite)/\(path)")), as: UTF8.self)
        }
        let linked = try build(text(cases["schema"]!.string!), cases["imports"]?.strings.mapValues { try text($0) } ?? [:])
        var failures: [String] = []
        for (i, c) in cases["cases"]!.array.enumerated() {
            if let failure = try run(c, linked) {
                failures.append("case \(i) \(c["type"]!.string!): \(failure.prefix(300))")
            }
        }
        report(failures, of: cases["cases"]!.array.count)
    }

    @Test(arguments: try files("json").filter { $0 != "schema.json" })
    func json(file: String) throws { try run("json", file, runJSON) }

    @Test(arguments: try files("cbor").filter { $0 != "schema.json" })
    func cbor(file: String) throws { try run("cbor", file, runCBOR) }

    /// A text of the decoder's window, 16 KiB, cut anywhere in a token, fails from a source as it does in memory.
    @Test func sourcesEndWithTheWindow() throws {
        let text = #"{"$schema":"laze:schema","$package":"example:x","l":{"$type":"list","of":"string"},"m":{"$type":"map","key":"string","value":"u32"}}"#
        let linked = try build(text)
        for (name, open, item) in [("l", "[", #""a\u00e9","#), ("m", "{", #""a":12,"#)] {
            for pad in 0..<item.utf8.count {
                let text = Array((String(repeating: " ", count: pad) + open + String(repeating: item, count: 1 << 14)).utf8.prefix(1 << 14))
                var at = 0
                let source: Source = { span in
                    let count = min(span.count, text.count - at)
                    for i in 0..<count {
                        span[i] = text[at + i]
                    }
                    at += count
                    return count
                }
                let type = linked.type(named: name)!
                let want = #expect(throws: CodecError.self) { try Value(json: text.span, as: type, in: Arena()) }
                let got = #expect(throws: CodecError.self) { try Value(json: source, as: type, in: Arena(), work: work) }
                #expect(got?.code == want?.code && got?.offset == want?.offset, "\(name) \(pad)")
            }
        }
    }

    private func string() throws -> LinkedType {
        try build(#"{"$schema":"laze:schema","$package":"example:x","s":"string"}"#).type(named: "s")!
    }

    /// The maxes of the arenas bound what a decode keeps of a string that does not end. JSON keeps it in the work
    /// arena until it is whole, and CBOR in the arena of the value.
    @Test(arguments: [Format.json, .map])
    func arenasBoundSources(format: Format) throws {
        let type = try string()
        let (arena, work) = (Arena(max: 1 << 16), Arena(max: 1 << 16))
        var given = 0
        let error = #expect(throws: CodecError.self) {
            try format.decode({ span in
                // 0x61 is an `a`, and in CBOR also the head of a chunk of one byte.
                span[0] = given > 0 ? 0x61 : format == .json ? 0x22 : 0x7f
                given += 1
                return given < 1 << 20 ? 1 : 0
            }, as: type, in: arena, work: work)
        }
        #expect(error?.code == "too_large" && given <= 1 << 17 && arena.count == Arena.reserved)
    }

    /// The error that a source throws is that of the decode.
    @Test(arguments: [Format.json, .map])
    func sourcesThatThrow(format: Format) throws {
        let (type, arena) = (try string(), Arena())
        #expect(throws: Gone.self) { try format.decode({ _ in throw Gone() }, as: type, in: arena, work: work) }
        #expect(arena.count == Arena.reserved)
    }
}
