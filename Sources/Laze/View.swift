/// A position in an arena, from which generated code reads and writes the fields of a value.
///
/// A view stays valid when its arena grows, and is stale once ``Arena/clear()`` or
/// ``Arena/truncate(to:)`` drops its value. Every read and write is bounds-checked: bad bytes trap, and
/// never reach outside the arena. Validate a value of bytes that you do not trust once, before you read
/// it.
public struct RawView {
    /// The arena that holds the bytes.
    @usableFromInline let memory: Arena
    public let offset: UInt32

    @inlinable
    public init(arena: Arena, offset: UInt32) {
        memory = arena
        self.offset = offset
    }

    /// The arena to allocate in what the value points to.
    @inlinable
    public var arena: Arena { memory.home }

    /// The position `n` bytes on.
    @inlinable
    public func at(_ n: UInt32) -> RawView {
        RawView(arena: memory, offset: offset &+ n)
    }

    /// Reads the element `n` bytes on.
    @inlinable
    public func read<T: Storable>(_ n: UInt32, as _: T.Type = T.self) -> T {
        T(at(n))
    }

    /// Writes the scalar `value`, or sets the handle `value`, `n` bytes on.
    @inlinable
    public func write(_ value: some Assignable, at n: UInt32) {
        value._write(to: at(n))
    }

    /// Reads the little-endian integer `n` bytes on.
    @inlinable
    public func load<T: FixedWidthInteger & BitwiseCopyable>(_ n: UInt32, as _: T.Type = T.self) -> T {
        unsafe T(littleEndian: memory.pointer(offset &+ n, UInt32(MemoryLayout<T>.size)).loadUnaligned(as: T.self))
    }

    /// Writes a little-endian integer `n` bytes on.
    @inlinable
    public func store<T: FixedWidthInteger & BitwiseCopyable>(_ value: T, at n: UInt32) {
        unsafe memory.mutablePointer(offset &+ n, UInt32(MemoryLayout<T>.size)).storeBytes(of: value.littleEndian, as: T.self)
    }

    /// Zeroes the `size` bytes here, and writes `discriminant` at their start. It makes a variant or a
    /// result one of its cases.
    @inlinable
    public func select<T: FixedWidthInteger & BitwiseCopyable>(_ discriminant: T, size: UInt32) {
        zero(size)
        store(discriminant, at: 0)
    }

    /// The offset that a handle read here keeps. It is 0 in an element of a builder, which is not in the arena yet.
    @inlinable
    var header: UInt32 { memory.isStage ? 0 : offset }

    @usableFromInline
    func zero(_ size: UInt32) {
        unsafe memory.mutablePointer(offset, size).initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
    }

    /// Points the 4 bytes here at `target`, which must be in this arena.
    @inlinable
    func point(to target: RawView) {
        precondition(target.memory === arena, "laze: a handle of another arena")
        store(target.offset, at: 0)
    }
}

/// A type of value that an arena holds: a scalar, a handle, or a view of a value stored inline.
///
/// `laze gen` writes a type that conforms for each record, tuple, variant, result, enum and flags type
/// of a schema. The other kinds are types of this module.
public protocol Storable {
    /// The bytes the value takes where it is stored.
    static var _size: UInt32 { get }
    static var _alignment: UInt32 { get }

    /// Reads the value at `view`.
    init(_ view: RawView)
}

/// An element that a field is set to: a scalar, or the handle of a string, a list, a map or a box.
public protocol Assignable: Storable {
    func _write(to view: RawView)
}

/// An element that is stored where its field is, and is written through the view that a read of the
/// field gives: a record, a tuple, a variant, a result, an option, or a list of a fixed length.
public protocol Inline: Storable {
    var _view: RawView { get }
}

extension Inline {
    /// Allocates a zero value.
    @inlinable
    public init(in arena: Arena) throws(TooLargeError) {
        self.init(RawView(arena: arena, offset: try arena.allocate(size: Self._size, alignment: Self._alignment)))
    }
}

/// The handle of a list's elements or a map's entries.
public protocol ListHandle: Assignable {
    /// Where the first element is.
    var _first: RawView { get }
    var _count: UInt32 { get }
    /// The offset that the pointer and the count were read at, or 0 if they were not read.
    var _header: UInt32 { get }
    init(_first: RawView, _count: UInt32, _header: UInt32)
}

extension ListHandle {
    @inlinable public static var _size: UInt32 { 8 }
    @inlinable public static var _alignment: UInt32 { 4 }

    @inlinable
    public init(_ view: RawView) {
        self.init(_first: RawView(arena: view.arena, offset: view.load(0)), _count: view.load(4), _header: view.header)
    }

    @inlinable
    public func _write(to view: RawView) {
        view.point(to: _first)
        view.store(_count, at: 4)
    }
}

/// The handle of a boxed value.
public protocol BoxHandle: Assignable {
    /// Where the value is.
    var _target: RawView { get }
    /// The offset that the pointer was read at, or 0 if it was not read.
    var _header: UInt32 { get }
    init(_target: RawView, _header: UInt32)
}

extension BoxHandle {
    @inlinable public static var _size: UInt32 { 4 }
    @inlinable public static var _alignment: UInt32 { 4 }
    @inlinable public init(_ view: RawView) {
        self.init(_target: RawView(arena: view.arena, offset: view.load(0)), _header: view.header)
    }
    @inlinable public func _write(to view: RawView) { view.point(to: _target) }
}

/// A type that `laze gen` wrote for a declared list, map, option or box whose elements lead back to it. A
/// Swift type alias cannot refer to itself, so this is a type of its own, around `contents`.
public protocol Wrapper: Storable {
    associatedtype Contents: Storable
    var contents: Contents { get }
    init(_ contents: Contents)
}

extension Wrapper where Contents: ListHandle {
    @inlinable public var _first: RawView { contents._first }
    @inlinable public var _count: UInt32 { contents._count }
    @inlinable public var _header: UInt32 { contents._header }
    @inlinable public init(_first: RawView, _count: UInt32, _header: UInt32) {
        self.init(Contents(_first: _first, _count: _count, _header: _header))
    }
}

extension Wrapper where Contents: BoxHandle {
    @inlinable public var _target: RawView { contents._target }
    @inlinable public var _header: UInt32 { contents._header }
    @inlinable public init(_target: RawView, _header: UInt32) {
        self.init(Contents(_target: _target, _header: _header))
    }
}

extension Wrapper where Contents: Inline {
    @inlinable public static var _size: UInt32 { Contents._size }
    @inlinable public static var _alignment: UInt32 { Contents._alignment }
    @inlinable public var _view: RawView { contents._view }
    @inlinable public init(_ view: RawView) { self.init(Contents(view)) }
}

/// A view that `laze gen` wrote for a record, a tuple, a variant or a result of a schema.
public protocol Typed: Inline {
    static var _type: LinkedType { get }
}

/// A number, `Bool`, `Unicode.Scalar`, or a generated enum or flags type.
public protocol Scalar: Assignable, Sendable {
    /// The value as ``Argument/scalar(_:)`` holds it.
    var _bits: UInt64 { get }
    init(_bits: UInt64)
}

/// An integer that is the same in memory and in Swift.
public protocol IntegerScalar: Scalar, FixedWidthInteger, BitwiseCopyable {}

extension IntegerScalar {
    @inlinable public static var _size: UInt32 { UInt32(bitWidth / 8) }
    @inlinable public static var _alignment: UInt32 { UInt32(bitWidth / 8) }
    @inlinable public init(_ view: RawView) { self = view.load(0) }
    @inlinable public func _write(to view: RawView) { view.store(self, at: 0) }
    @inlinable public var _bits: UInt64 { UInt64(truncatingIfNeeded: self) }
    @inlinable public init(_bits: UInt64) { self.init(truncatingIfNeeded: _bits) }
}

extension UInt8: IntegerScalar {}
extension UInt16: IntegerScalar {}
extension UInt32: IntegerScalar {}
extension UInt64: IntegerScalar {}
extension Int8: IntegerScalar {}
extension Int16: IntegerScalar {}
extension Int32: IntegerScalar {}
extension Int64: IntegerScalar {}

extension Bool: Scalar {
    @inlinable public static var _size: UInt32 { 1 }
    @inlinable public static var _alignment: UInt32 { 1 }
    @inlinable public init(_ view: RawView) { self = view.load(0, as: UInt8.self) != 0 }
    @inlinable public func _write(to view: RawView) { view.store(self ? 1 : 0 as UInt8, at: 0) }
    @inlinable public var _bits: UInt64 { self ? 1 : 0 }
    @inlinable public init(_bits: UInt64) { self = _bits != 0 }
}

extension Float: Scalar {
    @inlinable public static var _size: UInt32 { 4 }
    @inlinable public static var _alignment: UInt32 { 4 }
    @inlinable public init(_ view: RawView) { self.init(bitPattern: view.load(0)) }
    @inlinable public func _write(to view: RawView) { view.store(bitPattern, at: 0) }
    @inlinable public var _bits: UInt64 { UInt64(bitPattern) }
    @inlinable public init(_bits: UInt64) { self.init(bitPattern: UInt32(truncatingIfNeeded: _bits)) }
}

extension Double: Scalar {
    @inlinable public static var _size: UInt32 { 8 }
    @inlinable public static var _alignment: UInt32 { 8 }
    @inlinable public init(_ view: RawView) { self.init(bitPattern: view.load(0)) }
    @inlinable public func _write(to view: RawView) { view.store(bitPattern, at: 0) }
    @inlinable public var _bits: UInt64 { bitPattern }
    @inlinable public init(_bits: UInt64) { self.init(bitPattern: _bits) }
}

/// A `char`. Reading bytes that are not a Unicode scalar value traps.
extension Unicode.Scalar: Scalar {
    @inlinable public static var _size: UInt32 { 4 }
    @inlinable public static var _alignment: UInt32 { 4 }
    @inlinable public init(_ view: RawView) { self.init(view.load(0, as: UInt32.self))! }
    @inlinable public func _write(to view: RawView) { view.store(value, at: 0) }
    @inlinable public var _bits: UInt64 { UInt64(value) }
    @inlinable public init(_bits: UInt64) { self.init(UInt32(truncatingIfNeeded: _bits))! }
}

/// An enum that `laze gen` wrote. Its raw values are the indexes of its cases.
public protocol EnumScalar: Scalar, RawRepresentable where RawValue: IntegerScalar {}

extension EnumScalar {
    @inlinable public static var _size: UInt32 { RawValue._size }
    @inlinable public static var _alignment: UInt32 { RawValue._alignment }
    @inlinable public init(_ view: RawView) { self.init(rawValue: view.load(0))! }
    @inlinable public func _write(to view: RawView) { view.store(rawValue, at: 0) }
    @inlinable public var _bits: UInt64 { rawValue._bits }
    @inlinable public init(_bits: UInt64) { self.init(rawValue: RawValue(_bits: _bits))! }
}

/// A flags type that `laze gen` wrote. Flag i is bit i.
public protocol FlagsScalar: Scalar, OptionSet where RawValue: IntegerScalar {}

extension FlagsScalar {
    @inlinable public static var _size: UInt32 { RawValue._size }
    @inlinable public static var _alignment: UInt32 { RawValue._alignment }
    @inlinable public init(_ view: RawView) { self.init(rawValue: view.load(0)) }
    @inlinable public func _write(to view: RawView) { view.store(rawValue, at: 0) }
    @inlinable public var _bits: UInt64 { rawValue._bits }
    @inlinable public init(_bits: UInt64) { self.init(rawValue: RawValue(_bits: _bits)) }
}
