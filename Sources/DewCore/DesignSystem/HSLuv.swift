import Foundation

// Port of the HSLuv reference implementation (hsluv.org, snapshot rev4) as shipped by
// HSLuvSwift (github.com/hsluv/hsluv-swift, `Sources/HSLuvSwift/{Constant,Math}.swift`),
// used for every theme computation. The maths is kept 1:1 (same constants, same gamut-bound
// construction, same gray/black/white disambiguation) so quantised colors come out
// bit-for-bit like HSLuvSwift's. Pure value maths: nonisolated and Sendable.
//
// MIT License, Copyright (c) 2015 Alexei Boronine / Clay Smith (HSLuv, HSLuvSwift).

/// A color in HSLuv (HSLuvSwift `HSLuvTuple`): perceptual hue (0...360), saturation (0...100, relative to the max
/// chroma for that hue and lightness) and CIE lightness (0...100).
public struct HSLuvColor: Hashable, Sendable {
  public var hue: Double
  public var saturation: Double
  public var lightness: Double
  public init(hue: Double, saturation: Double, lightness: Double) {
    self.hue = hue
    self.saturation = saturation
    self.lightness = lightness
  }
}

/// A color in HPLuv ("pastel" HSLuv, HSLuvSwift `HPLuvTuple`): saturation is relative to the max chroma that is valid
/// for *every* hue at that lightness, so it can exceed 100 for saturated colors.
public struct HPLuvColor: Hashable, Sendable {
  public var hue: Double
  public var pastelSaturation: Double
  public var lightness: Double
  public init(hue: Double, pastelSaturation: Double, lightness: Double) {
    self.hue = hue
    self.pastelSaturation = pastelSaturation
    self.lightness = lightness
  }
}

/// sRGB <-> HSLuv / HPLuv conversions (port of HSLuvSwift `Math.swift`).
///
/// RGB channels are gamma-encoded sRGB in 0...1. Conversions *to* RGB are not clamped (like the
/// original), so callers building out-of-range lightness values get extended-range channels.
public enum HSLuv {
  public typealias RGB = (red: Double, green: Double, blue: Double)

  // MARK: Constants (HSLuvSwift `Constant.swift`)

  static let m: [(Double, Double, Double)] = [
    (3.2409699419045214, -1.5373831775700935, -0.49861076029300328),
    (-0.96924363628087983, 1.8759675015077207, 0.041555057407175613),
    (0.055630079696993609, -0.20397695888897657, 1.0569715142428786),
  ]
  static let mInv: [(Double, Double, Double)] = [
    (0.41239079926595948, 0.35758433938387796, 0.18048078840183429),
    (0.21263900587151036, 0.71516867876775593, 0.072192315360733715),
    (0.019330818715591851, 0.11919477979462599, 0.95053215224966058),
  ]
  static let refU = 0.19783000664283681
  static let refV = 0.468319994938791
  static let kappa = 903.2962962962963
  static let epsilon = 0.0088564516790356308

  // MARK: Public API

  public static func hsluv(red: Double, green: Double, blue: Double) -> HSLuvColor {
    let lch = luvToLch(xyzToLuv(rgbToXyz((red, green, blue))))
    return lchToHsluv(lch)
  }

  public static func hpluv(red: Double, green: Double, blue: Double) -> HPLuvColor {
    let lch = luvToLch(xyzToLuv(rgbToXyz((red, green, blue))))
    return lchToHpluv(lch)
  }

  public static func rgb(_ hsluv: HSLuvColor) -> RGB {
    xyzToRgb(luvToXyz(lchToLuv(hsluvToLch(hsluv))))
  }

  public static func rgb(_ hpluv: HPLuvColor) -> RGB {
    xyzToRgb(luvToXyz(lchToLuv(hpluvToLch(hpluv))))
  }

  // MARK: Gamut bounds

  /// The 6 lines (slope, intercept) in CIELUV bounding the sRGB gamut at lightness `l`.
  static func bounds(lightness l: Double) -> [(slope: Double, intercept: Double)] {
    let sub1 = pow(l + 16, 3) / 1560896
    let sub2 = sub1 > epsilon ? sub1 : l / kappa
    var result: [(slope: Double, intercept: Double)] = []
    result.reserveCapacity(6)
    for (m1, m2, m3) in m {
      for t in [0.0, 1.0] {
        let top1 = (284517 * m1 - 94839 * m3) * sub2
        let top2 = (838422 * m3 + 769860 * m2 + 731718 * m1) * l * sub2 - 769860 * t * l
        let bottom = (632260 * m3 - 126452 * m2) * sub2 + 126452 * t
        result.append((top1 / bottom, top2 / bottom))
      }
    }
    return result
  }

  /// Max chroma valid for every hue at lightness `l` (HPLuv).
  static func maxSafeChroma(lightness l: Double) -> Double {
    var minLength = Double.greatestFiniteMagnitude
    for (m1, b1) in bounds(lightness: l) {
      // x where the line intersects its perpendicular through (0, 0)
      let x = (b1 - 0) / (-1 / m1 - m1)
      let length = sqrt(pow(x, 2) + pow(b1 + x * m1, 2))
      minLength = min(minLength, length)
    }
    return minLength
  }

  /// Max chroma for lightness `l` and hue `h` (HSLuv).
  static func maxChroma(lightness l: Double, hue h: Double) -> Double {
    let hrad = h / 360 * Double.pi * 2
    var minLength = Double.greatestFiniteMagnitude
    for (m1, b1) in bounds(lightness: l) {
      let length = b1 / (sin(hrad) - m1 * cos(hrad))
      if length >= 0 { minLength = min(minLength, length) }
    }
    return minLength
  }

  // MARK: sRGB companding

  static func fromLinear(_ c: Double) -> Double {
    c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
  }

  static func toLinear(_ c: Double) -> Double {
    c > 0.04045 ? pow((c + 0.055) / (1 + 0.055), 2.4) : c / 12.92
  }

  // MARK: XYZ / LUV / LCH

  static func yToL(_ y: Double) -> Double {
    y <= epsilon ? y * kappa : 116 * pow(y, 1.0 / 3.0) - 16
  }

  static func lToY(_ l: Double) -> Double {
    l <= 8 ? l / kappa : pow((l + 16) / 116, 3)
  }

  private static func dot(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
    a.0 * b.0 + a.1 * b.1 + a.2 * b.2
  }

  static func xyzToRgb(_ xyz: (Double, Double, Double)) -> RGB {
    (fromLinear(dot(m[0], xyz)), fromLinear(dot(m[1], xyz)), fromLinear(dot(m[2], xyz)))
  }

  static func rgbToXyz(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
    let linear = (toLinear(rgb.0), toLinear(rgb.1), toLinear(rgb.2))
    return (dot(mInv[0], linear), dot(mInv[1], linear), dot(mInv[2], linear))
  }

  static func xyzToLuv(_ xyz: (Double, Double, Double)) -> (l: Double, u: Double, v: Double) {
    let (x, y, z) = xyz
    let varU = (4 * x) / (x + (15 * y) + (3 * z))
    let varV = (9 * y) / (x + (15 * y) + (3 * z))
    let l = yToL(y)
    // Black would divide by zero.
    guard l != 0 else { return (0, 0, 0) }
    return (l, 13 * l * (varU - refU), 13 * l * (varV - refV))
  }

  static func luvToXyz(_ luv: (l: Double, u: Double, v: Double)) -> (Double, Double, Double) {
    guard luv.l != 0 else { return (0, 0, 0) }
    let varU = luv.u / (13 * luv.l) + refU
    let varV = luv.v / (13 * luv.l) + refV
    let y = lToY(luv.l)
    let x = 0 - (9 * y * varU) / ((varU - 4) * varV - varU * varV)
    let z = (9 * y - (15 * varV * y) - (varV * x)) / (3 * varV)
    return (x, y, z)
  }

  static func luvToLch(_ luv: (l: Double, u: Double, v: Double)) -> (l: Double, c: Double, h: Double) {
    let c = sqrt(pow(luv.u, 2) + pow(luv.v, 2))
    // Grays: disambiguate hue.
    guard c >= 0.00000001 else { return (luv.l, c, 0) }
    var h = atan2(luv.v, luv.u) * 360 / 2 / Double.pi
    if h < 0 { h = 360 + h }
    return (luv.l, c, h)
  }

  static func lchToLuv(_ lch: (l: Double, c: Double, h: Double)) -> (l: Double, u: Double, v: Double) {
    let hrad = lch.h / 360 * 2 * Double.pi
    return (lch.l, cos(hrad) * lch.c, sin(hrad) * lch.c)
  }

  // MARK: HSLuv / HPLuv <-> LCH

  static func hsluvToLch(_ c: HSLuvColor) -> (l: Double, c: Double, h: Double) {
    // White and black: disambiguate chroma.
    guard c.lightness <= 99.9999999 && c.lightness >= 0.00000001 else { return (c.lightness, 0, c.hue) }
    let max = maxChroma(lightness: c.lightness, hue: c.hue)
    return (c.lightness, max / 100 * c.saturation, c.hue)
  }

  static func lchToHsluv(_ lch: (l: Double, c: Double, h: Double)) -> HSLuvColor {
    guard lch.l <= 99.9999999 && lch.l >= 0.00000001 else {
      return HSLuvColor(hue: lch.h, saturation: 0, lightness: lch.l)
    }
    let max = maxChroma(lightness: lch.l, hue: lch.h)
    return HSLuvColor(hue: lch.h, saturation: lch.c / max * 100, lightness: lch.l)
  }

  static func hpluvToLch(_ c: HPLuvColor) -> (l: Double, c: Double, h: Double) {
    guard c.lightness <= 99.9999999 && c.lightness >= 0.00000001 else { return (c.lightness, 0, c.hue) }
    let max = maxSafeChroma(lightness: c.lightness)
    return (c.lightness, max / 100 * c.pastelSaturation, c.hue)
  }

  static func lchToHpluv(_ lch: (l: Double, c: Double, h: Double)) -> HPLuvColor {
    guard lch.l <= 99.9999999 && lch.l >= 0.00000001 else {
      return HPLuvColor(hue: lch.h, pastelSaturation: 0, lightness: lch.l)
    }
    let max = maxSafeChroma(lightness: lch.l)
    return HPLuvColor(hue: lch.h, pastelSaturation: lch.c / max * 100, lightness: lch.l)
  }
}
