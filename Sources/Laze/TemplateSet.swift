import CLaze

/// A compiled template set, linked to the packages that its program names (laze `spec/template.md`). Tasks and
/// instances may share one.
///
/// ```swift
/// let set = try TemplateSet(file: file, packages: [Pages.compiled])
/// let instance = try set.instantiate(with: [Pages.LinksImplementation(shop)])
/// let pages = try Pages.PagesClient(instance.export(named: "pages")!)
/// try pages.book(book: book, out: { page.append(copying: $0) }, reports: { _ in }, call)
/// ```
@safe
public final class TemplateSet: @unchecked Sendable {
    private let raw: OpaquePointer
    /// The file and the packages, which C reads in place.
    private let file: Bytes
    private let schemas: Schemas
    private let packages: [Linked]

    /// Loads the `.laze` file of a set, which ``compile(_:as:for:)`` gives, with the packages it names and all
    /// they reach. `packages` may hold more, in any order.
    ///
    /// The program is trusted to be what a compile gave. Load only files that you compiled, or whose source you
    /// trust.
    public init(file: [UInt8], packages: [Linked]) throws(LoadError) {
        self.file = Bytes([file])
        self.packages = Linked.closure(packages)
        schemas = Schemas(linking: packages)
        var error = unsafe laze_error()
        guard let raw = unsafe laze_set_new(self.file.each[0], schemas.raw, &error) else {
            throw LoadError(message: unsafe Failure(&error).message)
        }
        unsafe self.raw = raw
    }

    deinit { unsafe laze_set_free(raw) }

    /// The interfaces that it imports and uses. ``instantiate(with:)`` takes an implementation of each.
    public var imports: [Interface] { unsafe interfaces(laze_set_imports) }

    /// The interfaces that its world exports, which ``Instance/export(named:)`` gives.
    public var exports: [Interface] { unsafe interfaces(laze_set_exports) }

    private func interfaces(
        _ list: (OpaquePointer?, UnsafeMutablePointer<Int>?) -> UnsafePointer<laze_interface_ref>?
    ) -> [Interface] {
        var count = 0
        let start = unsafe list(raw, &count)
        return unsafe UnsafeBufferPointer(start: start, count: count).map {
            Interface(linked: packages[Int($0.schema)], index: $0.index)
        }
    }

    /// Links the set to an implementation of each of its ``imports``, in any order, then reads each value that it
    /// uses once.
    public func instantiate(with implementations: [any Implementation]) throws(InstantiateError) -> Instance {
        let hosts = implementations.map { $0 is Export ? nil : Host($0) }
        let all = unsafe zip(implementations, hosts).map { unsafe $1?.raw ?? ($0 as! Export).implementation }
        var error = unsafe laze_error()
        let raw = all.withUnsafeBufferPointer { unsafe laze_instance_new(raw, $0.baseAddress, $0.count, &error) }
        guard let raw = unsafe raw else {
            throw InstantiateError(unsafe Failure(&error))
        }
        return unsafe Instance(raw, set: self, keeping: (implementations, hosts))
    }
}

/// Why a template set can't be linked to implementations.
public enum InstantiateError: Error {
    case bind(BindError)
    /// The value of this name, such as `site.title`, failed or is not valid.
    case value(String, CallError)

    fileprivate init(_ failure: Failure) {
        let names = failure.pointer.split(separator: "/").map(String.init)
        self = if let code = BindError.Code(rawValue: failure.code) {
            .bind(BindError(code: code, package: failure.package, interface: names[0], member: names.count > 1 ? names[1] : nil))
        } else {
            .value(names.joined(separator: "."), CallError(failure, refusal: nil))
        }
    }
}

extension InstantiateError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .bind(let error): "\(error)"
        case .value(let name, let error): "the value \(name): \(error)"
        }
    }
}

/// A ``TemplateSet`` with an implementation of each interface that it imports, and the values it read of them.
/// Tasks may share one, and render it at once.
@safe
public final class Instance: @unchecked Sendable {
    fileprivate let raw: OpaquePointer
    private let set: TemplateSet
    /// The implementations and what C calls them by.
    private let kept: ([any Implementation], [Host?])

    fileprivate init(_ raw: OpaquePointer, set: TemplateSet, keeping kept: ([any Implementation], [Host?])) {
        unsafe self.raw = raw
        self.set = set
        self.kept = kept
    }

    deinit { unsafe laze_instance_free(raw) }

    /// The interface `name` of the set's package, or `nil` if its world does not export it.
    public func export(named name: String) -> Export? {
        guard let raw = unsafe name.withLazeBytes({ unsafe laze_instance_export(raw, $0) }),
            let interface = set.exports.first(where: { $0.name == name })
        else { return nil }
        return unsafe Export(instance: self, raw: raw, interface: interface)
    }
}

/// An interface that an instance exports. A call of a func renders it.
///
/// The client that `laze gen` writes for the interface takes one. Another set that imports the interface can be
/// linked to it. Code without a client renders a func by its index:
///
/// ```swift
/// let page = instance.export(named: "page")!
/// let main = page.interface.member(named: "main")!
/// try page.render(main, [.value(book.view), .sink { out.append(copying: $0) }], call)
/// ```
@safe
public struct Export: Implementation, @unchecked Sendable {
    /// Keeps `raw`.
    private let instance: Instance
    private let raw: OpaquePointer
    public let interface: Interface

    fileprivate init(instance: Instance, raw: OpaquePointer, interface: Interface) {
        self.instance = instance
        unsafe self.raw = raw
        self.interface = interface
    }

    fileprivate var implementation: laze_implementation { unsafe laze_export_implementation(raw) }

    public var height: UInt32 { unsafe implementation.height }

    /// Renders the func `member` of ``interface`` with `arguments`, one for each of its params.
    ///
    /// The last are the set's sinks: one of the output, and for a set that writes HTML one of the reports, each a
    /// `laze:html#report`. A render that fails has written a part of its output, which the caller discards. The
    /// render works in `call.out`, which it empties first.
    public func render(_ member: UInt32, _ arguments: [Argument], _ call: Call) throws(CallError) {
        call.clear()
        try run(member, arguments, call)
    }

    public func call(_ member: UInt32, _ arguments: [Argument], _ call: Call) throws -> UInt64 {
        try run(member, arguments, call)
        return 0
    }

    private func run(_ member: UInt32, _ arguments: [Argument], _ call: Call) throws(CallError) {
        var spent = laze_spent()
        var error = unsafe laze_error()
        let ok = unsafe call.ports.give(arguments) { arguments, count in
            unsafe call.out.writing { work in
                unsafe withRaw(call.limits) { limits in
                    unsafe laze_render(raw, member, arguments, count, work, limits, &spent, &error)
                }
            }
        }
        call.spent = Spent(spent)
        let refusal = call.ports.takeFailure()
        if !ok {
            throw CallError(unsafe Failure(&error), refusal: refusal)
        }
    }
}

extension CallError {
    /// The error of C, or the one that a sink or a source of the caller threw if it stopped the call.
    fileprivate init(_ failure: Failure, refusal: (any Error)?) {
        let limit = Limit(rawValue: failure.code)
        self = switch failure.code {
        case "too_large": .tooLarge
        case "busy": .busy
        case "refused": refusal.map(CallError.refused) ?? .failed("a sink or a source refused")
        case "template", Limit.cost.rawValue, Limit.memory.rawValue:
            .render(RenderError(
                label: failure.label, line: failure.line, column: failure.column,
                message: limit?.rawValue ?? failure.message, limit: limit))
        default: .failed(failure.message)
        }
    }
}

/// Why a render failed, and where.
public struct RenderError: Error, Equatable {
    /// The label of the source.
    public let label: String
    /// The line, and the column in bytes, both from 1. They are 0 for an error of no place, such as an argument
    /// that is not valid.
    public let line, column: UInt32
    /// The error, which is the limit's name if a limit stopped the render.
    public let message: String
    /// The limit that stopped the render, if one did.
    public let limit: Limit?
}

extension RenderError: CustomStringConvertible {
    public var description: String { line == 0 ? message : "\(label):\(line):\(column): \(message)" }
}
