/// A process-independent hash used for sampling decisions.
///
/// Swift's `Hasher` is randomly seeded per process, so a sampler built on it
/// would keep a *different* subset of traces on every launch and every device.
/// That breaks two things this package depends on: a retried upload must make
/// the same keep/drop decision, and the server must be able to recompute the
/// decision from the trace id alone. FNV-1a (64-bit) followed by a MurmurHash3
/// finalizer is tiny, deterministic and evenly distributed for short ASCII ids,
/// which is all it is used for here. It is not a cryptographic hash: a client
/// that controls its own ids can choose ids that are always head-sampled.
public enum StableHash {
    static let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    static let prime: UInt64 = 0x0000_0100_0000_01b3

    /// FNV-1a 64-bit over the UTF-8 bytes of `string`.
    public static func fnv1a64(_ string: String) -> UInt64 {
        var hash = offsetBasis
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime // wrapping multiply is the algorithm, not an overflow bug
        }
        return hash
    }

    /// MurmurHash3's 64-bit finalizer. FNV-1a alone mixes its *high* bits
    /// poorly for short ids that differ only in their last characters
    /// (`trace-1`, `trace-2`, ...): thresholding raw FNV output kept ~14% of
    /// traces at a 10% head rate in this package's own tests. The finalizer
    /// fixes the avalanche without giving up determinism.
    public static func mix64(_ value: UInt64) -> UInt64 {
        var z = value
        z = (z ^ (z >> 33)) &* 0xff51_afd7_ed55_8ccd
        z = (z ^ (z >> 33)) &* 0xc4ce_b9fe_1a85_ec53
        return z ^ (z >> 33)
    }

    /// The sampling hash: `mix64(fnv1a64(string))`.
    public static func hash64(_ string: String) -> UInt64 {
        mix64(fnv1a64(string))
    }

    /// Maps `string` to a uniform value in `[0, 1)` using the top 53 bits of
    /// `hash64` (the full precision of a `Double` mantissa).
    public static func unitInterval(_ string: String) -> Double {
        Double(hash64(string) >> 11) / 9_007_199_254_740_992.0 // 2^53
    }
}

/// A small seeded PRNG (SplitMix64) so replays and tests are reproducible.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state = state &+ 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// Uniform `Double` in `[0, 1)`.
    public mutating func nextUnit() -> Double {
        Double(next() >> 11) / 9_007_199_254_740_992.0
    }
}
