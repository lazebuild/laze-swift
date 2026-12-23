/// A list in an arena: the handle of its elements, which a list field is set to.
///
/// ```swift
/// let scores = try ArenaList<Int32>(count: 3, in: arena)
/// scores[0] = 7
/// for score in scores { print(score) }
/// ```
///
/// Use ``Builder`` for a list whose length is not known when it starts.
public struct ArenaList<Element: Storable>: ListHandle, RandomAccessCollection {
    public let _first: RawView
    public let _count: UInt32
    public let _header: UInt32

    @inlinable
    public init(_first: RawView, _count: UInt32, _header: UInt32 = 0) {
        self._first = _first
        self._count = _count
        self._header = _header
    }

    /// Allocates `count` zero elements.
    public init(count: Int, in arena: Arena) throws(TooLargeError) {
        let offset = try arena.allocate(count: count, size: Element._size, alignment: Element._alignment)
        self.init(_first: RawView(arena: arena, offset: offset), _count: UInt32(count))
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { Int(_count) }

    /// The element at `index`. An element that is stored inline is written through its view.
    public subscript(index: Int) -> Element { Element(view(index)) }

    @usableFromInline
    func view(_ index: Int) -> RawView {
        precondition(index >= 0 && index < Int(_count), "laze: list index out of range")
        return _first.at(UInt32(index) &* Element._size)
    }
}

extension ArenaList where Element: Assignable {
    public subscript(index: Int) -> Element {
        get { Element(view(index)) }
        nonmutating set { newValue._write(to: view(index)) }
    }

    /// Allocates a list of `elements`.
    public init(_ elements: some Collection<Element>, in arena: Arena) throws(TooLargeError) {
        try self.init(count: elements.count, in: arena)
        for (i, element) in elements.enumerated() {
            self[i] = element
        }
    }
}

extension ArenaList<UInt8> {
    /// Allocates a copy of `bytes`.
    public init(copying bytes: Span<UInt8>, in arena: Arena) throws(TooLargeError) {
        self.init(_first: RawView(arena: arena, offset: try arena.allocate(copying: bytes)), _count: UInt32(bytes.count))
    }

    /// Calls `body` with the elements, which are valid only in `body`. It must not write to the arena.
    public func withBytes<R, E>(_ body: (Span<UInt8>) throws(E) -> R) throws(E) -> R {
        try _first.arena.withBytes(_first.offset, _count, body)
    }
}

extension ArenaList {
    /// Builds a list whose length is not known when it starts.
    ///
    /// ``finish()`` copies the elements into the arena in one allocation, which a field is then set to:
    ///
    /// ```swift
    /// var tags = ArenaList<ArenaString>.Builder(in: arena)
    /// for name in names {
    ///     try tags.append(ArenaString(name, in: arena))
    /// }
    /// book.tags = try tags.finish()
    /// ```
    ///
    /// Builders may be open at once. One that goes out of scope unfinished drops its elements.
    public struct Builder: ~Copyable {
        @usableFromInline var stage: Stage

        @inlinable
        public init(in arena: Arena) {
            stage = Stage(arena: arena, size: Element._size, alignment: Element._alignment)
        }

        /// Copies the elements into the arena, in order, and returns their list.
        @inlinable
        public consuming func finish() throws(TooLargeError) -> ArenaList {
            let (offset, count) = try stage.finish()
            return ArenaList(_first: RawView(arena: stage.arena, offset: offset), _count: count)
        }
    }
}

extension ArenaList.Builder where Element: Inline {
    /// Adds a zero element and returns it, to write its fields. It is valid until ``finish()``. Check, copy or
    /// encode an element of the finished list, not this one, which traps.
    @discardableResult
    @inlinable
    public mutating func append() throws(TooLargeError) -> Element {
        Element(try stage.append())
    }
}

extension ArenaList.Builder where Element: Assignable {
    /// Adds `element`.
    @inlinable
    public mutating func append(_ element: Element) throws(TooLargeError) {
        element._write(to: try stage.append())
    }
}

/// The elements that a builder has staged, in an arena beside the one it builds in.
@usableFromInline
struct Stage: ~Copyable {
    @usableFromInline let arena: Arena
    private let items: Arena
    private let size, alignment: UInt32
    private(set) var count: UInt32 = 0

    @usableFromInline
    init(arena: Arena, size: UInt32, alignment: UInt32) {
        self.arena = arena
        self.size = size
        self.alignment = alignment
        items = arena.takeStage()
    }

    deinit { arena.giveStage(items) }

    /// Where staged element `i` is.
    func view(_ i: UInt32) -> RawView {
        RawView(arena: items, offset: Arena.reserved + i * size)
    }

    @usableFromInline
    mutating func append() throws(TooLargeError) -> RawView {
        let offset = try items.allocate(size: size, alignment: alignment)
        count += 1
        return RawView(arena: items, offset: offset)
    }

    /// Copies the elements into the values, those that `order` lists or all of them.
    @usableFromInline
    func finish(order: [UInt32]? = nil) throws(TooLargeError) -> (UInt32, UInt32) {
        let n = order.map { UInt32($0.count) } ?? count
        let offset = try arena.allocate(count: Int(n), size: size, alignment: alignment)
        if let order {
            for (i, from) in order.enumerated() {
                arena.copy(items, view(from).offset, size, to: offset + UInt32(i) * size)
            }
        } else if n > 0 {
            arena.copy(items, Arena.reserved, n * size, to: offset)
        }
        return (offset, n)
    }
}

/// A list of a fixed length, stored where its field is.
public struct FixedList<let length: Int, Element: Storable>: Inline, RandomAccessCollection {
    public let _view: RawView

    public init(_ view: RawView) { _view = view }

    public var startIndex: Int { 0 }
    public var endIndex: Int { length }

    /// The element at `index`. An element that is stored inline is written through its view.
    public subscript(index: Int) -> Element { Element(view(index)) }

    @usableFromInline
    func view(_ index: Int) -> RawView {
        precondition(index >= 0 && index < length, "laze: list index out of range")
        return _view.at(UInt32(index) * Element._size)
    }

    @inlinable public static var _size: UInt32 { UInt32(length) * Element._size }
    @inlinable public static var _alignment: UInt32 { Element._alignment }
}

extension FixedList where Element: Assignable {
    public subscript(index: Int) -> Element {
        get { Element(view(index)) }
        nonmutating set { newValue._write(to: view(index)) }
    }
}

/// A map in an arena: the handle of its entries, which are in ascending order of their keys, and which
/// a map field is set to. A ``Builder`` makes one.
///
/// ```swift
/// var stock = ArenaMap<ArenaString, UInt32>.Builder(in: arena)
/// try stock.insert(ArenaString("dune", in: arena), 3)
/// shop.stock = try stock.finish()
/// print(shop.stock["dune"] ?? 0)
/// ```
public struct ArenaMap<Key: MapKey, Value: Storable>: ListHandle, RandomAccessCollection {
    let entries: ArenaList<Entry>

    public init(_first: RawView, _count: UInt32, _header: UInt32 = 0) {
        entries = ArenaList(_first: _first, _count: _count, _header: _header)
    }
    public var _first: RawView { entries._first }
    public var _count: UInt32 { entries._count }
    public var _header: UInt32 { entries._header }

    /// An entry of a map.
    public struct Entry: Inline {
        public let _view: RawView

        public init(_ view: RawView) { _view = view }

        public var key: Key { Key(_view) }
        public var value: Value { Value(_view.at(Self.valueOffset)) }

        static var valueOffset: UInt32 { align(Key._size, Value._alignment) }
        public static var _size: UInt32 { align(valueOffset + Value._size, _alignment) }
        public static var _alignment: UInt32 { Swift.max(Key._alignment, Value._alignment) }
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { entries.count }
    public subscript(index: Int) -> Entry { entries[index] }

    /// The value of `key`, or `nil`.
    public subscript(key key: Key) -> Value? {
        value { $0.key._precedes(key) ? -1 : $0.key == key ? 0 : 1 }
    }

    /// The value of the entry that `order` returns 0 for, by binary search.
    private func value(_ order: (Entry) -> Int) -> Value? {
        var (low, high) = (0, entries.count)
        while low < high {
            let middle = low + (high - low) / 2
            let entry = entries[middle]
            let c = order(entry)
            if c == 0 {
                return entry.value
            }
            if c < 0 {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return nil
    }
}

extension ArenaMap.Entry where Value: Assignable {
    public var value: Value {
        get { Value(_view.at(Self.valueOffset)) }
        nonmutating set { newValue._write(to: _view.at(Self.valueOffset)) }
    }
}

extension ArenaMap where Key == ArenaString {
    /// The value of `key`, or `nil`.
    public subscript(key: String) -> Value? {
        value { $0.key.compare(key) }
    }
}

extension ArenaMap {
    /// Builds a map. It works as ``ArenaList/Builder`` does, and sorts its entries when it finishes.
    public struct Builder: ~Copyable {
        var stage: Stage

        public init(in arena: Arena) {
            stage = Stage(arena: arena, size: Entry._size, alignment: Entry._alignment)
        }

        /// Copies the entries into the arena, sorted by key, and returns their map. Of entries
        /// with equal keys, only the last is kept.
        public consuming func finish() throws(TooLargeError) -> ArenaMap {
            let count = stage.count
            var order: [UInt32]?
            if count > 1, (1..<count).contains(where: { !key($0 - 1)._precedes(key($0)) }) {
                let sorted = (0..<count).sorted { a, b in
                    let (x, y) = (key(a), key(b))
                    return x._precedes(y) || x == y && a < b
                }
                order = sorted.indices.filter { $0 + 1 == sorted.count || key(sorted[$0]) != key(sorted[$0 + 1]) }.map { sorted[$0] }
            }
            let (offset, kept) = try stage.finish(order: order)
            return ArenaMap(_first: RawView(arena: stage.arena, offset: offset), _count: kept)
        }

        private func key(_ i: UInt32) -> Key { Key(stage.view(i)) }
    }
}

extension ArenaMap.Builder where Value: Inline {
    /// Adds an entry of `key` with a zero value, and returns the value. It is valid until ``finish()``.
    @discardableResult
    public mutating func insert(_ key: Key) throws(TooLargeError) -> Value {
        let entry = ArenaMap.Entry(try stage.append())
        key._write(to: entry._view)
        return entry.value
    }
}

extension ArenaMap.Builder where Value: Assignable {
    /// Adds an entry of `key` and `value`.
    public mutating func insert(_ key: Key, _ value: Value) throws(TooLargeError) {
        let entry = ArenaMap.Entry(try stage.append())
        key._write(to: entry._view)
        entry.value = value
    }
}

/// A type of a map's keys. Strings order by their UTF-8 bytes, and `false` is before `true`.
public protocol MapKey: Assignable, Equatable {
    func _precedes(_ other: Self) -> Bool
}

extension MapKey where Self: Comparable {
    public func _precedes(_ other: Self) -> Bool { self < other }
}

extension Bool: MapKey {
    public func _precedes(_ other: Bool) -> Bool { !self && other }
}

extension ArenaString: MapKey {}
extension UInt8: MapKey {}
extension UInt16: MapKey {}
extension UInt32: MapKey {}
extension UInt64: MapKey {}
extension Int8: MapKey {}
extension Int16: MapKey {}
extension Int32: MapKey {}
extension Int64: MapKey {}
extension Unicode.Scalar: MapKey {}

/// An option, stored where its field is. It holds a value or none.
///
/// ```swift
/// book.subtitle.value = try ArenaString("A novel", in: arena)
/// if let subtitle = book.subtitle.value { print(subtitle) }
/// ```
public struct Option<Wrapped: Storable>: Inline {
    public let _view: RawView

    @inlinable public init(_ view: RawView) { _view = view }

    /// The discriminant takes 1 byte, so the value is at its first multiple of its alignment after 0.
    @inlinable
    static var payload: UInt32 { Wrapped._alignment }

    @inlinable
    public static var _size: UInt32 { align(payload + Wrapped._size, _alignment) }
    @inlinable
    public static var _alignment: UInt32 { Wrapped._alignment }

    /// The value, or `nil` if there is none.
    @inlinable
    public var value: Wrapped? {
        _view.load(0, as: UInt8.self) == 0 ? nil : Wrapped(_view.at(Self.payload))
    }

    /// Makes the option hold no value.
    public func clear() {
        _view.zero(Self._size)
    }
}

extension Option where Wrapped: Assignable {
    /// The value, or `nil` if there is none.
    @inlinable
    public var value: Wrapped? {
        get { _view.load(0, as: UInt8.self) == 0 ? nil : Wrapped(_view.at(Self.payload)) }
        nonmutating set {
            _view.select(newValue == nil ? 0 : 1 as UInt8, size: Self._size)
            newValue?._write(to: _view.at(Self.payload))
        }
    }
}

extension Option where Wrapped: Inline {
    /// Makes the option hold a zero value, and returns it.
    @discardableResult
    public func insert() -> Wrapped {
        _view.select(1 as UInt8, size: Self._size)
        return Wrapped(_view.at(Self.payload))
    }
}

/// A box: the handle of one value, which a box field is set to. Types that refer to themselves do so
/// through a box, an option of one, or a list or map.
public struct Box<Wrapped: Storable>: BoxHandle {
    public let _target: RawView
    public let _header: UInt32

    public init(_target: RawView, _header: UInt32 = 0) {
        self._target = _target
        self._header = _header
    }

    /// Allocates a zero value.
    public init(in arena: Arena) throws(TooLargeError) {
        self.init(
            _target: RawView(arena: arena, offset: try arena.allocate(size: Wrapped._size, alignment: Wrapped._alignment)))
    }

    /// The value. One that is stored inline is written through its view.
    public var value: Wrapped { Wrapped(_target) }
}

extension Box where Wrapped: Assignable {
    /// The value.
    public var value: Wrapped {
        get { Wrapped(_target) }
        nonmutating set { newValue._write(to: _target) }
    }
}

/// `n` rounded up to a multiple of `alignment`, a power of two.
@usableFromInline
func align(_ n: UInt32, _ alignment: UInt32) -> UInt32 {
    (n + alignment - 1) & ~(alignment - 1)
}
