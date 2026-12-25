import CoreGraphics
import Foundation

/// Deterministic xorshift64* generator so self-tests and flake textures are reproducible.
struct RNG: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545F4914F6CDD1D
    }

    mutating func unit() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }

    mutating func cgUnit() -> CGFloat {
        CGFloat(unit())
    }

    mutating func range(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        a + (b - a) * cgUnit()
    }

    mutating func range(_ a: Float, _ b: Float) -> Float {
        a + (b - a) * Float(unit())
    }

    mutating func range(_ a: Double, _ b: Double) -> Double {
        a + (b - a) * unit()
    }

    mutating func int(_ range: Range<Int>) -> Int {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return range.lowerBound }
        return range.lowerBound + Int(nextUInt64() % UInt64(span))
    }

    mutating func bool(probability: Double = 0.5) -> Bool {
        unit() < probability
    }
}
