import CLaze
import Synchronization

/// An implementation in Swift that C calls. Any thread may.
final class Host: Sendable {
    let implementation: any Implementation
    let interface: Interface
    /// The calls that no thread is in.
    private let calls = Mutex<[HostCall]>([])

    init(_ implementation: any Implementation) {
        self.implementation = implementation
        interface = implementation.interface
    }

    /// The implementation as C takes it, valid while this lives.
    var raw: laze_implementation {
        unsafe laze_implementation(
            schemas: interface.linked.schemas.raw, schema: interface.linked.place, interface: interface.index,
            height: implementation.height, call: callHost, ctx: Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func call(_ member: UInt32, _ arguments: UnsafeMutableBufferPointer<laze_arg>, _ raw: inout laze_call) -> UInt32 {
        let call = calls.withLock { $0.popLast() } ?? HostCall()
        defer { calls.withLock { $0.append(call) } }
        return unsafe call.run(implementation, member, arguments, &raw)
    }
}

/// `call` of a `laze_implementation` whose `ctx` is a ``Host``.
private func callHost(
    _ context: UnsafeMutableRawPointer?, _ member: UInt32, _ arguments: UnsafeMutablePointer<laze_arg>?, _ count: Int,
    _ call: UnsafeMutablePointer<laze_call>?
) -> UInt32 {
    unsafe Unmanaged<Host>.fromOpaque(context!).takeUnretainedValue()
        .call(member, UnsafeMutableBufferPointer(start: arguments, count: count), &call!.pointee)
}

/// A call that C makes of an implementation. It is used again, by one thread at a time.
private final class HostCall: @unchecked Sendable {
    private let call = unsafe Call(out: Arena(lent: laze_bytes()))
    private var lent: [LentArgument] = []
    private var arguments: [Argument] = []

    func run(
        _ implementation: any Implementation, _ member: UInt32, _ given: UnsafeMutableBufferPointer<laze_arg>, _ raw: inout laze_call
    ) -> UInt32 {
        while lent.count < given.count {
            lent.append(LentArgument())
        }
        for i in given.indices {
            arguments.append(unsafe lent[i].take(given[i]))
        }
        let limits = unsafe raw.limits?.pointee
        call.limits = limits.map { Limits(steps: $0.steps, bytes: $0.bytes, output: $0.output, depth: $0.depth) }
        call.spent = Spent()
        unsafe call.out.wrap(raw.out)
        defer {
            arguments.removeAll(keepingCapacity: true)
            for i in given.indices {
                lent[i].drop()
            }
            unsafe call.out.lend(laze_bytes())
        }
        var status = LAZE_OK
        do {
            unsafe raw.bits = try implementation.call(member, arguments, call)
        } catch {
            var message: String?
            (status, message) = Self.status(error)
            if let message {
                // C reads the message in the arena after the call.
                call.out.clear()
                if let text = try? ArenaString(message, in: call.out) {
                    unsafe raw.message = laze_bytes(ptr: call.out.bytes.ptr + Int(text.offset), len: text.count)
                } else {
                    status = LAZE_TOO_LARGE
                }
            }
        }
        unsafe raw.spent = laze_spent(steps: call.spent.steps, bytes: call.spent.bytes)
        return UInt32(status)
    }

    /// How C says that a call failed, with a message for `LAZE_FAILED`.
    private static func status(_ error: any Error) -> (Int, String?) {
        switch error {
        case is TooLargeError, CallError.tooLarge: (LAZE_TOO_LARGE, nil)
        case CallError.busy: (LAZE_BUSY, nil)
        case CallError.refused: (LAZE_REFUSED, nil)
        case CallError.failed(let message): (LAZE_FAILED, message)
        case CallError.render(let error):
            switch error.limit {
            case .cost: (LAZE_COST_LIMIT, nil)
            case .memory: (LAZE_MEMORY_LIMIT, nil)
            case nil: (LAZE_FAILED, "\(error)")
            }
        default: (LAZE_FAILED, "\(error)")
        }
    }
}

/// An argument that C lends for a call. Its closures trap after it.
@safe
private final class LentArgument {
    private var raw = unsafe laze_arg()
    private let arena = unsafe Arena(lent: laze_bytes())

    private lazy var sink: Sink = { [unowned self] bytes in
        guard let write = unsafe raw.write else { preconditionFailure("laze: a sink after its call") }
        let ok = bytes.withUnsafeBufferPointer { unsafe write(raw.ctx, $0.baseAddress, $0.count) }
        if !ok { throw CallError.refused(Refusal()) }
    }

    private lazy var values: ValueSink = { [unowned self] value in
        guard let put = unsafe raw.put else { preconditionFailure("laze: a sink after its call") }
        let ok = unsafe value.memory.reading { unsafe put(raw.ctx, $0, value.offset) }
        if !ok { throw CallError.refused(Refusal()) }
    }

    private lazy var source: Source = { [unowned self] span in
        guard let read = unsafe raw.read else { preconditionFailure("laze: a source after its call") }
        let count = span.withUnsafeMutableBufferPointer { unsafe read(raw.ctx, $0.baseAddress, $0.count) }
        if count < 0 { throw CallError.refused(Refusal()) }
        return count
    }

    func take(_ raw: laze_arg) -> Argument {
        unsafe self.raw = raw
        unsafe arena.lend(raw.bytes)
        switch Int(unsafe raw.kind) {
        case LAZE_SCALAR: return .scalar(unsafe raw.bits)
        case LAZE_STRING: return .text(ArenaString(arena: arena, offset: 0, length: arena.count))
        case LAZE_LIST_U8: return .bytes(ArenaList(_first: RawView(arena: arena, offset: 0), _count: arena.count))
        case LAZE_VALUE: return .value(RawView(arena: arena, offset: unsafe raw.offset))
        case LAZE_SINK: return .sink(sink)
        case LAZE_VALUES: return .values(values)
        default: return .source(source)
        }
    }

    func drop() {
        unsafe raw = laze_arg()
        unsafe arena.lend(laze_bytes())
    }
}

/// What a sink or a source of another caller throws. That caller keeps its own error.
private struct Refusal: Error {}
