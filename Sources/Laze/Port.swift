import CLaze

/// A sink or a source of Swift that C calls, with the error that it threw.
final class Port {
    var argument: Argument
    var failure: (any Error)?
    /// The value that a sink of values takes.
    private lazy var lent = unsafe Arena(lent: laze_bytes())

    init(_ argument: Argument) { self.argument = argument }

    /// The context that ``writePort``, ``putPort`` and ``readPort`` take, valid while this lives.
    var context: UnsafeMutableRawPointer { unsafe Unmanaged.passUnretained(self).toOpaque() }

    fileprivate static func at(_ context: UnsafeMutableRawPointer?) -> Port {
        unsafe Unmanaged<Port>.fromOpaque(context!).takeUnretainedValue()
    }

    fileprivate func put(_ memory: laze_bytes, _ offset: UInt32) throws {
        unsafe lent.lend(memory)
        defer { unsafe lent.lend(laze_bytes()) }
        try argument._values(RawView(arena: lent, offset: offset))
    }

    /// Runs `body`, and keeps its error.
    fileprivate func keep(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            failure = error
            return false
        }
    }
}

/// `laze_write` of a ``Port``.
func writePort(_ context: UnsafeMutableRawPointer?, _ start: UnsafePointer<UInt8>?, _ count: Int) -> Bool {
    let port = unsafe Port.at(context)
    return port.keep { unsafe try port.argument._sink(UnsafeBufferPointer(start: start, count: count).span) }
}

/// `laze_put` of a ``Port``.
func putPort(_ context: UnsafeMutableRawPointer?, _ memory: laze_bytes, _ offset: UInt32) -> Bool {
    let port = unsafe Port.at(context)
    return port.keep { unsafe try port.put(memory, offset) }
}

/// `laze_read` of a ``Port``.
func readPort(_ context: UnsafeMutableRawPointer?, _ buffer: UnsafeMutablePointer<UInt8>?, _ count: Int) -> Int {
    let port = unsafe Port.at(context)
    var read = -1
    _ = port.keep {
        var span = unsafe UnsafeMutableBufferPointer(start: buffer, count: count).mutableSpan
        read = try port.argument._source(&span)
    }
    return read
}

/// The arguments of a render as C reads them, whose buffers the next render uses again.
@safe
final class Ports {
    private var ports: [Port] = []
    private var raw: [laze_arg] = unsafe []
    private var held: [Arena] = []

    /// Calls `body` with `arguments`, whose arenas can't change until it returns.
    func give<R>(_ arguments: [Argument], _ body: (UnsafeMutablePointer<laze_arg>?, Int) -> R) -> R {
        for (i, argument) in arguments.enumerated() {
            if i == ports.count {
                ports.append(Port(argument))
            }
            unsafe raw.append(give(argument, to: ports[i]))
        }
        defer {
            for (i, _) in arguments.enumerated() {
                ports[i].argument = .scalar(0)
            }
            unsafe raw.removeAll(keepingCapacity: true)
            held.forEach { $0.release() }
            held.removeAll(keepingCapacity: true)
        }
        return unsafe raw.withUnsafeMutableBufferPointer { unsafe body($0.baseAddress, $0.count) }
    }

    /// Takes the error that a sink or a source threw, if one did.
    func takeFailure() -> (any Error)? {
        var failure: (any Error)?
        for port in ports {
            failure = failure ?? port.failure
            port.failure = nil
        }
        return failure
    }

    private func give(_ argument: Argument, to port: Port) -> laze_arg {
        var raw = unsafe laze_arg()
        func bytes(_ kind: Int, _ arena: Arena, _ offset: UInt32, _ count: UInt32) {
            hold(arena)
            let start = unsafe arena.pointer(offset, count).assumingMemoryBound(to: UInt8.self)
            unsafe (raw.kind, raw.bytes) = (UInt32(kind), laze_bytes(ptr: start, len: Int(count)))
        }
        switch argument {
        case .scalar(let bits):
            unsafe raw.bits = bits
        case .text(let text):
            bytes(LAZE_STRING, text.arena, text.offset, text.length)
        case .bytes(let list):
            bytes(LAZE_LIST_U8, list._first.memory, list._first.offset, list._count)
        case .value(let view):
            hold(view.memory)
            unsafe (raw.kind, raw.bytes, raw.offset) = (UInt32(LAZE_VALUE), view.memory.bytes, view.offset)
        case .sink:
            unsafe (raw.kind, raw.write) = (UInt32(LAZE_SINK), writePort)
        case .values:
            unsafe (raw.kind, raw.put) = (UInt32(LAZE_VALUES), putPort)
        case .source:
            unsafe (raw.kind, raw.read) = (UInt32(LAZE_SOURCE), readPort)
        }
        port.argument = argument
        unsafe raw.ctx = port.context
        return unsafe raw
    }

    private func hold(_ arena: Arena) {
        arena.hold()
        held.append(arena)
    }
}
