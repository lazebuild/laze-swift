import CLaze

/// A value of a type known at run time: its type, and where it is.
///
/// ``Rules`` and the methods here take one, so they serve a schema built at run time as they serve
/// generated code.
public struct Value {
    public let type: LinkedType
    public let view: RawView

    public init(type: LinkedType, view: RawView) {
        self.type = type
        self.view = view
    }

    /// The value that a view of generated code reads.
    public init<T: Typed>(_ value: T) {
        self.init(type: T._type, view: value._view)
    }

    private var schemas: OpaquePointer { unsafe type.linked.schemas.raw }
}

// MARK: Bytes

extension Value {
    /// Checks that the bytes are a value of the type (laze `spec/layout.md` Validation), and returns how
    /// many bytes the value and all that it points to take.
    ///
    /// Validate a value of bytes that you do not trust before you read it. `work` is another arena, which
    /// the validation works in.
    @discardableResult
    public func validate(work: Arena) throws(ValidationError) -> UInt64 {
        var size: UInt32 = 0
        var error = unsafe laze_error()
        let ok = unsafe view.memory.reading { bytes in
            unsafe work.writing { work in unsafe laze_validate(schemas, type.raw, bytes, view.offset, work, &size, &error) }
        }
        guard ok else {
            let failure = unsafe Failure(&error)
            throw ValidationError(code: failure.code, offset: failure.offset)
        }
        return UInt64(size)
    }

    /// Copies the value, which is valid, into `arena`, which may be its own, and returns the copy.
    ///
    /// Each string, list and box gets bytes of its own, so the copy shares nothing. A copy into an empty
    /// arena is the value's canonical bytes (laze `spec/layout.md` Canonical bytes). A copy that does not
    /// fit leaves `arena` as it was.
    public func copy(to arena: Arena) throws(TooLargeError) -> Value {
        if arena === view.memory {
            // C can't read an arena that it writes to.
            arena.work.clear()
            return try copy(to: arena.work).copy(to: arena)
        }
        let count = max(arena.count, Arena.reserved)
        var offset: UInt32 = 0
        var error = unsafe laze_error()
        let ok = unsafe view.memory.reading { bytes in
            unsafe arena.writing { arena in unsafe laze_copy(schemas, type.raw, bytes, view.offset, arena, &offset, &error) }
        }
        guard ok else {
            unsafe laze_error_free(&error)
            arena.truncate(to: count)
            throw TooLargeError()
        }
        return Value(type: type, view: RawView(arena: arena, offset: offset))
    }

    /// Copies the value, which is valid, over the value of its type at `view`, whose arena may be its own.
    /// A copy that does not fit leaves both as they were.
    public func copy(over view: RawView) throws(TooLargeError) {
        let copy = try copy(to: view.arena).view
        view.memory.copy(copy.memory, copy.offset, type.size, to: view.offset)
    }
}

/// Why bytes are not a value of a type.
public struct ValidationError: Error, Equatable, CustomStringConvertible {
    /// The specification's code, such as `out_of_bounds` (laze `spec/layout.md` Validation), or
    /// `too_large` if the work arena has no room.
    public let code: String
    /// The offset in the arena of the bytes at fault.
    public let offset: UInt32

    public var description: String { "\(code) at offset \(offset)" }
}

// MARK: JSON

/// JSON text that is no value of its type, or a value that JSON can't hold (laze `spec/json.md`).
public struct JSONError: Error, Equatable {
    /// The specification's code, such as `wrong_type`.
    public let code: String
    /// The offset in the text of the value at fault.
    public let offset: UInt32
    /// The RFC 6901 pointer of the value at fault. It is empty for text that a ``Source`` gave, which is
    /// not kept.
    public let pointer: String

    init(_ failure: Failure) {
        (code, offset, pointer) = (failure.code, failure.offset, failure.pointer)
    }
}

extension JSONError: CustomStringConvertible {
    public var description: String { "\(code) at \"\(pointer)\" (offset \(offset))" }
}

extension Value {
    /// Decodes JSON text as a value of `type` in `arena`. A failure leaves `arena` as it was.
    ///
    /// The value is valid, so it needs no validation.
    public init(json: Span<UInt8>, as type: LinkedType, in arena: Arena) throws(JSONError) {
        var offset: UInt32 = 0
        var error = unsafe laze_error()
        let ok = json.withUnsafeBufferPointer { text in
            let text = unsafe laze_bytes(ptr: text.baseAddress, len: text.count)
            return unsafe arena.writing { unsafe laze_decode(type.linked.schemas.raw, type.raw, text, $0, &offset, &error) }
        }
        guard ok else {
            throw JSONError(unsafe Failure(&error))
        }
        self.init(type: type, view: RawView(arena: arena, offset: offset))
    }

    /// Decodes the JSON text that `source` gives up to its end, as ``init(json:as:in:)`` decodes the same
    /// text in memory. An error that `source` throws is thrown as it is.
    ///
    /// It reads the text through a window in `work`, another arena, of 16 KiB at first. The window keeps only what
    /// it reads again: a string or a number, or the object of a tagged variant while it looks for the tag. So
    /// the maxes of `arena` and `work` bound the call, whatever `source` gives. A window that `work` has no room
    /// for fails with `too_large`.
    public init(reading source: Source, as type: LinkedType, in arena: Arena, work: Arena) throws {
        var offset: UInt32 = 0
        var error = unsafe laze_error()
        try withoutActuallyEscaping(source) { source in
            let port = Port(.source(source))
            let ok = unsafe arena.writing { arena in
                unsafe work.writing { work in
                    unsafe laze_decode_from(
                        type.linked.schemas.raw, type.raw, readPort, port.context, work, arena, &offset, &error)
                }
            }
            if !ok {
                let failure = unsafe Failure(&error)
                throw port.failure ?? JSONError(failure)
            }
        }
        self.init(type: type, view: RawView(arena: arena, offset: offset))
    }

    /// The value as compact JSON text, made with `work`, another arena, as its working memory. Bytes that are
    /// no value of the type fail with the code of a ``ValidationError``.
    public func json(work: Arena) throws(JSONError) -> [UInt8] {
        var text = unsafe laze_bytes()
        var error = unsafe laze_error()
        let ok = unsafe view.memory.reading { bytes in
            unsafe work.writing { work in unsafe laze_encode(schemas, type.raw, bytes, view.offset, work, &text, &error) }
        }
        guard ok else {
            throw JSONError(unsafe Failure(&error))
        }
        defer { unsafe laze_free(text) }
        return unsafe Array(UnsafeBufferPointer(start: text.ptr, count: text.len))
    }

    /// Writes the value to `sink` in pieces, as ``json(work:)`` gives it. On a failure, what it wrote is the
    /// start of the text. An error that `sink` throws is thrown as it is. `sink` can't use `work`, which traps.
    public func json(to sink: Sink, work: Arena) throws {
        try withoutActuallyEscaping(sink) { sink in
            var error = unsafe laze_error()
            let port = Port(.sink(sink))
            let ok = unsafe view.memory.reading { bytes in
                unsafe work.writing { work in
                    unsafe laze_encode_to(schemas, type.raw, bytes, view.offset, work, writePort, port.context, &error)
                }
            }
            if !ok {
                let failure = unsafe Failure(&error)
                throw port.failure ?? JSONError(failure)
            }
        }
    }
}
