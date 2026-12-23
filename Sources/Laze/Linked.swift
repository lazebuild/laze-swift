import CLaze

/// A compiled package, linked to the packages it uses: its document, layout and rules, read in place
/// from its `.laze` file (laze `spec/bundle.md`).
///
/// A `Linked` comes from generated code, or from ``build(_:with:)``. It is immutable, so any number of
/// tasks may share one.
public final class Linked: Sendable {
    /// The package's name, with its version if it has one.
    public let package: String
    /// The package's identity: `sha256:` and the hex of the hash of its document and of those it uses
    /// (laze `spec/schema.md` Hash).
    public let hash: String
    /// The package of each `$use` entry, in alias order.
    public let imports: [Linked]

    /// The list that C has the package in, and its place there.
    let schemas: Schemas
    let place: UInt32
    /// Where the nodes of its layout start in its file.
    let nodes: UInt32

    /// Links the `.laze` file `file` to the package of each of its `$use` entries, in alias order.
    ///
    /// The file is trusted, as one that generated code embeds is. Link only files that a laze compiler
    /// wrote.
    ///
    /// - Precondition: `file` is a compiled schema of this version of laze.
    public convenience init(file: [UInt8], imports: [Linked]) {
        let schemas = Schemas(linking: imports, and: file)
        let place = UInt32(schemas.count - 1)
        precondition(
            [8, 12, 16].allSatisfy { schemas.file(place).load($0) != 0 as UInt32 },
            "laze: a .laze file without a document, a layout or a program")
        self.init(schemas, place, imports: imports)
    }

    /// The package at `place` of a list.
    init(_ schemas: Schemas, _ place: UInt32, imports: [Linked]) {
        self.schemas = schemas
        self.place = place
        self.imports = imports
        let file = schemas.file(place)
        nodes = file.at(file.load(12)).load(8)
        hash = String(file.read(20, as: ArenaString.self))
        package = String(file.at(file.load(8)).read(8, as: ArenaString.self))
    }

    /// Links the packages of a list that C made. One whose hash is in `known` is that one.
    static func link(_ schemas: Schemas, known: [String: Linked]) -> [Linked] {
        var linked: [Linked] = []
        for place in 0..<UInt32(schemas.count) {
            let next = Linked(schemas, place, imports: schemas.imports(place).map { linked[Int($0)] })
            linked.append(known[next.hash] ?? next)
        }
        return linked
    }

    /// The packages that every build has: `laze:schema`, `laze:layout`, `laze:program`, `laze:bundle` and
    /// `laze:html`.
    static let builtIn = unsafe link(Schemas(laze_built_in()), known: [:])

    /// Some packages and all that they reach, each once and after those it imports.
    static func closure(_ packages: [Linked]) -> [Linked] {
        var seen = Set<String>()
        var all: [Linked] = []
        // Each package on the way to the one that is next, and how many of its imports are done.
        var path: [(package: Linked, done: Int)] = []
        for root in packages where seen.insert(root.hash).inserted {
            path.append((root, 0))
            while let (package, done) = path.last {
                if done == package.imports.count {
                    all.append(package)
                    path.removeLast()
                    continue
                }
                path[path.count - 1].done += 1
                if seen.insert(package.imports[done].hash).inserted {
                    path.append((package.imports[done], 0))
                }
            }
        }
        return all
    }

    /// The start of the package's `.laze` file, which no one writes to.
    var view: RawView { schemas.file(place) }
    var document: RawView { view.at(view.load(8)) }
    var layout: RawView { view.at(view.load(12)) }

    /// The package's `.laze` file, which ``init(file:imports:)`` takes.
    public var file: [UInt8] {
        view.arena.withBytes { bytes in
            var file: [UInt8] = []
            file.append(copying: bytes)
            return file
        }
    }

    /// The type declared as `name`, or `nil` if there is none.
    public func type(named name: String) -> LinkedType? {
        guard let index = unsafe schemas.find(name, place, laze_find) else { return nil }
        let type = LinkedType(linked: self, index: index)
        return type.node.kind.isType ? type : nil
    }

    /// The layout hash of the type declared as `name`, 32 bytes, or `nil` if there is none.
    ///
    /// Two types with equal layout hashes, of one package or two, have the same layout and the same names
    /// of fields, cases and flags, so the bytes of a value of one can be read as the other. Their rules
    /// may differ (laze `spec/layout.md` Layout hash).
    public func layoutHash(of name: String) -> [UInt8]? {
        type(named: name).map { Array(layout.read(16, as: ArenaList<FixedList<32, UInt8>>.self)[Int($0.index)]) }
    }

    /// The interface declared as `name`, or `nil` if there is none.
    public func interface(named name: String) -> Interface? {
        unsafe schemas.find(name, place, laze_find_interface).map { Interface(linked: self, index: $0) }
    }
}

/// A list of compiled packages that C has loaded, with the files that it reads. What C makes from the list
/// reads them too, so it is kept beside a `Schemas`.
@safe
final class Schemas: @unchecked Sendable {
    let raw: OpaquePointer
    let count: Int
    /// The file of each package.
    private let files: [Arena]
    /// The places of the imports of all, and the files that this owns, with the lists that own the others.
    private let places: UnsafeMutableBufferPointer<UInt32>
    private let own: Bytes
    private let others: [Schemas]

    /// Takes a list that C made.
    convenience init(_ raw: OpaquePointer) {
        unsafe self.init(raw, places: .allocate(capacity: 0), own: Bytes([]), others: [])
    }

    private init(_ raw: OpaquePointer, places: UnsafeMutableBufferPointer<UInt32>, own: Bytes, others: [Schemas]) {
        unsafe self.places = places
        unsafe self.raw = raw
        self.own = own
        self.others = others
        count = unsafe laze_schemas_len(raw)
        files = (0..<UInt32(count)).map { unsafe Arena(lent: laze_schemas_at(raw, $0).file) }
    }

    /// Loads some packages and all that they reach, and then the package of `file` if it is given, which
    /// imports `packages`.
    convenience init(linking packages: [Linked], and file: [UInt8]? = nil) {
        let closure = Linked.closure(packages)
        let places = Dictionary(uniqueKeysWithValues: closure.enumerated().map { ($1.hash, UInt32($0)) })
        let own = Bytes(file.map { [$0] } ?? [])
        // The places of the imports of each package, one after another.
        let lists = closure.map(\.imports) + (file == nil ? [] : [packages])
        let all = lists.joined().map { places[$0.hash]! }
        let imports = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: all.count)
        _ = unsafe imports.initialize(from: all)
        let files = unsafe closure.map { unsafe laze_schemas_at($0.schemas.raw, $0.place).file } + own.each
        var start = 0
        let list = unsafe zip(files, lists).map { file, list in
            defer { start += list.count }
            return unsafe laze_linked(file: file, imports: imports.baseAddress.map { unsafe $0 + start }, n: list.count)
        }
        var error = unsafe laze_error()
        let raw = unsafe laze_load(list, list.count, &error)
        guard let raw = unsafe raw else {
            preconditionFailure("laze: \(unsafe Failure(&error).message): run laze gen again")
        }
        unsafe self.init(raw, places: imports, own: own, others: closure.map(\.schemas))
    }

    deinit {
        unsafe laze_schemas_free(raw)
        unsafe places.deallocate()
    }

    /// The start of the file of a package.
    func file(_ place: UInt32) -> RawView { RawView(arena: files[Int(place)], offset: 0) }

    /// The place of each import of a package.
    func imports(_ place: UInt32) -> [UInt32] {
        let linked = unsafe laze_schemas_at(raw, place)
        return unsafe Array(UnsafeBufferPointer(start: linked.imports, count: linked.n))
    }

    /// The index that C finds for `name` in a package, or `nil`.
    func find(_ name: String, _ place: UInt32, _ find: (OpaquePointer?, UInt32, laze_bytes) -> UInt32) -> UInt32? {
        let index = unsafe name.withLazeBytes { unsafe find(raw, place, $0) }
        return index == .max ? nil : index
    }
}

/// Copies of some byte strings, for C to read while this lives.
@safe
final class Bytes {
    private let buffer: UnsafeMutableBufferPointer<UInt8>
    let each: [laze_bytes]

    init(_ all: [[UInt8]]) {
        unsafe buffer = .allocate(capacity: all.reduce(1) { $0 + $1.count })
        var each: [laze_bytes] = unsafe []
        var at = 0
        for x in all {
            let part = unsafe buffer.extracting(at..<at + x.count)
            _ = unsafe part.initialize(from: x)
            unsafe each.append(laze_bytes(ptr: buffer.baseAddress! + at, len: x.count))
            at += x.count
        }
        unsafe self.each = each
    }

    deinit { unsafe buffer.deallocate() }
}

/// An error of C with its strings copied.
struct Failure {
    let code, package, label, pointer, message: String
    let line, column, offset: UInt32

    init(_ e: laze_error) {
        code = unsafe String(e.code)
        package = unsafe String(e.package)
        label = unsafe String(e.label)
        pointer = unsafe String(e.pointer)
        message = unsafe String(e.message)
        (line, column, offset) = unsafe (e.line, e.col, e.offset)
    }

    /// Copies the error of a call that failed, and frees it.
    init(_ e: inout laze_error) {
        unsafe self.init(e)
        unsafe laze_error_free(&e)
    }
}

extension String {
    /// A copy of the UTF-8 text of C.
    init(_ bytes: laze_bytes) {
        self = unsafe String(decoding: UnsafeBufferPointer(start: bytes.ptr, count: bytes.len), as: UTF8.self)
    }

    /// Calls `body` with the string's UTF-8 as C reads it.
    func withLazeBytes<R>(_ body: (laze_bytes) -> R) -> R {
        utf8Span.span.withUnsafeBufferPointer { unsafe body(laze_bytes(ptr: $0.baseAddress, len: $0.count)) }
    }
}
