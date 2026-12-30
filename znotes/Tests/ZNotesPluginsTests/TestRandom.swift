import Foundation

/// Random data of a test: different in every run, the same with the same `ZNOTES_SEED` (SplitMix64). Every generator prints the
/// value, so it is above a failure in the log; `scripts/retry_tests.py` gives the second try the same one.
struct TestRandom: RandomNumberGenerator {
    /// Below 2⁴⁰ if it is not set: tests add numbers of runs to it.
    let seed: UInt64
    private var state: UInt64

    init() {
        seed = ProcessInfo.processInfo.environment["ZNOTES_SEED"].flatMap(UInt64.init) ?? .random(in: 0..<1 << 40)
        state = seed
        // Where XCTest writes, and at once: a crash loses nothing.
        FileHandle.standardError.write(Data("random data: ZNOTES_SEED=\(seed)\n".utf8))
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
