import CLaze

/// The rules of a type and of the types inside it (laze `spec/rules.md`). Tasks may share one.
///
/// ```swift
/// let rules = try Rules(Bookstore.bookType)
/// try rules.check(Value(book), work: work) { violation in
///     print(violation.path, violation.rule, violation.message)
/// }
/// ```
@safe
public final class Rules: @unchecked Sendable {
    private let type: LinkedType
    private let raw: OpaquePointer

    /// Loads the rules of `type`, from its package and all that it imports.
    public init(_ type: LinkedType) throws(LoadError) {
        self.type = type
        var error = unsafe laze_error()
        guard let raw = unsafe laze_rules_new(type.linked.schemas.raw, type.raw, &error) else {
            throw LoadError(message: unsafe Failure(&error).message)
        }
        unsafe self.raw = raw
    }

    deinit { unsafe laze_rules_free(raw) }

    /// Checks `value`, which it validates first, in full, and gives `report` each rule that the value
    /// breaks as it is found, in pre-order, depth first (laze `spec/rules.md` Checking).
    ///
    /// An error that `report` throws ends the check, and is thrown as it is. So a caller that wants only the
    /// first violation throws at it. Else the check throws a ``CheckError`` if it did not finish.
    ///
    /// The check works in `work`, an arena apart from that of the value, and clears it. What the check
    /// holds counts toward the max of `work`. One arena for each task serves all its checks.
    ///
    /// - Parameter limits: the steps of the whole check, and the bytes of each rule, or `nil` for
    ///   ``Limits/untrusted(_:)`` of the size of the value.
    /// - Returns: what the check spent: its steps, and the most bytes that one rule built.
    /// - Precondition: `value` is of the rules' type.
    @discardableResult
    public func check(
        _ value: Value, work: Arena, limits: Limits? = nil, _ report: (Violation) throws -> Void
    ) throws -> Spent {
        precondition(value.type == type, "laze: a value of another type than the rules'")
        var spent = laze_spent()
        var error = unsafe laze_error()
        try withoutActuallyEscaping(report) { report in
            var reporter = Reporter(report: report)
            let ok = unsafe value.view.memory.reading { bytes in
                unsafe work.writing { work in
                    withUnsafeMutablePointer(to: &reporter) { reporter in
                        unsafe withRaw(limits) { limits in
                            unsafe laze_check(
                                raw, work, bytes, value.view.offset, limits, reportViolation, reporter, &spent, &error)
                        }
                    }
                }
            }
            if !ok {
                let failure = unsafe Failure(&error)
                throw reporter.failure ?? CheckError(failure, spent: Spent(spent))
            }
        }
        return Spent(spent)
    }
}

/// What takes the violations of a check, with the error that it threw.
private struct Reporter {
    let report: (Violation) throws -> Void
    var failure: (any Error)?
}

/// `laze_on_violation` of a ``Reporter``.
private func reportViolation(
    _ context: UnsafeMutableRawPointer?, _ rule: laze_bytes, _ message: laze_bytes, _ path: laze_bytes
) -> Bool {
    let reporter = unsafe context!.assumingMemoryBound(to: Reporter.self)
    do {
        try unsafe reporter.pointee.report(Violation(rule: String(rule), message: String(message), path: String(path)))
        return true
    } catch {
        unsafe reporter.pointee.failure = error
        return false
    }
}

/// A rule that a value breaks.
public struct Violation: Equatable, Sendable {
    /// The rule's id.
    public let rule: String
    /// The rule's message, or its id if it has none. It is `eval_error` for a rule whose expression failed
    /// to evaluate.
    public let message: String
    /// The RFC 6901 pointer of the value in the JSON of the value checked, such as `/manager/tags/1`. It is
    /// empty for the value checked itself.
    public let path: String
}

/// Why rules or a template set can't be loaded: the program is not valid, is of another version of laze,
/// or names a package that is not given.
public struct LoadError: Error, Equatable, CustomStringConvertible {
    public let message: String

    public var description: String { message }
}

/// Why a check did not finish.
public enum CheckError: Error, Equatable {
    /// The bytes are not a value of the type, so no rule ran.
    case invalid(ValidationError)
    /// The work arena has no room for what the check needs, which says nothing about the value.
    case tooLarge
    /// The check went past a limit, in a rule of the value at `path`, after it spent `spent`.
    case limit(Limit, path: String, spent: Spent)

    /// The limit that stopped the check, if one did.
    public var limit: Limit? {
        if case .limit(let limit, _, _) = self { limit } else { nil }
    }

    fileprivate init(_ failure: Failure, spent: Spent) {
        if let limit = Limit(rawValue: failure.code) {
            self = .limit(limit, path: failure.pointer, spent: spent)
        } else if failure.code == "too_large" {
            self = .tooLarge
        } else {
            self = .invalid(ValidationError(code: failure.code, offset: failure.offset))
        }
    }
}

extension CheckError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalid(let error): "\(error)"
        case .tooLarge: "too_large"
        case .limit(let limit, let path, _): "\(limit.rawValue) at \"\(path)\""
        }
    }
}
