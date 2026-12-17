import Foundation
import simd

/// How Apple's Liquid Glass maps the color behind it, in the display's (gamma-encoded) color space: the desktop
/// picture's color cube is built from `map`. Run 4's constants (`Run4`, `c2`; its first fit `Run4Exact`, `c1`) are
/// fitted over flat colors; the ones before (`Before`, `old`, `--dew-glass-test=oldcolor`) over a 136-color patch
/// pattern (`Constants`). The blur before it: a gaussian of 12.9 pt
/// (light) / 12.4 pt (dark), fitted through the 12 Nov curves from a step edge.
enum MaxGlassColor {
  static let lightBlur = 12.9
  static let darkBlur = 12.4

  /// Which constants the glass draws with, for comparing by eye (⌃⌥⌘C cycles them while the app runs,
  /// `MaxGlassColorSet`; `--dew-glass-color=c3|c2|c1|old` picks the first):
  /// - `run4Spatial` (`c3`, the default): `c2`, except the desktop picture's key look, which
  ///   blurs as Apple's does, a sharp core plus a wide tail, each with its own fitted cube (`MaxGlassSpatial.picture`;
  ///   the spatial trial: it passes the color gate at fills 0.85 / 0.6 / 0.4 in dark and costs nothing per frame).
  ///   Live glass draws exactly as `c2` (`maps`);
  /// - `run4` (`c2`): run 4's, fitted over flat colors, the key looks also held to `before`'s mean error and
  ///   murk on run 1's patches;
  /// - `run4Exact` (`c1`): run 4's first fit, exact on flat colors; only its key looks differ from `c2`'s;
  /// - `before` (`old`, also `--dew-glass-test=oldcolor`): the ones before run 4.
  enum Constants: String, Sendable, CaseIterable {
    case run4Spatial = "c3", run4 = "c2", run4Exact = "c1", before = "old"

    /// The set whose per-color maps (live chains, cubes, flat colors) this one draws with: `c3` has `c2`'s.
    var maps: Constants { self == .run4Spatial ? .run4 : self }

    /// The desktop picture's key look takes the two blurs (`MaxGlassSpatial.picture`): `c3` only.
    var twoBlurPicture: Bool { self == .run4Spatial }

    /// `c3`, `c2`, `c1` or `old` (any case); nil for anything else.
    static func parse(_ text: String) -> Constants? {
      Constants(rawValue: text.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// The set a launch starts with: `--dew-glass-color=` when it parses, else `old` for `--dew-glass-test=oldcolor`,
    /// else `c3`.
    static func launch(asked: String?, tests: Set<String>) -> Constants {
      asked.flatMap(parse) ?? (tests.contains("oldcolor") ? .before : .run4Spatial)
    }

    /// What ⌃⌥⌘C steps to: c3 → c2 → c1 → old → c3.
    var next: Constants {
      switch self {
      case .run4Spatial: .run4
      case .run4: .run4Exact
      case .run4Exact: .before
      case .before: .run4Spatial
      }
    }

    /// The toast's name for it, numbered as ⌃⌥⌘C steps: c3 "1 new", c2 "2 flat fit", c1 "3 first fit",
    /// old "4 old".
    var title: String {
      switch self {
      case .run4Spatial: "1 new"
      case .run4: "2 flat fit"
      case .run4Exact: "3 first fit"
      case .before: "4 old"
      }
    }
  }

  static let launchConstants = Constants.launch(asked: MaxGlass.colorAsked, tests: MaxGlass.tests)

  /// The set showing now: read from any thread (a background glaze takes its set from its picture's key instead),
  /// changed only on the main thread (`MaxGlassColorSet.next`).
  static var constants: Constants { current.value }
  @MainActor static func use(_ set: Constants) { current.value = set }

  private static let current = Current(launchConstants)
  private final class Current: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Constants
    init(_ set: Constants) { stored = set }
    var value: Constants {
      get { lock.lock(); defer { lock.unlock() }; return stored }
      set { lock.lock(); stored = newValue; lock.unlock() }
    }
  }

  /// One look's map: a matrix, a curve per channel (`lightKnots`), then a matrix after the curves (the stage that held
  /// the frame-size lift: `[1, 0, 0, lift]`… for the light key look before run 4, identity for its non-key look). Light
  /// before run 4, and both appearances since: the luma form below can't follow Apple's dark glass over flat colors
  /// (black lifted to 32 of 255 and white held at 120: 29 of 255 at best), this one gets within 9.
  struct LightMap: Sendable {
    var matrix: [[Double]]
    var curves: [[Double]]
    var after: [[Double]]
  }

  /// Before run 4, dark: a matrix, every channel shifted by a curve of the luma (`darkLumaKnots`), then a matrix after
  /// it, if any (the non-key saturation step).
  struct DarkMap: Sendable {
    var matrix: [[Double]]
    var lumaCurve: [Double]
    var after: [[Double]]?
  }

  static func light(key: Bool, _ set: Constants = constants) -> LightMap {
    switch (set.maps, key) {
    case (.run4Spatial, _): preconditionFailure("maps is never c3")
    case (.before, true): Before.lightKey
    case (.before, false): Before.lightNonKey
    case (.run4, true): Run4.lightKey
    case (.run4, false): Run4.lightNonKey
    case (.run4Exact, true): Run4Exact.lightKey
    case (.run4Exact, false): Run4Exact.lightNonKey
    }
  }

  /// The dark map before run 4 (run 4's dark glass takes the channel form, `light(key:)`'s `Run4.darkKey` / `darkNonKey`).
  static func beforeDark(key: Bool) -> DarkMap { key ? Before.darkKey : Before.darkNonKey }

  /// The channel form's constants for a look: light before run 4, light and dark since (dark asked of `before` gives
  /// `c2`'s: `map` takes the luma form for it).
  static func channel(dark: Bool, key: Bool, _ set: Constants = constants) -> LightMap {
    guard dark else { return light(key: key, set) }
    return set.maps == .run4Exact ? (key ? Run4Exact.darkKey : Run4Exact.darkNonKey) : (key ? Run4.darkKey : Run4.darkNonKey)
  }

  /// The saturation step as a 3×4 matrix (r, g, b weights and a bias per row): luma + s·(color − luma).
  static func saturationMatrix(_ s: Double) -> [[Double]] {
    let luma = [0.2126, 0.7152, 0.0722]
    return (0..<3).map { row in (0..<3).map { col in (1 - s) * luma[col] + (row == col ? s : 0) } + [0] }
  }

  /// `[1, 0, 0, l]`, …: every channel lifted by `l`.
  static func liftMatrix(_ l: Double) -> [[Double]] { [[1, 0, 0, l], [0, 1, 0, l], [0, 0, 1, l]] }

  /// The color behind → our glass's color, before the fill, for a key window's look or not (`MaxGlassKeyLook`).
  static func map(_ rgb: SIMD3<Double>, dark: Bool, key: Bool = true, _ set: Constants = constants) -> SIMD3<Double> {
    if dark, set.maps == .before {
      let m = beforeDark(key: key)
      let z = affine(rgb, m.matrix)
      let luma = min(1, max(0, 0.2126 * z.x + 0.7152 * z.y + 0.0722 * z.z))
      let shift = interpolate(luma, darkLumaKnots, m.lumaCurve) - luma
      let out = clamp(z + SIMD3(repeating: shift))
      return m.after.map { clamp(affine(out, $0)) } ?? out
    }
    let m = channel(dark: dark, key: key, set)
    let z = affine(rgb, m.matrix)
    let y = SIMD3(interpolate(z.x, lightKnots, m.curves[0]), interpolate(z.y, lightKnots, m.curves[1]),
                  interpolate(z.z, lightKnots, m.curves[2]))
    return clamp(affine(y, m.after))
  }

  static let lightKnots: [Double] = [-0.2, -0.1, -0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1, 1.1, 1.2, 1.3, 1.4]
  static let darkLumaKnots: [Double] = [0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1]

  /// Run 4 (a color rig, 15 Nov, a test Mac, macOS 27.0, `NSGlassTintAmount` 0.511): fitted on Apple's glass
  /// over flat colors, one color behind the whole frame panel (Apple's 19 solid desktop colors and a 5×5×5 grid), so
  /// no blur reaches the fit, key and non-key, through the 17³ cube as the picture draws it. The light and dark key
  /// looks are also held to `before`'s mean error and murk on run 1's patches (cube80, cube320; simulated through the
  /// blur): Apple's glass spreads further than our blur, so on patches it pulls toward the neighbors, and a map fitted
  /// to flat colors alone made ours 10 % more colorful there. Fitted error, pure glass (8-bit, through the cube):
  /// light key 7 of 255 (after Dew's 65 % fill 2.5, OKLab ΔE 0.009), light non-key 2 (0.7), dark 9 (after its 85 % fill
  /// 1.35-1.5). The light key look's frame-size lift became the matrix after the curves (the same stage).
  enum Run4 {
    static let lightKey = LightMap(matrix: [[0.56185, -0.5362, -0.00093, 0.19378],
                             [0.1872, 0.86102, -0.0934, -0.11971],
                             [-0.12422, -0.35983, 0.49895, 0.16108]],
                             curves: [[-0.21059, -0.10437, 0.00184, 0.11569, 0.20415, 0.29333, 0.39407, 0.50917, 0.63878, 0.77162, 0.90446, 1.03731, 1.17016, 1.30302, 1.43588, 1.56874, 1.7016],
                             [0.46507, 0.51422, 0.56947, 0.62393, 0.68219, 0.73409, 0.79238, 0.83891, 0.8873, 0.91564, 0.96211, 0.97182, 0.98153, 0.99125, 1.00096, 1.01068, 1.02039],
                             [-0.35422, -0.20067, -0.04908, 0.10635, 0.22354, 0.37177, 0.51711, 0.66133, 0.80428, 0.94704, 1.08976, 1.23246, 1.37515, 1.51782, 1.66049, 1.80316, 1.94582]],
                             after: [[1.30187, 0.86606, 0.01643, -0.14381],
                             [-0.2738, 0.94158, 0.02244, 0.12892],
                             [0.09384, 0.89779, 1.29784, -0.15907]])
    static let lightNonKey = LightMap(matrix: [[0.48224, -0.58038, 0.04046, 0.26484],
                             [0.33317, 0.8249, 0.05979, -0.21498],
                             [-0.01702, -0.41691, 0.37012, 0.15681]],
                             curves: [[-0.40167, -0.23796, -0.07902, 0.08014, 0.23842, 0.40793, 0.56036, 0.72824, 0.91488, 1.08677, 1.24328, 1.40746, 1.5742, 1.74085, 1.90751, 2.07418, 2.24084],
                             [0.489, 0.54161, 0.59225, 0.64596, 0.69787, 0.75393, 0.79126, 0.84597, 0.89326, 0.94396, 0.99455, 1.03724, 1.08451, 1.11602, 1.15126, 1.1896, 1.22894],
                             [-0.49763, -0.2888, -0.07973, 0.13531, 0.34529, 0.57437, 0.78586, 1.0039, 1.22673, 1.44758, 1.66833, 1.88816, 2.10783, 2.32755, 2.54727, 2.76699, 2.98672]],
                             after: [[0.89231, 0.79831, -0.1491, -0.13248],
                             [-0.27325, 0.65549, -0.04406, 0.3082],
                             [-0.27385, 0.9156, 1.12288, -0.11629]])
    static let darkKey = LightMap(matrix: [[0.94018, -0.99835, 0.01628, 0.32028],
                             [0.29663, 0.80333, 0.1974, -0.22043],
                             [-0.05074, -0.38109, 0.43894, 0.22459]],
                             curves: [[0.11902, 0.15044, 0.16986, 0.21384, 0.23833, 0.29596, 0.32736, 0.37983, 0.44333, 0.48521, 0.54094, 0.58946, 0.6371, 0.68377, 0.73045, 0.77713, 0.82381],
                             [0.45102, 0.50575, 0.55376, 0.60931, 0.65234, 0.68702, 0.71791, 0.74273, 0.7603, 0.78268, 0.78392, 0.7851, 0.79057, 0.78536, 0.78019, 0.77503, 0.76988],
                             [-0.22986, -0.16365, -0.09744, -0.0076, 0.13319, 0.29203, 0.47113, 0.67257, 0.90385, 1.14162, 1.37938, 1.61715, 1.85491, 2.09267, 2.33043, 2.56819, 2.80595]],
                             after: [[1.65332, 1.10301, -0.1695, -0.81568],
                             [-0.48606, 1.02487, -0.13137, -0.14783],
                             [-0.23071, 0.99682, 1.21423, -0.44498]])
    static let darkNonKey = LightMap(matrix: [[1.0316, -0.99792, -0.01069, 0.57823],
                             [0.36157, 0.92763, 0.29514, -0.22651],
                             [-0.13947, -0.72173, 0.89928, 0.25036]],
                             curves: [[-0.61599, -0.61321, -0.60952, -0.59334, -0.54744, -0.55892, -0.49144, -0.49461, -0.41114, -0.34262, -0.33344, -0.21687, -0.21128, -0.14552, -0.08129, -0.02962, 0.08924],
                             [0.11975, 0.16011, 0.18633, 0.20775, 0.23569, 0.25794, 0.27009, 0.28221, 0.29707, 0.30831, 0.31289, 0.32393, 0.32851, 0.31957, 0.32049, 0.32281, 0.29684],
                             [-0.08926, 0.07516, 0.12639, 0.28863, 0.44734, 0.62077, 0.80981, 1.00666, 1.21659, 1.46046, 1.66991, 1.99301, 2.41744, 2.77302, 3.12233, 3.47341, 3.82421]],
                             after: [[1.47163, 1.75062, -0.06, 0.54246],
                             [-0.42818, 1.9843, -0.07153, -0.30455],
                             [-0.13484, 1.59703, 0.51927, -0.41612]])
  }

  /// Run 4's first fit (`c1`): exact on flat colors (light 2 of 255 at most, after Dew's 65 % fill 0.7),
  /// before the key looks were held to `before`'s error and murk on run 1's patches (`Run4`). Its non-key looks are
  /// `Run4`'s.
  enum Run4Exact {
    static let lightKey = LightMap(matrix: [[0.41366, -0.52397, 0.03435, 0.27208],
                             [0.23202, 0.91114, 0.03724, -0.15196],
                             [-0.09242, -0.37047, 0.39997, 0.18406]],
                             curves: [[-0.51215, -0.33568, -0.15956, 0.02882, 0.202, 0.37544, 0.55108, 0.72345, 0.89054, 1.06355, 1.23926, 1.41384, 1.58739, 1.76109, 1.93482, 2.10855, 2.28228],
                             [0.41694, 0.48471, 0.54878, 0.60732, 0.6749, 0.74438, 0.79274, 0.85939, 0.91191, 0.96205, 1.00652, 1.0566, 1.08987, 1.14203, 1.19555, 1.24894, 1.30343],
                             [-0.54346, -0.32284, -0.10494, 0.10392, 0.30775, 0.52064, 0.71347, 0.91364, 1.11116, 1.30899, 1.50558, 1.70229, 1.89914, 2.09606, 2.29302, 2.48998, 2.68695]],
                             after: [[1.0146, 0.87003, -0.14384, -0.14672],
                             [-0.27573, 0.62981, -0.04533, 0.36245],
                             [-0.02341, 0.91645, 1.12617, -0.18207]])
    static let lightNonKey = Run4.lightNonKey
    static let darkKey = LightMap(matrix: [[0.93139, -0.98177, 0.00815, 0.31824],
                             [0.27763, 0.76254, 0.21701, -0.20293],
                             [-0.0889, -0.36105, 0.46506, 0.22553]],
                             curves: [[0.07527, 0.14219, 0.13335, 0.21191, 0.22018, 0.30841, 0.31175, 0.41482, 0.50862, 0.50198, 0.59816, 0.6479, 0.71636, 0.81678, 0.90205, 0.98049, 1.05884],
                             [0.42058, 0.46874, 0.52735, 0.58347, 0.62501, 0.66466, 0.69106, 0.72241, 0.73747, 0.75844, 0.76038, 0.76373, 0.76523, 0.73849, 0.71719, 0.69861, 0.67744],
                             [-0.26659, -0.14657, -0.09069, -0.00435, 0.12784, 0.28489, 0.46063, 0.66185, 0.94688, 1.302, 1.58847, 1.8741, 2.17487, 2.4788, 2.7824, 3.08614, 3.3899]],
                             after: [[1.42363, 1.13045, -0.15039, -0.74715],
                             [-0.44487, 1.04084, -0.12776, -0.14491],
                             [-0.06333, 0.97233, 1.16372, -0.4511]])
    static let darkNonKey = Run4.darkNonKey
  }

  /// The constants before run 4 (`--dew-glass-test=oldcolor`). From captures of `glassEffect(.regular)` over a
  /// 136-color test pattern (125 colors + an 11-step gray ramp, 80 pt patches; a test Mac, macOS 27.0, Display P3,
  /// 2026-11-12), in the display's (gamma-encoded) values. Light: an affine
  /// matrix, then a curve per channel; key windows lifted 0.065 after it (the frame-size lift: both our arms read 6 of
  /// 255 darker than Apple's under Dew's 65 % fill in the app's sidebar). Dark: an affine matrix, then every channel
  /// shifted by a curve of the luma; a window that isn't key saturated 1.085 after it (the color rig's runs 1 and 3:
  /// Apple's non-key glass keeps more of the color behind). The blur before it: a gaussian of 12.9 pt (light) /
  /// 12.4 pt (dark), fitted through these curves from a step edge.
  enum Before {
    static let lightLift = 0.065
    static let nonKeyDarkSaturationPicture = 1.085
    static let lightMatrix: [[Double]] = [[0.4819, -0.20609, -0.02116, 0.23583],
                     [-0.22421, 1.19421, -0.07608, 0.05008],
                     [-0.03927, -0.12941, 0.34042, 0.13164]]
    static let lightCurves: [[Double]] = [[-0.23095, -0.05836, 0.11423, 0.28683, 0.45942, 0.63201, 0.79671, 0.97489, 1.01105, 0.96049, 0.90994, 0.85938, 0.80883, 0.75827, 0.70772, 0.65716, 0.60661],
                     [0.4204, 0.4661, 0.51181, 0.55751, 0.5994, 0.65364, 0.69633, 0.73887, 0.78697, 0.82607, 0.87425, 0.91732, 0.9632, 1.0136, 1.064, 1.11441, 1.16481],
                     [-0.42645, -0.13728, 0.15188, 0.44104, 0.68615, 0.96342, 1.01848, 0.93728, 0.85607, 0.77487, 0.69367, 0.61247, 0.53127, 0.45006, 0.36886, 0.28766, 0.20646]]
    static let darkMatrix: [[Double]] = [[0.77849, -0.40147, -0.05276, 0.24638],
                     [-0.11418, 0.4501, -0.03875, 0.23968],
                     [-0.14071, -0.38967, 0.84289, 0.26255]]
    static let darkLumaCurve: [Double] = [-0.73238, -0.39417, -0.05595, 0.28226, 0.43883, 0.49184, 0.42055, 0.34925, 0.27795, 0.20665, 0.13535]
    static let lightKey = LightMap(matrix: lightMatrix, curves: lightCurves, after: liftMatrix(lightLift))
    static let lightNonKey = LightMap(matrix: lightMatrix, curves: lightCurves, after: [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0]])
    static let darkKey = DarkMap(matrix: darkMatrix, lumaCurve: darkLumaCurve, after: nil)
    static let darkNonKey = DarkMap(matrix: darkMatrix, lumaCurve: darkLumaCurve, after: saturationMatrix(nonKeyDarkSaturationPicture))
  }

  static func affine(_ v: SIMD3<Double>, _ m: [[Double]]) -> SIMD3<Double> {
    SIMD3(m[0][0] * v.x + m[0][1] * v.y + m[0][2] * v.z + m[0][3],
          m[1][0] * v.x + m[1][1] * v.y + m[1][2] * v.z + m[1][3],
          m[2][0] * v.x + m[2][1] * v.y + m[2][2] * v.z + m[2][3])
  }

  /// Piecewise-linear through (knots, values), held flat past the ends.
  private static func interpolate(_ x: Double, _ knots: [Double], _ values: [Double]) -> Double {
    if x <= knots[0] { return values[0] }
    for i in 1..<knots.count where x <= knots[i] {
      let t = (x - knots[i - 1]) / (knots[i] - knots[i - 1])
      return values[i - 1] + t * (values[i] - values[i - 1])
    }
    return values[values.count - 1]
  }

  private static func clamp(_ v: SIMD3<Double>) -> SIMD3<Double> { simd_clamp(v, .zero, .one) }

  /// A color cube (`CIColorCubeWithColorSpace`'s data: RGBA floats, red fastest) of `size` steps per channel.
  static func cube(size: Int, dark: Bool, key: Bool = true, _ set: Constants = constants) -> Data {
    var values = [Float]()
    values.reserveCapacity(size * size * size * 4)
    let step = 1 / Double(size - 1)
    for b in 0..<size {
      for g in 0..<size {
        for r in 0..<size {
          let out = map(SIMD3(Double(r) * step, Double(g) * step, Double(b) * step), dark: dark, key: key, set)
          values += [Float(out.x), Float(out.y), Float(out.z), 1]
        }
      }
    }
    return values.withUnsafeBufferPointer { Data(buffer: $0) }
  }
}
