/// Saturating integer helpers.
///
/// Every counter in this package goes through these instead of `+` / `*`, so a
/// long-running process (or a hostile input) can pin a counter at `Int.max`
/// but can never trap. Ceilings are derived from `Int.max`, never a 64-bit
/// literal, so the same code is correct where `Int` is 32 bits wide.
extension Int {
    /// `self + other`, clamped to `Int.min ... Int.max` instead of trapping.
    @inlinable
    public func saturatingAdd(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        guard overflow else { return result }
        return other > 0 ? .max : .min
    }

    /// `self * other`, clamped to `Int.min ... Int.max` instead of trapping.
    @inlinable
    public func saturatingMultiply(_ other: Int) -> Int {
        let (result, overflow) = multipliedReportingOverflow(by: other)
        guard overflow else { return result }
        return (self < 0) == (other < 0) ? .max : .min
    }
}

extension Double {
    /// Clamps to `0 ... 1`; NaN maps to `0` (fail closed: "never" rather than "always").
    @inlinable
    var clampedUnit: Double {
        guard isFinite else { return self == .infinity ? 1 : 0 }
        return Swift.min(1, Swift.max(0, self))
    }
}
