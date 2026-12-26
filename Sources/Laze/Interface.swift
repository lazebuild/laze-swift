/// An interface of a package (laze `spec/interface.md`): funcs and values that one side implements and
/// the other calls.
public struct Interface: Sendable {
    public let linked: Linked
    /// Its place among the package's interfaces, in declaration order.
    public let index: UInt32

    public init(linked: Linked, index: UInt32) {
        self.linked = linked
        self.index = index
    }

    /// Where a layout has it: the index of its declaration, and its members.
    private var view: RawView { linked.layout.read(36, as: ArenaList<UInt8>.self)._first.at(12 * index) }
    private var list: ArenaList<UInt8> { view.read(4) }

    /// Its declaration's name.
    public var name: String {
        String(linked.document.read(28, as: ArenaList<UInt8>.self)._first.at(92 * view.load(0)).read(0, as: ArenaString.self))
    }

    /// Its funcs and values, in declaration order.
    public var members: [Member] {
        (0..<list._count).map(member)
    }

    func member(_ i: UInt32) -> Member {
        Member(linked: linked, view: list._first.at(60 * i))
    }

    /// The index of the member `name`, or `nil` if there is none.
    public func member(named name: String) -> UInt32? {
        (0..<list._count).first { member($0).text == name }
    }

    /// A func or a value of an interface.
    public struct Member: Sendable {
        private let linked: Linked
        private let offset: UInt32

        init(linked: Linked, view: RawView) {
            self.linked = linked
            offset = view.offset
        }

        private var view: RawView { linked.view.at(offset) }
        fileprivate var text: ArenaString { view.read(0) }

        public var name: String { String(text) }

        /// The type of a value or of a func's result, or `nil` for a func without one.
        public var type: LinkedType? {
            view.read(20, as: Option<UInt32>.self).value.map { LinkedType(linked: linked, index: $0) }
        }

        private var list: ArenaList<UInt8> { view.read(12) }
        fileprivate var count: UInt32 { list._count }
        fileprivate func type(ofParam i: UInt32) -> LinkedType {
            LinkedType(linked: linked, index: list._first.load(12 * i + 8))
        }

        /// The params of a func.
        public var params: [(name: String, type: LinkedType)] {
            (0..<count).map { (String(list._first.read(12 * $0, as: ArenaString.self)), type(ofParam: $0)) }
        }

        /// The 32 bytes that two members have alike when a call of one can run the other (laze
        /// `spec/layout.md` Func hash).
        public var hash: [UInt8] { Array(view.read(28, as: FixedList<32, UInt8>.self)) }
    }

    /// Checks that `arguments` are those of `member`, as an implementation does before it runs it: one
    /// for each param, each of the case that its type passes as, each scalar in range, and each value
    /// valid.
    ///
    /// `work` is the arena that the values are validated with.
    public func check(_ arguments: [Argument], of member: UInt32, work: Arena) throws(CallError) {
        let member = self.member(member)
        guard arguments.count == Int(member.count) else {
            throw .badArguments
        }
        for (i, argument) in arguments.enumerated() {
            let type = member.type(ofParam: UInt32(i))
            guard argument.passing == type.passing else {
                throw .badArguments
            }
            switch argument {
            case .scalar(let bits):
                try type.checkScalar(bits)
            case .value(let view):
                do {
                    try Value(type: type, view: view).validate(work: work)
                } catch {
                    throw .failed("an argument is not valid: \(error)")
                }
            default:
                break
            }
        }
    }
}

/// Code that runs the members of one interface: host code, or an interface that a template instance
/// exports.
///
/// `laze gen` writes a protocol for host code, and an implementation that calls it. Tasks share an
/// implementation, so it is `Sendable`.
public protocol Implementation: Sendable {
    /// The interface whose members it runs.
    var interface: Interface { get }
    /// How many instances its calls pass through: 0 for host code, and an instance's height for one of its
    /// exports.
    var height: UInt32 { get }

    /// Runs `member` of ``interface`` with `arguments`, one for each of its params. A value takes none.
    ///
    /// The result is a scalar, as ``Argument/scalar(_:)`` holds one, or 0 for a func without a result. It
    /// adds a result in memory to `call.out`, and returns its offset there. An error that is not a
    /// ``CallError`` fails the call with its text. A func stops at the first error of a sink or a source and
    /// throws it. The caller then discards what the func wrote.
    ///
    /// Callers use ``Call/run(_:_:_:)``, which calls this.
    func call(_ member: UInt32, _ arguments: [Argument], _ call: Call) throws -> UInt64
}

/// Takes bytes or text that a func writes. A piece of text may end inside a character, and is valid only
/// during the call. An error refuses it, and the func then fails.
public typealias Sink = (Span<UInt8>) throws -> Void

/// Takes a value that a func writes, which is valid only during the call. An error refuses it, and the
/// func then fails.
public typealias ValueSink = (RawView) throws -> Void

/// Gives bytes or text that a func reads: it fills the start of the span, and returns how many bytes it
/// wrote, or 0 at the end.
public typealias Source = (inout MutableSpan<UInt8>) throws -> Int

/// An argument of a call. The type of its param says which case it is.
public enum Argument {
    /// A number, bool, char, enum or flags, as 64 bits: an integer sign-extended, a float's bits, 1 or 0
    /// for a bool, a char's scalar value, the index of an enum's case, or the bits of flags.
    case scalar(UInt64)
    /// A string or a trusted type.
    case text(ArenaString)
    /// A list of `u8`.
    case bytes(ArenaList<UInt8>)
    /// A value of any other type, where it is in memory. A list or a map is its pointer and count, and a
    /// box its pointer.
    case value(RawView)
    /// A sink of `u8` or of a trusted type.
    case sink(Sink)
    /// A sink of any other type.
    case values(ValueSink)
    /// A source.
    case source(Source)

    /// The value of a param whose type passes as this case, for generated code. Other cases trap.
    public func _scalar<T: Scalar>(as _: T.Type = T.self) -> T {
        guard case .scalar(let bits) = self else { preconditionFailure() }
        return T(_bits: bits)
    }

    public var _text: ArenaString {
        guard case .text(let text) = self else { preconditionFailure() }
        return text
    }

    public var _bytes: ArenaList<UInt8> {
        guard case .bytes(let bytes) = self else { preconditionFailure() }
        return bytes
    }

    public func _value<T: Storable>(as _: T.Type = T.self) -> T {
        guard case .value(let view) = self else { preconditionFailure() }
        return T(view)
    }

    public var _sink: Sink {
        guard case .sink(let sink) = self else { preconditionFailure() }
        return sink
    }

    public var _values: ValueSink {
        guard case .values(let sink) = self else { preconditionFailure() }
        return sink
    }

    public var _source: Source {
        guard case .source(let source) = self else { preconditionFailure() }
        return source
    }

    var passing: Passing {
        switch self {
        case .scalar: .scalar
        case .text: .text
        case .bytes: .bytes
        case .value: .value
        case .sink: .sink
        case .values: .values
        case .source: .source
        }
    }
}

/// The case of ``Argument`` that a value of a type passes as.
enum Passing {
    case scalar, text, bytes, value, sink, values, source
}

/// What one call may use, and what it spent. Keep one for each task, and clear its ``out`` before each call:
///
/// ```swift
/// call.out.clear()
/// let book = try catalog.find(title: "Dune", call)
/// ```
///
/// A call adds a result in memory to ``out``, so earlier results stay until you clear it.
public final class Call {
    /// The arena that takes a result in memory.
    public let out: Arena
    /// The limits of each call, or `nil` for ``Limits/untrusted(_:)`` of the size of its arguments. A
    /// template instance stops at them. Host code is not counted.
    public var limits: Limits?
    /// What the call spent, also if it stopped at a limit, which a template instance writes.
    public var spent = Spent()
    /// The arguments of a generated client's call, whose buffers each call uses.
    private var given = Given()
    /// The text of the arguments that are strings.
    private let strings = Arena()
    /// What gives the arguments of a render to C.
    let ports = Ports()

    public init(out: Arena, limits: Limits? = nil) {
        self.out = out
        self.limits = limits
    }

    /// Calls `member` of `implementation` with `arguments`, as a generated client does. It returns the
    /// scalar, or the offset in ``out`` of a result in memory. A call that throws adds nothing to ``out``.
    ///
    /// During the call, clearing ``out`` traps, and so does truncating it below its count at the start.
    public func run(_ implementation: any Implementation, _ member: UInt32, _ arguments: [Argument]) throws -> UInt64 {
        spent = Spent()
        let count = out.count
        let outer = out.keep(count)
        defer { _ = out.keep(outer) }
        do {
            return try implementation.call(member, arguments, self)
        } catch {
            out.truncate(to: count)
            throw error
        }
    }

    // MARK: Generated clients

    /// The arguments that a client adds for one call.
    private struct Given {
        var arguments: [Argument] = []
        /// The arena of each whose pointer was allocated at its end, and the arena's count without it.
        var headers: [(arena: Arena, count: UInt32)] = []
        /// The count of the arena of strings without the text of these.
        var text = Arena.reserved

        /// Drops them, with what they allocated.
        mutating func drop(_ strings: Arena) {
            while let (arena, count) = headers.popLast() {
                arena.truncate(to: count)
            }
            arguments.removeAll(keepingCapacity: true)
            strings.truncate(to: text)
        }
    }

    /// Adds an argument of the call that ``_run(_:_:)`` makes.
    public func _append(_ argument: Argument) { given.arguments.append(argument) }

    public func _append(_ string: String) throws(TooLargeError) {
        do {
            given.arguments.append(.text(try ArenaString(string, in: strings)))
        } catch {
            given.drop(strings)
            throw error
        }
    }

    /// Adds a list or a map. A call takes its pointer and count in memory, beside its elements: where the list was
    /// read, or else allocated there until the call returns.
    public func _append<T: ListHandle>(list: T) throws(TooLargeError) {
        try append(target: list._first, count: list._count, header: list._header)
    }

    /// Adds a box, as ``_append(list:)`` adds a list.
    public func _append<T: BoxHandle>(box: T) throws(TooLargeError) {
        try append(target: box._target, count: nil, header: box._header)
    }

    private func append(target: RawView, count: UInt32?, header: UInt32) throws(TooLargeError) {
        let arena = target.memory
        let read = RawView(arena: arena, offset: header)
        // The field that it was read from may have been set again since.
        if header != 0, read.load(0) == target.offset, count == nil || read.load(4) == count! {
            given.arguments.append(.value(read))
            return
        }
        do {
            let end = arena.count
            let header = RawView(arena: arena, offset: try arena.allocate(size: count == nil ? 4 : 8, alignment: 4))
            given.headers.append((arena, end))
            header.store(target.offset, at: 0)
            if let count {
                header.store(count, at: 4)
            }
            given.arguments.append(.value(header))
        } catch {
            given.drop(strings)
            throw error
        }
    }

    /// Calls member `i` of an interface with the arguments added.
    public func _run(_ bound: Bound, _ i: Int) throws -> UInt64 {
        // The implementation may call a client with this, which adds arguments of its own.
        var taken = Given(text: strings.count)
        swap(&taken, &given)
        taken.headers.forEach { $0.arena.hold() }
        defer {
            taken.headers.forEach { $0.arena.release() }
            taken.drop(strings)
            given = taken
        }
        return try run(bound.implementation, bound.members[i], taken.arguments)
    }

    /// The result in memory whose offset ``_run(_:_:)`` returned.
    public func _result(_ bits: UInt64) -> RawView { RawView(arena: out, offset: UInt32(bits)) }

    /// Allocates the zero result of a member in ``out``.
    public func _allocate<T: Storable>(_: T.Type) throws(CallError) -> RawView {
        do {
            return RawView(arena: out, offset: try out.allocate(size: T._size, alignment: T._alignment))
        } catch {
            throw .tooLarge
        }
    }
}

/// Why a call failed.
public enum CallError: Error {
    /// The func failed, for the reason given.
    case failed(String)
    /// An arena has no room.
    case tooLarge
    /// The implementation is in another call, and takes one at a time.
    case busy
    /// A sink or a source of the caller threw this error.
    case refused(any Error)
    /// The render of a template instance failed, or stopped at a limit.
    case render(RenderError)

    /// The limit that stopped the call, if one did.
    public var limit: Limit? {
        if case .render(let error) = self { error.limit } else { nil }
    }

    static let badArguments = CallError.failed("the arguments are not those of the member")
}

extension CallError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .failed(let message): "call_failed: \(message)"
        case .tooLarge: "too_large"
        case .busy: "busy"
        case .refused(let error): "refused: \(error)"
        case .render(let error): error.limit?.rawValue ?? "call_failed: \(error)"
        }
    }
}

/// An interface that a unit imports, and the members of it that the unit uses.
public struct Need: Sendable {
    public let interface: Interface
    public let members: [UInt32]

    public init(interface: Interface, members: [UInt32]) {
        self.interface = interface
        self.members = members
    }
}

/// The implementation that ``bind(_:to:)`` found for a ``Need``, and the index in its interface of each
/// member that the need uses, in the need's order.
public struct Bound: Sendable {
    public let implementation: any Implementation
    public let members: [UInt32]
}

/// Why ``bind(_:to:)`` failed.
public struct BindError: Error, Equatable {
    /// The names that the specification gives them (laze `spec/interface.md` Instantiate).
    public enum Code: String, Sendable {
        case missingInterface = "missing_interface"
        case duplicateInterface = "duplicate_interface"
        case unusedInterface = "unused_interface"
        case missingFunc = "missing_func"
        case incompatibleFunc = "incompatible_func"
        case instanceHeight = "instance_height"
    }

    public let code: Code
    public let package: String
    public let interface: String
    /// The member at fault, for `missingFunc` and `incompatibleFunc`.
    public let member: String?
}

extension BindError: CustomStringConvertible {
    public var description: String {
        "\(code.rawValue): \(package) \(interface)\(member.map { ".\($0)" } ?? "")"
    }
}

/// The greatest height of an instance, which is 1 more than that of its highest implementation. So calls
/// between instances nest at most 16 deep.
let maxHeight: UInt32 = 16

/// Matches the interfaces that a unit imports to the implementations given, and finds the members it uses
/// in them (laze `spec/interface.md` Instantiate).
///
/// A need takes the one implementation whose interface has the same name, in a package of the same name
/// and compatible version. Each member that it uses must be in that interface, with an equal hash.
///
/// - Returns: a ``Bound`` for each need, in order.
public func bind(_ needs: [Need], to implementations: [any Implementation]) throws(BindError) -> [Bound] {
    let given = implementations.map { ($0, $0.interface, $0.interface.name, Line($0.interface.linked.package)) }
    var used = Set<Int>()
    var bound: [Bound] = []
    for need in needs {
        let (want, name) = (need.interface, need.interface.name)
        let line = Line(want.linked.package)
        let fail = { (code: BindError.Code, member: String?) in
            BindError(code: code, package: want.linked.package, interface: name, member: member)
        }
        let found = given.indices.filter { given[$0].2 == name && given[$0].3 == line }
        guard let i = found.first else {
            throw fail(.missingInterface, nil)
        }
        guard found.count == 1 else {
            throw fail(.duplicateInterface, nil)
        }
        used.insert(i)
        let (implementation, theirs) = (given[i].0, given[i].1)
        guard implementation.height < maxHeight else {
            throw fail(.instanceHeight, nil)
        }
        var members: [UInt32] = []
        for m in need.members {
            let mine = want.member(m)
            guard let j = theirs.member(named: mine.name) else {
                throw fail(.missingFunc, mine.name)
            }
            guard theirs.member(j).hash == mine.hash else {
                throw fail(.incompatibleFunc, mine.name)
            }
            members.append(j)
        }
        bound.append(Bound(implementation: implementation, members: members))
    }
    if let i = given.indices.first(where: { !used.contains($0) }) {
        throw BindError(code: .unusedInterface, package: given[i].1.linked.package, interface: given[i].2, member: nil)
    }
    return bound
}

/// What a build selects a package by: its name, and the compatibility line of its version, which is the
/// place of the version's first nonzero number and that number. 0.0.0 is a line of its own.
private struct Line: Equatable {
    let name: Substring
    var place: Int?
    var number: Substring?

    init(_ package: String) {
        let parts = package.split(separator: "@")
        name = parts[0]
        if parts.count == 2 {
            let numbers = parts[1].split(separator: ".")
            place = numbers.firstIndex { $0 != "0" } ?? 2
            number = numbers[place!]
        }
    }
}
