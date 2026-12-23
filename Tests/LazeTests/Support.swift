import Foundation
import Laze
import Testing

/// The conformance suites of the release of laze in `.laze`.
let conformance = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../.laze/conformance").standardized

/// The names of the `.json` files in a directory of the conformance suites.
func files(_ directory: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: conformance.appending(path: directory).path)
        .filter { $0.hasSuffix(".json") }.sorted()
}

func read(_ path: String) throws -> JSON {
    try JSON(Array(Data(contentsOf: conformance.appending(path: path))))
}

/// JSON text, parsed, where each value keeps its own text. A case holds values that must reach laze as they are
/// written.
struct JSON: Sendable {
    enum Kind: Sendable {
        case object([(key: String, value: JSON)])
        case array([JSON])
        case string(String)
        case other
    }

    let kind: Kind
    let text: ArraySlice<UInt8>

    init(_ text: [UInt8]) throws {
        var at = 0
        self = try JSON(text, &at)
    }

    private init(_ text: [UInt8], _ at: inout Int) throws {
        func skip(_ also: UInt8? = nil) {
            while at < text.count, [0x20, 0x0a, 0x0d, 0x09].contains(text[at]) || text[at] == also {
                at += 1
            }
        }
        skip()
        let start = at
        switch text[at] {
        case UInt8(ascii: "{"):
            var members: [(String, JSON)] = []
            at += 1
            skip()
            while text[at] != UInt8(ascii: "}") {
                let key = try JSON(text, &at).string!
                skip(UInt8(ascii: ":"))
                members.append((key, try JSON(text, &at)))
                skip(UInt8(ascii: ","))
            }
            at += 1
            kind = .object(members)
        case UInt8(ascii: "["):
            var items: [JSON] = []
            at += 1
            skip()
            while text[at] != UInt8(ascii: "]") {
                items.append(try JSON(text, &at))
                skip(UInt8(ascii: ","))
            }
            at += 1
            kind = .array(items)
        case UInt8(ascii: "\""):
            at += 1
            while text[at] != UInt8(ascii: "\"") {
                at += text[at] == UInt8(ascii: "\\") ? 2 : 1
            }
            at += 1
            kind = .string(try JSONDecoder().decode(String.self, from: Data(text[start..<at])))
        default:
            while at < text.count, !",]} \n\r\t".utf8.contains(text[at]) {
                at += 1
            }
            kind = .other
        }
        self.text = text[start..<at]
    }

    subscript(key: String) -> JSON? { members.first { $0.key == key }?.value }

    var members: [(key: String, value: JSON)] {
        if case .object(let members) = kind { members } else { [] }
    }
    var array: [JSON] {
        if case .array(let items) = kind { items } else { [] }
    }
    var string: String? {
        if case .string(let string) = kind { string } else { nil }
    }
    var number: UInt64? { UInt64(String(decoding: text, as: UTF8.self)) }
    var source: String { String(decoding: text, as: UTF8.self) }
    var bytes: [UInt8] { Array(text) }
    var hex: [UInt8] { unhex(string!) }
    var strings: [String: String] { Dictionary(uniqueKeysWithValues: members.map { ($0.key, $0.value.string!) }) }
}

/// The bytes of a hex string.
func unhex(_ s: String) -> [UInt8] {
    let digits = Array(s.utf8)
    func value(_ c: UInt8) -> UInt8 { c < 0x3a ? c - 0x30 : c - 0x57 }
    return stride(from: 0, to: digits.count, by: 2).map { value(digits[$0]) << 4 | value(digits[$0 + 1]) }
}

/// Builds the document `root` as a host does: it loads the document of each name that a document uses and none
/// holds. One that `documents` lacks, or that does not decode, is left out, so the build fails `load`.
func build(_ root: String, _ documents: [String: String] = [:]) throws -> Linked {
    let root = try SchemaDocument(json: Array(root.utf8).span)
    var all = [root]
    var held: Set = [root.package]
    var i = 0
    while i < all.count {
        for name in all[i].uses where held.insert(name).inserted {
            if let text = documents[name], let document = try? SchemaDocument(json: Array(text.utf8).span) {
                held.insert(document.package)
                all.append(document)
            }
        }
        i += 1
    }
    return try build(root, with: Array(all.dropFirst()))
}

/// The bytes of an arena.
func bytes(_ arena: Arena) -> [UInt8] {
    arena.withBytes { span in span.indices.map { span[$0] } }
}

/// The view at `offset` of an arena of `bytes`.
func view(_ bytes: [UInt8], _ offset: UInt32) -> RawView { RawView(arena: Arena(bytes), offset: offset) }

/// Records one issue for all the cases of a suite that fail.
func report(_ failures: [String], of count: Int, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(count > 0, sourceLocation: sourceLocation)
    if !failures.isEmpty {
        Issue.record(
            "\(failures.count) of \(count) cases fail:\n\(failures.prefix(30).joined(separator: "\n"))",
            sourceLocation: sourceLocation)
    }
}

/// What a check found and spent, as the suites write it.
struct Checked: Equatable {
    var violations: [String] = []
    var error: String?
    var spent: Spent

    init(_ rules: Rules, _ value: Value, work: Arena) throws {
        var found: [String] = []
        do {
            spent = try rules.check(value, work: work) { found.append("\($0.path) \($0.rule) \($0.message)") }
        } catch CheckError.limit(let limit, let path, let spent) {
            error = "\(limit.rawValue) \(path)"
            self.spent = spent
        }
        violations = found
    }

    init(_ json: JSON) {
        violations = json["violations"]!.array.map { "\($0["path"]!.string!) \($0["rule"]!.string!) \($0["message"]!.string!)" }
        error = json["error"].map { "\($0["code"]!.string!) \($0["path"]!.string!)" }
        spent = Spent(steps: json["steps"]!.number!, bytes: json["bytes"]!.number!)
    }
}
