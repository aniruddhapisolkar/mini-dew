import CoreImage
import Foundation
import simd

/// The spatial trial (2026-11-16): Apple's pure glass blurs with a sharp core and a wide tail, where ours is one
/// gaussian (σ 12.4 / 12.9 pt). The spatial refit on the color rig's step and patch captures (each fit in
/// `MaxGlassSpatialMaps`' header): the desktop picture's dark look σ 9.5 pt plus σ 109.5 pt at 0.17 of the weight, its
/// light look σ 9.0 pt plus σ 68.2 pt at 0.36; live glass's trial σ 8.9 pt plus σ 68.7 pt at 0.39 in dark, the light
/// picture's in light. A key window's glass takes that shape, with maps fitted to it (`MaxGlassSpatialMaps`, written
/// by the rig's `spatialtrial.py`); a window that isn't key keeps `c2`'s look.
///
/// - Desktop picture (`MaxGlassWallpaper.glaze`), color set `c3` (the default): both blurs once, at glaze time, no
///   per-frame cost. `mix`: the two blurs mixed (1 − w : w), then one color cube; `sep`: each blur through its own
///   cube, then mixed. 9³ cubes.
/// - Live glass (`MaxGlassView`), trial only: with `--dew-glass-test=spatial` and `c3` showing (never by default: in
///   the trial it drew further from Apple than `c2` and cost WindowServer GPU +4–7 %); without it, live glass in `c3`
///   draws exactly as in `c2`. `sep`, as two backdrop layers in one `groupName` (one WindowServer capture, shared):
///   the core at scale 0.25 with the small blur, opacity 1; the tail above it at scale 0.0625 with the wide blur, at
///   opacity w. Each runs its own color matrix and curves.
enum MaxGlassSpatial {
  /// Live glass's second backdrop, for this launch (`--dew-glass-test=spatial`; a launch switch: a view never changes
  /// kind while it shows). Off by default.
  static let liveTrial = MaxGlass.tests.contains("spatial")

  // MARK: Desktop picture

  static let cubeSize = 9
  /// Core Image clamps a color cube's output to 0…1 (seen in the first captures, 2026-11-16), but the maps step past
  /// it before the two blurs are mixed: each cube is stored as (v + 1) / 3 (−1…2 → 0…1) and decoded after the mix.
  static let cubeLow: Float = -1, cubeSpan: Float = 3

  struct Picture: Sendable {
    /// One cube: the blurs mixed, then the cube (`mix`); two: each blur through its own cube, then mixed (`sep`).
    let sigmas: [Double]
    let weight: Double
    let cubes: [[Float]]
    let cubeData: [Data]

    init(sigmas: [Double], weight: Double, cubes: [[Float]]) {
      self.sigmas = sigmas
      self.weight = weight
      self.cubes = cubes
      cubeData = cubes.map { rgb in
        var rgba = [Float]()
        rgba.reserveCapacity(rgb.count / 3 * 4)
        let e = { (v: Float) in (v - MaxGlassSpatial.cubeLow) / MaxGlassSpatial.cubeSpan }
        for i in stride(from: 0, to: rgb.count, by: 3) { rgba += [e(rgb[i]), e(rgb[i + 1]), e(rgb[i + 2]), 1] }
        return rgba.withUnsafeBufferPointer { Data(buffer: $0) }
      }
    }

    var separate: Bool { cubes.count > 1 }

    /// The glazed picture, in the context's working space (the screen's, where the cubes were fitted): `resolution`
    /// pixels per point. Any thread.
    func glaze(_ input: CIImage, resolution: CGFloat, space: CGColorSpace) -> CIImage {
      let clamped = input.clampedToExtent()
      let blurs = sigmas.map { clamped.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: $0 * resolution]) }
      func cube(_ image: CIImage, _ data: Data) -> CIImage {
        image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
          "inputCubeDimension": MaxGlassSpatial.cubeSize, "inputCubeData": data, "inputColorSpace": space,
        ])
      }
      // (1 − w)·core + w·tail
      func mix(_ core: CIImage, _ tail: CIImage) -> CIImage {
        tail.applyingFilter("CIMix", parameters: [kCIInputBackgroundImageKey: core, kCIInputAmountKey: weight])
      }
      // The cubes' encoding undone: v = 3·e − 1 (the final picture is clamped to 0…1 as it's made).
      func decode(_ image: CIImage) -> CIImage {
        let s = CGFloat(MaxGlassSpatial.cubeSpan), b = CGFloat(MaxGlassSpatial.cubeLow)
        return image.applyingFilter("CIColorMatrix", parameters: [
          "inputRVector": CIVector(x: s, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: s, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: s, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0),
        ])
      }
      let out = separate ? decode(mix(cube(blurs[0], cubeData[0]), cube(blurs[1], cubeData[1])))
                         : decode(cube(mix(blurs[0], blurs[1]), cubeData[0]))
      return out.cropped(to: input.extent)
    }

    /// A flat color's glazed color (a blurred flat color is itself): what a solid-color desktop shows.
    func flat(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
      let looked = cubes.map { MaxGlassSpatial.lookUp($0, rgb) }
      let out = separate ? (1 - weight) * looked[0] + weight * looked[1] : looked[0]
      return simd_clamp(out, .zero, .one)
    }
  }

  static let darkPicture = Picture(sigmas: MaxGlassSpatialMaps.darkPictureSigmas, weight: MaxGlassSpatialMaps.darkPictureWeight,
                                   cubes: MaxGlassSpatialMaps.darkPictureCubes)
  static let lightPicture = Picture(sigmas: MaxGlassSpatialMaps.lightPictureSigmas, weight: MaxGlassSpatialMaps.lightPictureWeight,
                                    cubes: MaxGlassSpatialMaps.lightPictureCubes)

  /// The desktop picture's two-blur look, in color set `c3` (`twoBlurPicture`) with the key look.
  static func picture(dark: Bool, key: Bool, _ set: MaxGlassColor.Constants) -> Picture? {
    guard set.twoBlurPicture, key else { return nil }
    return dark ? darkPicture : lightPicture
  }

  /// Trilinear, as Core Image's color cube: `cube` is RGB, red fastest, `cubeSize` steps a channel.
  static func lookUp(_ cube: [Float], _ rgb: SIMD3<Double>) -> SIMD3<Double> {
    let n = cubeSize
    let g = simd_clamp(rgb, .zero, .one) * Double(n - 1)
    let i0 = SIMD3<Int>(min(Int(g.x), n - 2), min(Int(g.y), n - 2), min(Int(g.z), n - 2))
    let t = g - SIMD3(Double(i0.x), Double(i0.y), Double(i0.z))
    var out = SIMD3<Double>.zero
    for dz in 0...1 {
      for dy in 0...1 {
        for dx in 0...1 {
          let w = (dx == 1 ? t.x : 1 - t.x) * (dy == 1 ? t.y : 1 - t.y) * (dz == 1 ? t.z : 1 - t.z)
          let k = 3 * ((i0.x + dx) + n * (i0.y + dy) + n * n * (i0.z + dz))
          out += w * SIMD3(Double(cube[k]), Double(cube[k + 1]), Double(cube[k + 2]))
        }
      }
    }
    return out
  }

  // MARK: Live glass

  /// One of the two backdrops: its sample scale, gaussian (points) and color chain.
  struct LiveLayer: Sendable {
    let scale: Double
    let blurRadius: Double
    let matrix: [[Double]]
    let curves: [[Double]]
  }

  struct Live: Sendable {
    let core: LiveLayer
    let tail: LiveLayer
    /// The tail's opacity over the core: its weight in the mix.
    let tailOpacity: Float
  }

  /// Apple's own backdrop scale for Liquid Glass (the color rig's sidecars: `scale` 0.25); the core's blur keeps its
  /// width at it (the 2 pt box adds σ ≈ 0.6 pt).
  static let coreScale = 0.25
  /// σ 68 pt at 1/16 of the pixels (σ ≈ 8.5 px at 2×): the tail's blur costs 1/64 of a full-scale one.
  static let tailScale = 0.0625

  static func makeLive(sigmas: [Double], weight: Double,
                       maps: [(matrix: [[Double]], curves: [[Double]])]) -> Live {
    Live(core: LiveLayer(scale: coreScale, blurRadius: sigmas[0], matrix: maps[0].matrix, curves: maps[0].curves),
         tail: LiveLayer(scale: tailScale, blurRadius: sigmas[1], matrix: maps[1].matrix, curves: maps[1].curves),
         tailOpacity: Float(weight))
  }

  static let darkLive = makeLive(sigmas: MaxGlassSpatialMaps.darkLiveSigmas, weight: MaxGlassSpatialMaps.darkLiveWeight,
                                 maps: MaxGlassSpatialMaps.darkLiveMaps)
  static let lightLive = makeLive(sigmas: MaxGlassSpatialMaps.lightLiveSigmas, weight: MaxGlassSpatialMaps.lightLiveWeight,
                                  maps: MaxGlassSpatialMaps.lightLiveMaps)

  /// Live glass's two backdrops, with the trial's switch (`liveTrial`), `c3` showing and the key look.
  static func live(dark: Bool, key: Bool, _ set: MaxGlassColor.Constants = MaxGlassColor.constants) -> Live? {
    guard liveTrial, set.twoBlurPicture, key else { return nil }
    return dark ? darkLive : lightLive
  }
}
