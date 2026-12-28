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
        let count = arena.count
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

// MARK: JSON and CBOR

/// JSON or CBOR that is no value of its type, or a value that the format can't hold (laze `spec/json.md` and
/// `spec/cbor.md`, Errors).
public struct CodecError: Error, Equatable {
    /// The specification's code, such as `wrong_type`.
    public let code: String
    /// The offset of the fault in the JSON or CBOR, or in the arena of a value that is not valid.
    public let offset: UInt32
    /// The RFC 6901 pointer of the value at fault. It is empty for input that a ``Source`` gave, which is
    /// not kept.
    public let pointer: String

    init(_ failure: Failure) {
        (code, offset, pointer) = (failure.code, failure.offset, failure.pointer)
    }
}

extension CodecError: CustomStringConvertible {
    public var description: String { "\(code) at \"\(pointer)\" (offset \(offset))" }
}

extension Value {
    /// Decodes JSON text as a value of `type` in `arena`. A failure leaves `arena` as it was.
    ///
    /// The value is valid, so it needs no validation.
    public init(json text: Span<UInt8>, as type: LinkedType, in arena: Arena) throws(CodecError) {
        unsafe try self.init(text, as: type, in: arena, laze_decode)
    }

    /// Decodes the JSON text that `source` gives up to its end, as ``init(json:as:in:)`` decodes the same
    /// text in memory. An error that `source` throws is thrown as it is.
    ///
    /// It reads the text through a window in `work`, another arena, of 16 KiB at first. The window keeps only what
    /// it reads again: a string or a number, or the object of a tagged variant while it looks for the tag. So
    /// the maxes of `arena` and `work` bound the memory of the call, whatever `source` gives. A window that `work`
    /// has no room for fails with `too_large`.
    public init(json source: Source, as type: LinkedType, in arena: Arena, work: Arena) throws {
        unsafe try self.init(source, as: type, in: arena, work: work, laze_decode_from)
    }

    /// The value as compact JSON text, made with `work`, another arena, as its working memory. Bytes that are
    /// no value of the type fail with the code of a ``ValidationError``.
    public func json(work: Arena) throws(CodecError) -> [UInt8] {
        unsafe try encode(work: work) { unsafe laze_encode(schemas, type.raw, $0, view.offset, $1, $2, $3) }
    }

    /// Writes the value to `sink` in pieces, as ``json(work:)`` gives it. On a failure, what it wrote is the
    /// start of the text. An error that `sink` throws is thrown as it is. `sink` can't use `work`, which traps.
    public func json(to sink: Sink, work: Arena) throws {
        unsafe try encode(to: sink, work: work) {
            unsafe laze_encode_to(schemas, type.raw, $0, view.offset, $1, writePort, $2, $3)
        }
    }
}

/// How CBOR holds a value (laze `spec/cbor.md` Forms). A message shows its form, so only an encoder needs one.
public enum CBORForm: Sendable {
    /// A record is a map with the name of each field, and a case is its name. Choose it when the reader may
    /// not have the schema.
    case map
    /// A record is an array of its fields in order, and a case is its index. Choose it when both sides have the
    /// schema. It is smaller than ``map``, and faster to write and to read.
    case array
}

/// How an encoder writes CBOR.
public struct CBOREncodeOptions: Sendable {
    /// The form of the message.
    public var form: CBORForm

    public init(form: CBORForm = .map) {
        self.form = form
    }

    fileprivate var raw: laze_cbor_encode_options {
        laze_cbor_encode_options(form: UInt32(form == .map ? LAZE_CBOR_MAP : LAZE_CBOR_ARRAY))
    }
}

extension Value {
    /// Decodes a CBOR message, in either form, as a value of `type` in `arena`. A failure leaves `arena` as it
    /// was.
    ///
    /// The value is valid, so it needs no validation.
    public init(cbor message: Span<UInt8>, as type: LinkedType, in arena: Arena) throws(CodecError) {
        unsafe try self.init(message, as: type, in: arena, laze_cbor_decode)
    }

    /// Decodes the CBOR message that `source` gives up to its end, as ``init(cbor:as:in:)`` decodes the same
    /// message in memory. An error that `source` throws is thrown as it is.
    ///
    /// It reads the message through a window in `work`, another arena, of 16 KiB at first. The window grows only
    /// for a longer key or text of a `char`, or for the map of a tagged variant while it looks for the tag. So the
    /// maxes of `arena` and `work` bound the memory of the call, whatever `source` gives. A window that `work` has
    /// no room for fails with `too_large`.
    public init(cbor source: Source, as type: LinkedType, in arena: Arena, work: Arena) throws {
        unsafe try self.init(source, as: type, in: arena, work: work, laze_cbor_decode_from)
    }

    /// The value as a CBOR message, made with `work`, another arena, as its working memory. Bytes that are no
    /// value of the type fail with the code of a ``ValidationError``.
    public func cbor(options: CBOREncodeOptions = CBOREncodeOptions(), work: Arena) throws(CodecError) -> [UInt8] {
        var options = options.raw
        return unsafe try encode(work: work) {
            unsafe laze_cbor_encode(schemas, type.raw, $0, view.offset, &options, $1, $2, $3)
        }
    }

    /// Writes the value to `sink` in pieces, as ``cbor(options:work:)`` gives it. On a failure, what it wrote is
    /// the start of the message. An error that `sink` throws is thrown as it is. `sink` can't use `work`, which
    /// traps.
    public func cbor(to sink: Sink, options: CBOREncodeOptions = CBOREncodeOptions(), work: Arena) throws {
        var options = options.raw
        unsafe try encode(to: sink, work: work) {
            unsafe laze_cbor_encode_to(schemas, type.raw, $0, view.offset, &options, $1, writePort, $2, $3)
        }
    }
}

extension Value {
    /// Decodes `input` with `decode`, a func of C.
    private init(
        _ input: Span<UInt8>, as type: LinkedType, in arena: Arena,
        _ decode: (
            OpaquePointer?, laze_type_ref, laze_bytes, OpaquePointer?, UnsafeMutablePointer<UInt32>?,
            UnsafeMutablePointer<laze_error>?
        ) -> Bool
    ) throws(CodecError) {
        var offset: UInt32 = 0
        var error = unsafe laze_error()
        let ok = input.withUnsafeBufferPointer { input in
            let input = unsafe laze_bytes(ptr: input.baseAddress, len: input.count)
            return unsafe arena.writing { unsafe decode(type.linked.schemas.raw, type.raw, input, $0, &offset, &error) }
        }
        guard ok else {
            throw CodecError(unsafe Failure(&error))
        }
        self.init(type: type, view: RawView(arena: arena, offset: offset))
    }

    /// Decodes what `source` gives with `decode`, a func of C.
    private init(
        _ source: Source, as type: LinkedType, in arena: Arena, work: Arena,
        _ decode: (
            OpaquePointer?, laze_type_ref, laze_read?, UnsafeMutableRawPointer?, OpaquePointer?, OpaquePointer?,
            UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<laze_error>?
        ) -> Bool
    ) throws {
        var offset: UInt32 = 0
        var error = unsafe laze_error()
        try withoutActuallyEscaping(source) { source in
            let port = Port(.source(source))
            let ok = unsafe arena.writing { arena in
                unsafe work.writing { work in
                    unsafe decode(type.linked.schemas.raw, type.raw, readPort, port.context, work, arena, &offset, &error)
                }
            }
            if !ok {
                let failure = unsafe Failure(&error)
                throw port.failure ?? CodecError(failure)
            }
        }
        self.init(type: type, view: RawView(arena: arena, offset: offset))
    }

    /// The bytes that `encode` makes of the value. It takes the arena's bytes and C's work arena.
    private func encode(
        work: Arena,
        _ encode: (laze_bytes, OpaquePointer, UnsafeMutablePointer<laze_bytes>, UnsafeMutablePointer<laze_error>) -> Bool
    ) throws(CodecError) -> [UInt8] {
        var output = unsafe laze_bytes()
        var error = unsafe laze_error()
        let ok = unsafe view.memory.reading { memory in
            unsafe work.writing { work in unsafe encode(memory, work, &output, &error) }
        }
        guard ok else {
            throw CodecError(unsafe Failure(&error))
        }
        defer { unsafe laze_free(output) }
        return unsafe Array(UnsafeBufferPointer(start: output.ptr, count: output.len))
    }

    /// Writes the value to `sink` with `encode`. It takes the arena's bytes, C's work arena and the context of
    /// ``writePort``.
    private func encode(
        to sink: Sink, work: Arena,
        _ encode: (laze_bytes, OpaquePointer, UnsafeMutableRawPointer, UnsafeMutablePointer<laze_error>) -> Bool
    ) throws {
        try withoutActuallyEscaping(sink) { sink in
            var error = unsafe laze_error()
            let port = Port(.sink(sink))
            let ok = unsafe view.memory.reading { memory in
                unsafe work.writing { work in unsafe encode(memory, work, port.context, &error) }
            }
            if !ok {
                let failure = unsafe Failure(&error)
                throw port.failure ?? CodecError(failure)
            }
        }
    }
}
