import CLaze

/// The document of a package, which ``build(_:with:)`` compiles.
///
/// ```swift
/// let bookstore = try SchemaDocument(json: text.utf8.span)
/// let linked = try build(bookstore)
/// let book = linked.type(named: "book")!
/// ```
public struct SchemaDocument: Sendable {
    /// The value of `laze:schema#schema`, at ``Arena/reserved``.
    let bytes: [UInt8]
    /// The package, if it is compiled already.
    let linked: Linked?

    /// Reads a document from its JSON text.
    ///
    /// It finds only what decoding does, and ``build(_:with:)`` checks the rest.
    public init(json: Span<UInt8>) throws(CodecError) {
        self.init(try Value(json: json, as: Linked.builtIn[0].type(named: "schema")!, in: Arena()), linked: nil)
    }

    /// The document of a compiled package, such as the `compiled` of generated code.
    public init(of linked: Linked) {
        // A copy of a value fits an arena that has no limit.
        let document = Value(type: Linked.builtIn[0].type(named: "schema")!, view: linked.document)
        self.init(try! document.copy(to: Arena()), linked: linked)
    }

    /// The document that is the first value of its arena.
    private init(_ value: Value, linked: Linked?) {
        bytes = value.view.arena.withBytes { all in
            var bytes: [UInt8] = []
            bytes.append(copying: all)
            return bytes
        }
        self.linked = linked
    }

    private var view: RawView { RawView(arena: Arena(bytes), offset: Arena.reserved) }

    /// The package's name, with its version if it has one.
    public var package: String { String(view.read(8, as: ArenaString.self)) }

    /// The name of each package that the document uses, in the order of its aliases. A name without a
    /// version asks for any version.
    public var uses: [String] {
        view.read(16, as: Option<ArenaMap<ArenaString, ArenaString>>.self).value?.map { String($0.value) } ?? []
    }
}

/// Why a build failed (laze `spec/schema.md` Errors).
public struct BuildError: Error, Equatable {
    /// The specification's code, such as `load` or `unknown_type`.
    public let code: String
    /// The package whose document is at fault.
    public let package: String
    /// The RFC 6901 pointer of the value at fault in the document.
    public let pointer: String
    /// More about the fault, which may be empty.
    public let message: String
}

extension BuildError: CustomStringConvertible {
    public var description: String {
        "\(code) at \"\(package)#\(pointer)\"" + (message.isEmpty ? "" : ": \(message)")
    }
}

/// Compiles the package of `root` with those it uses, whose documents are among `uses` or built in.
/// `laze:schema`, `laze:layout`, `laze:program`, `laze:bundle` and `laze:html` are built in.
///
/// A build does no I/O. To load documents as they are named, read the root, then load each name of its
/// ``SchemaDocument/uses`` that no document has yet, and those of each document loaded in turn. A document that
/// the build does not reach is ignored. A build keeps the highest version named on each compatibility
/// line (laze `spec/schema.md` Build). It fails with the code `load` for a package that `uses` lacks.
public func build(_ root: SchemaDocument, with uses: [SchemaDocument] = []) throws(BuildError) -> Linked {
    // A package that the caller has compiled is itself in the result.
    var known: [String: Linked] = [:]
    for x in Linked.builtIn + Linked.closure((uses + [root]).compactMap(\.linked)) {
        known[x.hash] = x
    }
    let documents = Bytes([root.bytes] + uses.map(\.bytes))
    let report = Report()
    var error = unsafe laze_error()
    let raw = unsafe documents.each.withUnsafeBufferPointer { all in
        unsafe laze_build(all.baseAddress, 1, all.baseAddress! + 1, uses.count, collect, report.context, &error)
    }
    withExtendedLifetime(documents) {}
    if let raw = unsafe raw {
        return unsafe Linked.link(Schemas(raw), known: known).last!
    }
    let failure = unsafe Failure(&error)
    let fault = report.found.last?.fault ?? failure
    throw BuildError(code: fault.code, package: fault.package, pointer: fault.pointer, message: fault.message)
}

/// What a template set writes (laze `spec/template.md` Modes).
public enum Mode: Sendable {
    /// The value of each hole as it is.
    case text
    /// The value of each hole, escaped or filtered for its place in the HTML.
    case html
}

/// A text that holds defines.
public struct TemplateSource: Sendable {
    /// What errors name the source by. It means nothing else.
    public let label: String
    public let text: String

    public init(label: String, text: String) {
        self.label = label
        self.text = text
    }
}

/// An error or a warning of a template set.
public struct Diagnostic: Equatable, Sendable {
    public let isWarning: Bool
    /// The label of the source at fault. It is empty for a fault of a member of the set's package, with
    /// which the message then starts.
    public let label: String
    /// The line and the column in bytes, both from 1, or 0 for a fault of no one place.
    public let line, column: UInt32
    public let message: String
}

extension Diagnostic: CustomStringConvertible {
    /// The diagnostic as `laze check` prints it, such as `page.tmpl:3:7: warning: an unused define`.
    public var description: String {
        (label.isEmpty ? "" : label + (line > 0 ? ":\(line):\(column)" : "") + ": ") + (isWarning ? "warning: " : "") + message
    }
}

/// Why a template set does not compile: each error in it, at least one.
public struct SetError: Error, Equatable {
    public let diagnostics: [Diagnostic]
}

extension SetError: CustomStringConvertible {
    public var description: String { diagnostics.map(\.description).joined(separator: "\n") }
}

/// Compiles the template set of `package` from its sources.
///
/// - Returns: the set's `.laze` file, which ``TemplateSet/init(file:packages:)`` loads, and the warnings of
///   the compile.
public func compile(
    _ sources: [TemplateSource], as mode: Mode, for package: Linked
) throws(SetError) -> (file: [UInt8], warnings: [Diagnostic]) {
    let text = Bytes(sources.flatMap { [Array($0.label.utf8), Array($0.text.utf8)] })
    let each = unsafe stride(from: 0, to: text.each.count, by: 2).map { i in
        unsafe laze_source(label: text.each[i], text: text.each[i + 1])
    }
    let report = Report()
    var file = unsafe laze_bytes()
    var error = unsafe laze_error()
    let ok = each.withUnsafeBufferPointer { each in
        unsafe laze_compile(
            package.schemas.raw, package.place, UInt32(mode == .html ? LAZE_HTML : LAZE_TEXT), each.baseAddress, each.count,
            collect, report.context, &file, &error)
    }
    withExtendedLifetime((package, text)) {}
    let diagnostics = { (all: [(isWarning: Bool, fault: Failure)]) in
        all.map { x in
            Diagnostic(isWarning: x.isWarning, label: x.fault.label, line: x.fault.line, column: x.fault.column, message: x.fault.message)
        }
    }
    guard ok else {
        let failure = unsafe Failure(&error)
        throw SetError(diagnostics: diagnostics(report.found.isEmpty ? [(false, failure)] : report.found))
    }
    defer { unsafe laze_free(file) }
    return (unsafe Array(UnsafeBufferPointer(start: file.ptr, count: file.len)), diagnostics(report.found))
}

/// The errors and warnings that a call of C reports.
private final class Report {
    var found: [(isWarning: Bool, fault: Failure)] = []
    var context: UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(self).toOpaque() }
}

/// Adds a diagnostic to the ``Report`` that `context` points to.
private func collect(_ context: UnsafeMutableRawPointer?, _ isWarning: Bool, _ e: UnsafePointer<laze_error>?) -> Bool {
    unsafe Unmanaged<Report>.fromOpaque(context!).takeUnretainedValue().found.append((isWarning, Failure(e!.pointee)))
    return true
}
