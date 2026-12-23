import CLaze

/// The kind of a layout node, in the order of `laze:layout`.
enum Kind: UInt8 {
    case bool, s8, u8, s16, u16, s32, u32, s64, u64, f32, f64, char, string, list, record, tuple, variant, `enum`,
        option, result, map, flags, box, rule, trusted, sink, source, interface, world

    /// Whether a type of this kind has values.
    var isType: Bool { rawValue <= Kind.box.rawValue || self == .trusted }
}

/// A layout node, in the `.laze` file of its package. The parts of all kinds share their bytes, so read a part
/// only of a node whose kind has it (laze `spec/layout.md` Nodes).
struct Node {
    /// The bytes that a node takes in the list of a layout.
    static let stride: UInt32 = 40

    /// Which parts a node has, in the order of `laze:layout`.
    private enum Shape: UInt8 {
        case leaf, labels, elem, record, variant, base
    }

    private let view: RawView
    init(_ view: RawView) { self.view = view }

    var kind: Kind { Kind(rawValue: view.load(0))! }
    var size: UInt32 { view.load(4) }
    /// Whether the node has the parts of `shape`.
    private func has(_ shape: Shape) -> Bool { view.load(12) == shape.rawValue }

    /// The node of the elements of a list or a map, the value of an option or a box, or what a sink or a
    /// source takes. `nil` for any other kind.
    var element: UInt32? { has(.elem) ? view.load(16) : nil }

    /// The length of a fixed list, or 0 for a list of any length.
    var length: UInt32 {
        assert(has(.elem))
        return view.load(20)
    }

    /// How many cases an enum has.
    var caseCount: UInt32 {
        assert(has(.labels))
        return view.load(16)
    }

    /// What an alias, a refinement or an import names.
    enum Base {
        case node(UInt32)
        /// The declaration of an import, by the import's place.
        case `import`(Int, UInt32)
    }
    /// `nil` for a type that is not a reference.
    var base: Base? {
        guard has(.base) else { return nil }
        return view.load(16, as: UInt8.self) < 2
            ? .node(view.load(20)) : .import(Int(view.load(20, as: UInt32.self)), view.load(24))
    }
}

/// A type of a package, which is a node of its layout.
///
/// Generated code has one for each declared type, such as `Bookstore.bookType`. Two are equal when their
/// packages have the same hash and they have the same index in them.
public struct LinkedType: Equatable, Sendable {
    public let linked: Linked
    public let index: UInt32

    public init(linked: Linked, index: UInt32) {
        self.linked = linked
        self.index = index
    }

    public static func == (a: LinkedType, b: LinkedType) -> Bool {
        a.index == b.index && (a.linked === b.linked || a.linked.hash == b.linked.hash)
    }

    var node: Node { Node(linked.view.at(linked.nodes + Node.stride * index)) }

    /// The type that this names, through aliases, refinements and imports.
    private var end: LinkedType {
        var type = self
        while let base = type.node.base {
            type = switch base {
            case .node(let index): LinkedType(linked: type.linked, index: index)
            case .import(let place, let index): LinkedType(linked: type.linked.imports[place], index: index)
            }
        }
        return type
    }

    /// The name of the type's kind, as a schema's `$type` gives it, such as `record` or `s64`. An alias or
    /// a refinement has the kind of the type it names.
    public var kind: String { "\(end.node.kind)" }

    /// The type of the elements of a list, an option, a box, a sink or a source, or of the entries of a map,
    /// each a tuple of a key and a value.
    ///
    /// - Precondition: The type is of one of those kinds.
    public var element: LinkedType {
        let end = end
        guard let element = end.node.element else {
            preconditionFailure("laze: a type without elements")
        }
        return LinkedType(linked: end.linked, index: element)
    }

    /// The bytes that a value takes where it is stored.
    var size: UInt32 { end.node.size }

    /// The type as C names it, in the list of its package.
    var raw: laze_type_ref { laze_type_ref(schema: linked.place, index: index) }

    /// How an argument of this type passes.
    var passing: Passing {
        let node = end.node
        switch node.kind {
        case .enum, .flags: return .scalar
        case .string, .trusted: return .text
        case .list where node.length == 0: return element.end.node.kind == .u8 ? .bytes : .value
        case .sink:
            let kind = element.end.node.kind
            return kind == .u8 || kind == .trusted ? .sink : .values
        case .source: return .source
        default: return node.kind.rawValue < Kind.string.rawValue ? .scalar : .value
        }
    }

    /// Whether `bits` are a value of a scalar: 0 or 1 for a bool, a Unicode scalar value for a char, and the
    /// index of a case for an enum. An integer takes the low bits, and any bits are a float or flags.
    private func isScalar(_ bits: UInt64) -> Bool {
        let node = end.node
        return switch node.kind {
        case .bool: bits <= 1
        case .char: UInt32(exactly: bits).flatMap(Unicode.Scalar.init) != nil
        case .enum: bits < UInt64(node.caseCount)
        default: true
        }
    }

    /// Throws unless `bits` are a scalar of this type, as ``Argument/scalar(_:)`` holds one.
    public func checkScalar(_ bits: UInt64) throws(CallError) {
        guard isScalar(bits) else {
            throw .failed("0x\(String(bits, radix: 16)) is not a value of its type")
        }
    }
}
