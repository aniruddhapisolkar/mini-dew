/// IEEE 754 binary16 for the drawing that copies RenderBox's half-precision arithmetic (the New Page gradient, the card
/// shadow), which must give the same bytes on every Mac: Swift's `Float16` on Apple silicon, and `SoftHalf` on Intel
/// Macs, where `Float16` isn't available. The two chips run different code for it; HalfTests compares `SoftHalf` with
/// `Float16` on Apple silicon, so the bytes are the same on both.
#if arch(arm64)
public typealias Half = Float16
#else
public typealias Half = SoftHalf
#endif

/// IEEE 754 binary16, in software: `Half` on Intel Macs. Every conversion rounds to nearest, ties to even, as
/// `Float16`'s do on Apple silicon, bit for bit (HalfTests compares the two there); a NaN stays a NaN, made quiet, with
/// its payload's top bits.
///
/// Only what that drawing needs: conversions to and from `Float` and `Double`, the bit pattern, and subtraction.
public struct SoftHalf: Hashable, Sendable {
  public var bitPattern: UInt16

  @inlinable
  public init(bitPattern: UInt16) { self.bitPattern = bitPattern }

  /// The nearest half to `value`.
  @inlinable
  public init(_ value: Float) {
    let bits = value.bitPattern
    let sign = UInt16(truncatingIfNeeded: bits >> 16) & 0x8000
    let magnitude = bits & 0x7FFF_FFFF
    if magnitude >= 0x7F80_0000 {  // infinity, NaN
      bitPattern = sign | (magnitude == 0x7F80_0000 ? 0x7C00 : 0x7E00 | UInt16(truncatingIfNeeded: magnitude >> 13) & 0x3FF)
    } else if magnitude >= 0x3880_0000 {  // a normal half (2⁻¹⁴ and up), or too big for one
      // Round the 23-bit fraction to 10 bits, ties to even; a carry moves into the exponent. Then take the exponent's
      // bias from 127 to 15.
      let rounded = magnitude &+ 0xFFF &+ ((magnitude >> 13) & 1) &- 0x3800_0000
      bitPattern = sign | UInt16(min(rounded >> 13, 0x7C00))
    } else {  // a subnormal half, or zero
      // Added to 0.5, whose last bit is worth 2⁻²⁴ (a subnormal half's step), the value is rounded by the FPU, ties to
      // even; what's left above 0.5 is the half's bits (0x400, the smallest normal, when it rounds up to it).
      let sum = Float(bitPattern: magnitude) + 0.5
      bitPattern = sign | UInt16(truncatingIfNeeded: sum.bitPattern &- 0x3F00_0000)
    }
  }

  /// The nearest half to `value`, rounded once (never through `Float`, which would round twice).
  public init(_ value: Double) {
    let bits = value.bitPattern
    let sign = UInt16(truncatingIfNeeded: bits >> 48) & 0x8000
    let magnitude = bits & 0x7FFF_FFFF_FFFF_FFFF
    if magnitude >= 0x7FF0_0000_0000_0000 {
      bitPattern = sign | (magnitude == 0x7FF0_0000_0000_0000 ? 0x7C00 : 0x7E00 | UInt16(truncatingIfNeeded: magnitude >> 42) & 0x3FF)
    } else if magnitude >= 0x3F10_0000_0000_0000 {  // 2⁻¹⁴ and up: as for Float, 52 fraction bits to 10, bias 1023 to 15
      let rounded = magnitude &+ 0x1FF_FFFF_FFFF &+ ((magnitude >> 42) & 1) &- 0x3F00_0000_0000_0000
      bitPattern = sign | UInt16(min(rounded >> 42, 0x7C00))
    } else {  // 2²⁸'s last bit is worth 2⁻²⁴
      let sum = Double(bitPattern: magnitude) + 0x1p28
      bitPattern = sign | UInt16(truncatingIfNeeded: sum.bitPattern &- 0x41B0_0000_0000_0000)
    }
  }

  /// The difference, rounded once: two halves' difference is exact in `Double`. A NaN that comes out isn't bit for bit
  /// `Float16`'s: which of two NaNs, and the sign of a new one (∞ − ∞), follow the chip's `Double` subtraction. The
  /// drawing never makes a NaN.
  public static func - (a: SoftHalf, b: SoftHalf) -> SoftHalf { SoftHalf(Double(a) - Double(b)) }
}

extension Float {
  /// The half's value, exactly.
  @inlinable
  public init(_ half: SoftHalf) {
    let h = UInt32(half.bitPattern)
    let exponent = h & 0x7C00
    var bits: UInt32
    if exponent == 0x7C00 {  // infinity, NaN (made quiet)
      bits = 0x7F80_0000 | (h & 0x3FF) << 13
      if h & 0x3FF != 0 { bits |= 0x0040_0000 }
    } else if exponent == 0 {  // zero, subnormal: its fraction × 2⁻²⁴
      bits = (Float(h & 0x3FF) * 0x1p-24).bitPattern
    } else {  // normal: the fraction widened, the exponent's bias from 15 to 127
      bits = ((h & 0x7FFF) << 13) &+ 0x3800_0000
    }
    self.init(bitPattern: bits | (h & 0x8000) << 16)
  }
}

extension Double {
  /// The half's value, exactly.
  @inlinable
  public init(_ half: SoftHalf) { self.init(Float(half)) }
}
