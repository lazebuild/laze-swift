import CLaze

/// A byte buffer that holds values, read and written in place.
///
/// A value is written in two steps. First allocate what a field points to: a value, a string, a list,
/// or a list or map that a builder finishes. Then set the field to it. Only allocating can fail, with
/// ``TooLargeError`` when the arena has no room, and a failed allocation takes no bytes.
///
/// ```swift
/// let arena = Arena()
/// let book = try Book(in: arena)
/// book.title = try ArenaString("Dune", in: arena)
/// book.price = 9
/// ```
///
/// Two fields may be set to one handle, and then share what it points to. A field set to a handle of
/// another arena traps. Sharing is for values in memory: ``Value/validate(work:)`` fails a value that
/// shares with `overlap`, and a copy gives each field bytes of its own.
///
/// An arena is for one task at a time. A server keeps one for each task, and clears it between
/// requests to reuse its buffer.
///
/// A call that reads an arena keeps it from changing: a closure that the call runs, such as a ``Sink``, can't
/// allocate in the arena or set a field in it, which traps. The arguments that a call lends to host code can't
/// change either.
@safe
public final class Arena {
    /// The size of the region at the start of every arena that never holds a value, so that offset 0
    /// means null.
    public static let reserved: UInt32 = 8

    /// C's arena, or `nil` if the bytes are lent.
    private var raw: OpaquePointer?
    private let isOwned: Bool
    /// Where the bytes are, until the arena grows.
    @usableFromInline private(set) var base: UnsafeMutableRawPointer
    /// The number of bytes from the start of the arena to the end of its values.
    public private(set) var count: UInt32
    /// How many calls hold the bytes where they are. It is 1 for as long as the bytes are lent.
    @usableFromInline private(set) var holds: UInt32 = 0
    /// The ``count`` of the values that a call in progress protects, or 0.
    private var kept: UInt32 = 0

    private let max: UInt32
    /// The arena that a builder stages elements for in this one.
    @usableFromInline unowned let target: Arena?
    /// Those that no builder uses.
    private var stages: [Arena] = []
    /// Where a value of this arena that is copied into it goes first.
    private(set) lazy var work = Arena(max: max)

    /// Makes an empty arena that holds at most `max` bytes.
    ///
    /// The limit bounds what an untrusted sender can make a decode allocate. It does not bound the time, because a
    /// message can repeat a member. The time grows at most with the length of the message times the number of fields
    /// of the widest record.
    ///
    /// - Precondition: `max` is at least ``reserved``.
    public convenience init(max: UInt32 = .max) {
        self.init(max: max, target: nil)
    }

    /// Makes an arena whose values are `bytes`, with offsets from their start.
    ///
    /// Validate a value of bytes that you do not trust before you read it.
    ///
    /// - Precondition: `bytes` has at most `max` bytes.
    public convenience init(_ bytes: [UInt8], max: UInt32 = .max) {
        self.init(max: max)
        bytes.withUnsafeBytes { unsafe fill($0) }
    }

    private init(max: UInt32, target: Arena?) {
        precondition(max >= Arena.reserved, "laze: an arena of fewer than \(Arena.reserved) bytes")
        let raw = unsafe laze_arena_new(max)!
        unsafe self.raw = raw
        unsafe base = UnsafeMutableRawPointer(laze_arena_data(raw))
        count = Arena.reserved
        isOwned = true
        self.max = max
        self.target = target
    }

    /// Makes an arena of nothing, for ``lend(_:)`` and ``wrap(_:)``.
    init(lent bytes: laze_bytes) {
        unsafe raw = nil
        isOwned = false
        max = .max
        target = nil
        unsafe base = UnsafeMutableRawPointer(bitPattern: 1)!
        count = 0
        unsafe lend(bytes)
    }

    deinit {
        if isOwned {
            unsafe laze_arena_free(raw)
        }
    }

    /// Makes `bytes` those of this arena, which is empty.
    private func fill(_ bytes: UnsafeRawBufferPointer) {
        let rest = Swift.max(bytes.count, Int(Arena.reserved)) - Int(Arena.reserved)
        do {
            _ = try allocate(size: UInt32(rest), alignment: 1)
        } catch {
            preconditionFailure("laze: more bytes than an arena holds")
        }
        unsafe UnsafeMutableRawBufferPointer(start: base, count: bytes.count).copyMemory(from: bytes)
        count = UInt32(bytes.count)
    }

    /// Makes this an arena of bytes that C lends, to read only.
    func lend(_ bytes: laze_bytes) {
        unsafe raw = nil
        holds = 1
        if let start = unsafe bytes.ptr {
            unsafe base = UnsafeMutableRawPointer(mutating: start)
        }
        count = UInt32(unsafe bytes.len)
    }

    /// Makes this C's arena `raw`, for the call that lends it.
    func wrap(_ raw: OpaquePointer) {
        unsafe self.raw = raw
        holds = 0
        refresh()
    }

    /// Reads where the bytes are, after a change that C made.
    private func refresh() {
        unsafe base = UnsafeMutableRawPointer(laze_arena_data(raw))
        count = UInt32(unsafe laze_arena_bytes(raw).len)
    }

    /// C's arena, to change. It traps if a call holds the bytes.
    private var changing: OpaquePointer {
        precondition(holds == 0, "laze: a change of an arena that a call uses")
        return unsafe raw!
    }

    /// Calls `body` with the bytes as C reads them, which stay where they are.
    func reading<R, E>(_ body: (laze_bytes) throws(E) -> R) throws(E) -> R {
        hold()
        defer { release() }
        return unsafe try body(bytes)
    }

    /// The bytes as C reads them, valid between ``hold()`` and ``release()``.
    var bytes: laze_bytes {
        // What an element of a builder points to is in the arena, not beside the element.
        precondition(!isStage, "laze: an element of a builder that is not finished")
        return unsafe laze_bytes(ptr: base.assumingMemoryBound(to: UInt8.self), len: Int(count))
    }

    /// Keeps the bytes where they are. Lent ones never move, and threads may share them.
    func hold() {
        if unsafe raw != nil { holds += 1 }
    }

    func release() {
        if unsafe raw != nil { holds -= 1 }
    }

    /// Calls `body` with C's arena, which it changes. The arena has no bytes to read until it returns.
    func writing<R, E>(_ body: (OpaquePointer) throws(E) -> R) throws(E) -> R {
        let raw = unsafe changing
        holds += 1
        count = 0
        defer {
            holds -= 1
            refresh()
        }
        return unsafe try body(raw)
    }

    /// Calls `body` with the arena's bytes, from offset 0 to ``count``.
    ///
    /// The bytes are valid only in `body`, which must not write to the arena.
    public func withBytes<R, E>(_ body: (Span<UInt8>) throws(E) -> R) throws(E) -> R {
        try withBytes(0, count, body)
    }

    /// Calls `body` with the `size` bytes at `offset`.
    func withBytes<R, E>(_ offset: UInt32, _ size: UInt32, _ body: (Span<UInt8>) throws(E) -> R) throws(E) -> R {
        hold()
        defer { release() }
        let bytes = unsafe UnsafeBufferPointer(
            start: pointer(offset, size).assumingMemoryBound(to: UInt8.self), count: Int(size))
        return unsafe try body(bytes.span)
    }

    /// Protects the values below `count` from ``clear()`` and ``truncate(to:)``, or none if it is 0. It returns
    /// the count that it replaces.
    func keep(_ count: UInt32) -> UInt32 {
        defer { kept = count }
        return kept
    }

    /// Drops every value, and keeps the buffer. Views and handles of the arena are then stale.
    ///
    /// - Precondition: The arena is not the ``Call/out`` of a call in progress.
    public func clear() {
        precondition(kept == 0, "laze: a clear of the arena that a call appends to")
        unsafe laze_arena_clear(changing)
        refresh()
    }

    /// Drops the values from offset `count` on, where `count` is an earlier ``count`` of the arena.
    ///
    /// - Precondition: `count` is at most the arena's ``count``. In the ``Call/out`` of a call in progress, it is
    ///   at least the arena's count at the start of the call.
    public func truncate(to count: UInt32) {
        precondition(count >= kept, "laze: a truncation below the values that a call keeps")
        unsafe laze_arena_truncate(changing, Swift.max(count, Arena.reserved))
        refresh()
    }

    /// The `size` bytes at `offset`, until the arena grows. It traps if they are not all in the arena.
    @inlinable
    func pointer(_ offset: UInt32, _ size: UInt32) -> UnsafeRawPointer {
        precondition(UInt64(offset) + UInt64(size) <= UInt64(count), "laze: out of the bounds of an arena")
        return unsafe UnsafeRawPointer(base) + Int(offset)
    }

    /// The same bytes, to write to. It traps if a call holds them.
    @inlinable
    func mutablePointer(_ offset: UInt32, _ size: UInt32) -> UnsafeMutableRawPointer {
        precondition(holds == 0, "laze: a change of an arena that a call uses")
        return unsafe UnsafeMutableRawPointer(mutating: pointer(offset, size))
    }

    /// Allocates `size` zero bytes at a multiple of `alignment`, a power of two.
    @usableFromInline
    func allocate(size: UInt32, alignment: UInt32) throws(TooLargeError) -> UInt32 {
        var at: UInt32 = 0
        guard unsafe laze_arena_alloc(changing, size, alignment, &at) else {
            throw TooLargeError()
        }
        refresh()
        return at
    }

    /// Allocates `count` zero elements, and returns where they are. No elements take no bytes, and are
    /// at their alignment.
    @usableFromInline
    func allocate(count: Int, size: UInt32, alignment: UInt32) throws(TooLargeError) -> UInt32 {
        if count == 0 {
            return alignment
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: Int(size))
        guard !overflow, bytes <= maxListBytes else {
            throw TooLargeError()
        }
        return try allocate(size: UInt32(bytes), alignment: alignment)
    }

    /// Allocates a copy of `bytes`.
    func allocate(copying bytes: Span<UInt8>) throws(TooLargeError) -> UInt32 {
        let at = try allocate(count: bytes.count, size: 1, alignment: 1)
        bytes.withUnsafeBytes { from in
            unsafe UnsafeMutableRawBufferPointer(start: base + Int(at), count: from.count).copyMemory(from: from)
        }
        return at
    }

    /// Copies `size` bytes at `offset` of `source`, which may be this arena, to `to`.
    func copy(_ source: Arena, _ offset: UInt32, _ size: UInt32, to: UInt32) {
        unsafe mutablePointer(to, size).copyMemory(from: source.pointer(offset, size), byteCount: Int(size))
    }

    // MARK: Builders

    /// The arena that a handle in this one is of, which is another for one that a builder stages elements in.
    @inlinable
    var home: Arena { target ?? self }
    @inlinable
    var isStage: Bool { target != nil }

    /// An empty arena for a builder to stage elements in.
    @usableFromInline
    func takeStage() -> Arena {
        stages.popLast() ?? Arena(max: max, target: self)
    }

    @usableFromInline
    func giveStage(_ stage: Arena) {
        stage.clear()
        stages.append(stage)
    }
}

/// The error of an allocation with no room in its arena, or of a string or list of 2^28 bytes or more.
public struct TooLargeError: Error, Equatable {
    @inlinable public init() {}
}

/// The most bytes of a list or a string.
private let maxListBytes = 1 << 28 - 1

extension [UInt8] {
    /// Adds the bytes of a span, such as those that a ``Sink`` takes.
    public mutating func append(copying bytes: Span<UInt8>) {
        // Even an append of nothing writes a count, which for an empty array is storage that all threads share.
        guard !bytes.isEmpty else { return }
        append(addingCapacity: bytes.count) { out in
            for i in bytes.indices {
                out.append(bytes[i])
            }
        }
    }
}
