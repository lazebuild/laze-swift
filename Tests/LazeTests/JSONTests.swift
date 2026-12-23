import Foundation
import Laze
import Testing

struct JSONTests {
    private let work = Arena()

    /// The outcome of a decode: the value's offset, or the error's code and pointer.
    private enum Decoded: Equatable {
        case value(UInt32)
        case error(String)
    }

    /// Decodes `text` whole, and through a source that gives a byte at a time, which must do the same. A failure
    /// must leave the arena as it was, and a value must be valid.
    private func decode(_ type: LinkedType, _ text: [UInt8], _ arena: Arena) throws -> Decoded {
        let before = bytes(arena)
        let other = Arena(before)
        var at = 0
        let source: Source = { span in
            guard at < text.count else { return 0 }
            span[0] = text[at]
            at += 1
            return 1
        }
        do {
            let value = try Value(json: text.span, as: type, in: arena)
            let read = try Value(reading: source, as: type, in: other, work: work)
            #expect(read.view.offset == value.view.offset && bytes(other) == bytes(arena))
            try value.validate(work: work)
            return .value(value.view.offset)
        } catch let error as JSONError {
            #expect(bytes(arena) == before)
            let read = #expect(throws: JSONError.self) { try Value(reading: source, as: type, in: other, work: work) }
            #expect(read?.code == error.code && read?.offset == error.offset)
            return .error("\(error.code) \(error.pointer)")
        }
    }

    private struct Gone: Error {}

    /// The JSON of a value, or the code and pointer of its error. A sink must take the same, and one that throws
    /// must end the encode.
    private func encode(_ value: Value) throws -> String {
        var written: [UInt8] = []
        var calls = 0
        do {
            let text = try value.json(work: work)
            try value.json(to: { written.append(copying: $0) }, work: work)
            #expect(written == text)
            #expect(throws: Gone.self) {
                try value.json(to: { _ in
                    calls += 1
                    throw Gone()
                }, work: work)
            }
            #expect(calls == 1)
            return String(decoding: text, as: UTF8.self)
        } catch let error as JSONError {
            #expect(throws: error) { try value.json(to: { _ in }, work: work) }
            return "\(error.code) \(error.pointer)"
        }
    }

    private func run(_ c: JSON, _ linked: Linked) throws -> String? {
        let type = linked.type(named: c["type"]!.string!)!
        let to = c["encodeAs"].map { linked.type(named: $0.string!)! } ?? type
        let error = c["error"].map { "\($0["code"]!.string!) \($0["pointer"]!.string!)" }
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
            let got = try encode(value)
            return got == want ? nil : "\(got), want \(want)"
        }
        let arena = Arena()
        switch try decode(type, input, arena) {
        case .error(let got):
            if got != want {
                return "\(got), want \(want)"
            }
        case .value(let offset):
            let got = try encode(Value(type: to, view: RawView(arena: arena, offset: offset)))
            if got != want {
                return "\(got), want \(want)"
            }
        }
        if let after = c["arena"] {
            // Decoding after other values gives exactly these bytes.
            let arena = c["arenaBefore"].map { Arena($0.hex) } ?? Arena()
            guard try decode(type, input, arena) == .value(UInt32(c["root"]!.number!)), bytes(arena) == after.hex else {
                return "another arena"
            }
        }
        if error == nil, c["encodeAs"] == nil {
            let arena = Arena()
            guard case .value(let offset) = try decode(type, Array(want.utf8), arena),
                try encode(Value(type: type, view: RawView(arena: arena, offset: offset))) == want
            else {
                return "the output decodes to another value"
            }
        }
        // No proper prefix of a container or a string is a value.
        let end = input.lastIndex { !" \t\r\n".utf8.contains($0) } ?? 0
        if input.count < 1 << 10, let first = input.first, "[{\"".utf8.contains(first), error?.hasPrefix("syntax") != true {
            for i in 0..<end {
                if case .value = try decode(type, Array(input[..<i]), arena) {
                    return "a prefix of \(i) bytes decodes"
                }
            }
        }
        return nil
    }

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
                let want = #expect(throws: JSONError.self) { try Value(json: text.span, as: type, in: Arena()) }
                let got = #expect(throws: JSONError.self) { try Value(reading: source, as: type, in: Arena(), work: work) }
                #expect(got?.code == want?.code && got?.offset == want?.offset, "\(name) \(pad)")
            }
        }
    }

    /// The max of the work arena bounds what a decode keeps of a text that does not end.
    @Test func arenasBoundSources() throws {
        let type = try build(#"{"$schema":"laze:schema","$package":"example:x","s":"string"}"#).type(named: "s")!
        var given = 0
        let error = #expect(throws: JSONError.self) {
            try Value(reading: { span in
                span[0] = UInt8(ascii: given == 0 ? "\"" : "a")
                given += 1
                return given < 1 << 20 ? 1 : 0
            }, as: type, in: Arena(), work: Arena(max: 1 << 16))
        }
        #expect(error?.code == "too_large" && given <= 1 << 16)
    }

    @Test(arguments: try files("json").filter { $0 != "schema.json" })
    func suite(file: String) throws {
        let suite = try read("json/" + file)
        let text = { (path: String) in
            String(decoding: try Data(contentsOf: conformance.appending(path: "json/" + path)), as: UTF8.self)
        }
        let linked = try build(text(suite["schema"]!.string!), suite["imports"]?.strings.mapValues { try text($0) } ?? [:])
        let cases = suite["cases"]!.array
        var failures: [String] = []
        for (i, c) in cases.enumerated() {
            if let failure = try run(c, linked) {
                failures.append("case \(i) \(c["type"]!.string!): \(failure.prefix(300))")
            }
        }
        report(failures, of: cases.count)
    }
}
