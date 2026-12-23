/// A string in an arena, as UTF-8 bytes read in place: the handle that a string field is set to.
///
/// Comparing an `ArenaString` with a string compares their UTF-8 bytes. `String(text)` copies it out.
public struct ArenaString: Assignable {
    public let arena: Arena
    /// Where the string's bytes start in the arena.
    public let offset: UInt32
    let length: UInt32

    init(arena: Arena, offset: UInt32, length: UInt32) {
        self.arena = arena
        self.offset = offset
        self.length = length
    }

    /// Allocates a copy of `string`.
    public init(_ string: String, in arena: Arena) throws(TooLargeError) {
        try self.init(utf8: string.utf8Span.span, in: arena)
    }

    /// Allocates a copy of `text`, which may be in another arena.
    public init(copying text: ArenaString, in arena: Arena) throws(TooLargeError) {
        let offset = try arena.allocate(count: text.count, size: 1, alignment: 1)
        if text.length > 0 {
            arena.copy(text.arena, text.offset, text.length, to: offset)
        }
        self.init(arena: arena, offset: offset, length: text.length)
    }

    /// Allocates a copy of valid UTF-8 bytes.
    init(utf8: Span<UInt8>, in arena: Arena) throws(TooLargeError) {
        self.init(arena: arena, offset: try arena.allocate(copying: utf8), length: UInt32(utf8.count))
    }

    /// The number of UTF-8 bytes.
    public var count: Int { Int(length) }

    public var isEmpty: Bool { length == 0 }

    /// Calls `body` with the string's UTF-8 bytes, which are valid only in `body`. It must not write to
    /// the arena.
    public func withBytes<R, E>(_ body: (Span<UInt8>) throws(E) -> R) throws(E) -> R {
        try arena.withBytes(offset, length, body)
    }

    public static var _size: UInt32 { 8 }
    public static var _alignment: UInt32 { 4 }

    public init(_ view: RawView) {
        self.init(arena: view.arena, offset: view.load(0), length: view.load(4))
    }

    public func _write(to view: RawView) {
        view.point(to: RawView(arena: arena, offset: offset))
        view.store(length, at: 4)
    }
}

extension ArenaString: Comparable {
    public static func == (a: ArenaString, b: ArenaString) -> Bool {
        a.length == b.length && a.compare(b) == 0
    }

    /// Orders strings by their UTF-8 bytes, a prefix first.
    public static func < (a: ArenaString, b: ArenaString) -> Bool {
        a.compare(b) < 0
    }

    public static func == (a: ArenaString, b: String) -> Bool {
        a.compare(b) == 0
    }

    public static func != (a: ArenaString, b: String) -> Bool {
        !(a == b)
    }

    func compare(_ b: ArenaString) -> Int {
        withBytes { a in b.withBytes { b in a.compare(b) } }
    }

    func compare(_ b: String) -> Int {
        withBytes { a in a.compare(b.utf8Span.span) }
    }
}

extension Span<UInt8> {
    /// Orders bytes, a prefix first: below 0, 0 or above 0.
    func compare(_ b: Span<UInt8>) -> Int {
        let (x, y) = (bytes, b.bytes)
        let shared = Swift.min(count, b.count)
        var i = 0
        while i + 8 <= shared {
            let (p, q) = (
                UInt64(bigEndian: x.load(fromByteOffset: i, as: UInt64.self)),
                UInt64(bigEndian: y.load(fromByteOffset: i, as: UInt64.self))
            )
            if p != q {
                return p < q ? -1 : 1
            }
            i += 8
        }
        while i < shared {
            if self[i] != b[i] {
                return self[i] < b[i] ? -1 : 1
            }
            i += 1
        }
        return count - b.count
    }
}

extension ArenaString: CustomStringConvertible {
    public var description: String { String(self) }
}

extension String {
    /// A copy of `text`.
    public init(_ text: ArenaString) {
        self = text.withBytes { String($0) }
    }

    /// A copy of valid UTF-8 bytes.
    init(_ utf8: Span<UInt8>) {
        self.init(copying: try! UTF8Span(validating: utf8))
    }
}

/// Text of a trusted type, which `laze gen` writes for each trusted type of a schema.
///
/// Only code that vouches for the text makes one, by `init(trusting:)`. Search for that name to audit
/// an application.
public protocol Trusted: Assignable {
    var text: ArenaString { get }

    /// Takes `text` as it is. The caller vouches that it is what the type says.
    init(trusting text: ArenaString)
}

extension Trusted {
    public static var _size: UInt32 { 8 }
    public static var _alignment: UInt32 { 4 }
    public init(_ view: RawView) { self.init(trusting: ArenaString(view)) }
    public func _write(to view: RawView) { text._write(to: view) }
}
