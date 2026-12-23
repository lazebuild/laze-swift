import CLaze

/// What a render or a check may spend (laze `spec/template.md` Cost). A run past a limit stops there.
///
/// A check takes only `steps`, for all of it, and `bytes`, for each of its rules.
public struct Limits: Equatable, Sendable {
    /// The most steps, a measure of work that is the same on every machine: the instructions a program
    /// runs, and what they pay for the values they read, write and copy.
    public var steps: UInt64
    /// The most bytes of the values that a run builds. Before a render runs, it also bounds the bytes
    /// that each argument spans. A run counts a larger limit as ``maxBytes``.
    public var bytes: UInt64
    /// The most bytes of a render's output.
    public var output: UInt32
    /// How deeply a render's define calls nest, counting the export it starts at. At most ``maxDepth``.
    public var depth: UInt32

    /// The most that ``bytes`` counts as.
    public static let maxBytes: UInt64 = 1 << 28
    /// The most that ``depth`` may be.
    public static let maxDepth: UInt32 = 256

    public init(steps: UInt64, bytes: UInt64, output: UInt32, depth: UInt32) {
        self.steps = steps
        self.bytes = bytes
        self.output = output
        self.depth = depth
    }

    /// The limits for `size` bytes of values from an untrusted sender: 2^20 steps and 2^6 more for each
    /// byte, 2^20 bytes and 2^4 more for each byte up to ``maxBytes``, 2^24 bytes of output, and a depth
    /// of 64.
    public static func untrusted(_ size: UInt64) -> Limits {
        let scaled = { (n: UInt64) in
            let (product, over) = size.multipliedReportingOverflow(by: n)
            let (sum, more) = product.addingReportingOverflow(1 << 20)
            return over || more ? UInt64.max : sum
        }
        return Limits(steps: scaled(1 << 6), bytes: min(scaled(1 << 4), maxBytes), output: 1 << 24, depth: 64)
    }
}

/// What a run spent of its ``Limits``.
public struct Spent: Equatable, Sendable {
    /// The steps it took.
    public var steps: UInt64
    /// The bytes of the values it built. A check's are the most that one rule built.
    public var bytes: UInt64

    public init(steps: UInt64 = 0, bytes: UInt64 = 0) {
        self.steps = steps
        self.bytes = bytes
    }
}

/// The limit that stopped a run. ``CheckError``, ``RenderError`` and ``CallError`` each have it as `limit`.
///
/// A value whose check or render stops at a limit takes too much work, and is not at fault otherwise.
public enum Limit: String, Error {
    /// ``Limits/steps``.
    case cost = "cost_limit"
    /// ``Limits/bytes``.
    case memory = "memory_limit"
}

/// Calls `body` with the limits as C reads them, or a null for `nil`.
func withRaw<R>(_ limits: Limits?, _ body: (UnsafePointer<laze_limits>?) -> R) -> R {
    guard let limits else { return body(nil) }
    let raw = laze_limits(steps: limits.steps, bytes: limits.bytes, output: limits.output, depth: limits.depth)
    return withUnsafePointer(to: raw) { unsafe body($0) }
}

extension Spent {
    init(_ raw: laze_spent) { self.init(steps: raw.steps, bytes: raw.bytes) }
}
