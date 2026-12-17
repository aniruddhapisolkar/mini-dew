import CoreGraphics
import DewCore
import Foundation
import IOSurface
import Metal

/// The public route to the gradient bytes SwiftUI draws: the app's own Metal shader, compiled at run time with
/// public API, does what RenderBox's `primitive_gradient_vertex` / `primitive_gradient_fragment` do (read from its
/// Metal library), from the constants RenderBox's CPU code would hand them (read from its arm64 code, checked bit for
/// bit against what RenderBox binds), over the same triangles. The picture lands in an `IOSurface` the layer shows.
///
/// Why a GPU at all: the gradient's value t is the GPU's interpolation of the triangle corners' values, then rounded to
/// half precision; any other arithmetic (the CPU's exact plane, `PublicGradient.image`) lands on the other side of a
/// half's rounding edge for about 1 pixel in 100,000, and that pixel is then 1 level off.
enum GradientMetal {
  /// What the layer shows: the layer's pixels, opaque BGRA8, row 0 at its top.
  struct Output {
    let surface: IOSurface
  }

  /// Draws `fill` for a layer `pixels` big at `scale`; nil when Metal can't (no device, a shape this path doesn't
  /// handle: callers then draw on the CPU).
  static func render(_ fill: SwiftUIGradient.Fill, pixels: (width: Int, height: Int), scale: CGFloat) -> Output? {
    guard let renderer = Renderer.shared, let draw = Draw(fill, pixels: pixels, scale: scale) else { return nil }
    return renderer.render(draw)
  }

  /// Compiles the shader off the main thread (about 200 ms the first time, measured), so the first New Page
  /// doesn't wait for it. Once per process.
  static func warmUp() {
    guard !warmed else { return }
    warmed = true
    DispatchQueue.global(qos: .userInitiated).async { _ = Renderer.shared }
  }

  nonisolated(unsafe) private static var warmed = false

  // MARK: RenderBox's constants

  /// One draw: the bytes both shaders read, the stops, and the strip's vertex order.
  struct Draw {
    var globals = [UInt8](repeating: 0, count: 96)
    var stops: [Half] = []
    /// Triangle strips, drawn in order: RenderBox's one quad (`[1 0 2 3]`), or, for a rect it anti-aliases, its inset
    /// quad and the rim around it (vertices 4...7 are the inset corners).
    var strips: [[UInt16]] = [[1, 0, 2, 3]]
    let surface: (width: Int, height: Int)
    let pixels: (width: Int, height: Int)

    init?(_ fill: SwiftUIGradient.Fill, pixels: (width: Int, height: Int), scale: CGFloat) {
      let n = fill.stops.count
      // RenderBox's uniform stop lookup: evenly spaced stops from 0 to 1 (NewPage's 33).
      guard pixels.width > 0, pixels.height > 0, n >= 2,
            fill.stops.enumerated().allSatisfy({ $0.element.location == Double($0.offset) / Double(n - 1) }) else { return nil }
      self.pixels = pixels
      // RenderBox's surface: the layer's pixels rounded up to 32 each way (seen in its viewport: 873 → 896).
      surface = ((pixels.width + 31) / 32 * 32, (pixels.height + 31) / 32 * 32)
      let viewport = (x: Float(2.0 / Double(surface.width)), y: Float(2.0 / Double(surface.height)))
      // The display list's matrix: the drawing's origin and the device scale, then the drawing's transform first.
      let device = RBAffine(a: Double(scale), b: 0, c: 0, d: Double(scale), tx: Double(fill.origin.x * scale), ty: Double(fill.origin.y * scale))
      let t = fill.transform
      let ctm = t.isIdentity ? device : RBAffine(a: Double(t.a), b: Double(t.b), c: Double(t.c), d: Double(t.d), tx: Double(t.tx), ty: Double(t.ty)) * device
      // Axis-aligned only (`RB::Coverage::Primitive::set_globals` for a rotated rect isn't ported).
      guard ctm.b == 0, ctm.c == 0 else { return nil }
      let origin = SIMD2<Float>(Float(fill.rect.minX), Float(fill.rect.minY)), size = SIMD2<Float>(Float(fill.rect.width), Float(fill.rect.height))
      let onPixels = RBRect.transformed(origin, size, ctm)
      let covers = onPixels.origin.x <= 0 && onPixels.origin.y <= 0 && onPixels.origin.x + onPixels.size.x >= Float(surface.width)
        && onPixels.origin.y + onPixels.size.y >= Float(surface.height)
      let plane: (m0: SIMD2<Float>, m1: SIMD2<Float>, m2: SIMD2<Float>, aspect: Float)
      var inset: Float = 0
      if RBRect.isIntegral(onPixels.origin, onPixels.size) || covers {
        // Whole pixels (or the whole surface): the rect as it is, no rim.
        plane = Self.primitiveRect(origin, size, ctm, viewport)
      } else {
        // RenderBox's anti-aliased rect: grown by e = 1 / (the transform's largest scale) each side, drawn as a quad
        // inset by 2e and the rim between the two.
        let largest = Float(max(abs(ctm.a), abs(ctm.b), abs(ctm.c), abs(ctm.d)))
        let e = RBFloat.reciprocal(largest)
        guard largest * size.y * size.x > 4096, e < min(size.x, size.y) * 0.5 else { return nil }  // small rects: not ported
        let grown = (origin: origin - e, size: SIMD2<Float>(size.x.addingProduct(2, e), size.y.addingProduct(2, e)))
        inset = (e + e) * (1 / size.y.addingProduct(e, 2))
        plane = Self.primitiveRect(grown.origin, grown.size, ctm, viewport)
        strips = [[5, 4, 6, 7], [4, 0, 5, 1, 6, 2, 7, 3, 4, 0]]
      }
      guard let geometry = Self.gradientGeometry(fill.shading, ctm, surface) else { return nil }
      put(plane.m0, at: 0); put(plane.m1, at: 8); put(plane.m2, at: 16)
      put(geometry.g0, at: 24); put(geometry.g1, at: 32); put(geometry.g2, at: 40)
      for i in 0..<4 { put(inset, at: 48 + i * 4) }
      put(plane.aspect, at: 64)
      put(geometry.scale, at: 68); put(geometry.offset, at: 72)
      put(Float(bitPattern: 0x2F80_0000), at: 76)  // depth: RenderBox's 1 × 2⁻³²
      put(UInt32(geometry.radial ? 1 : 0), at: 80)
      put(Half(Float(n - 1)), at: 84)
      for stop in fill.stops {
        stops += [Half(SwiftUIGradient.renderBoxComponent(stop.r)), Half(SwiftUIGradient.renderBoxComponent(stop.g)),
                  Half(SwiftUIGradient.renderBoxComponent(stop.b)), Half(Float(stop.a))]
      }
      // The lookup reads stop i + 1 also at t = 1 (mixed by 0): repeat the last.
      stops += stops.suffix(4)
    }

    private mutating func put<T>(_ value: T, at offset: Int) {
      withUnsafeBytes(of: value) { bytes in for (i, b) in bytes.enumerated() { globals[offset + i] = b } }
    }

    private mutating func put(_ value: SIMD2<Float>, at offset: Int) {
      put(value.x, at: offset)
      put(value.y, at: offset + 4)
    }

    /// `RB::Coverage::set_primitive_rect`: the unit square → the rect in pixels (Double, then Float) → NDC, by
    /// RenderBox's viewport scale (2/width, −2/height as Floats) and a fused (−1, 1); and the rect's aspect, width × its
    /// reciprocal height estimate.
    static func primitiveRect(_ origin: SIMD2<Float>, _ size: SIMD2<Float>, _ t: RBAffine, _ v: (x: Float, y: Float))
      -> (m0: SIMD2<Float>, m1: SIMD2<Float>, m2: SIMD2<Float>, aspect: Float) {
      let w = Double(size.x), h = Double(size.y), x = Double(origin.x), y = Double(origin.y)
      let s = SIMD2<Float>(v.x, -v.y)
      let m0 = SIMD2<Float>(Float(t.a * w), Float(t.b * w)) * s
      let m1 = SIMD2<Float>(Float(t.c * h), Float(t.d * h)) * s
      let tx = fmaD(t.c, y, fmaD(t.a, x, t.tx))
      let ty = fmaD(t.d, y, fmaD(t.b, x, t.ty))
      let m2 = SIMD2<Float>(Float(-1).addingProduct(Float(tx), s.x), Float(1).addingProduct(Float(ty), s.y))
      return (m0, m1, m2, RBFloat.reciprocal(size.y) * size.x)
    }

    /// `RB::Fill::Gradient::set_gradient_geometry`: pixel space → the gradient's space, then NDC → that.
    static func gradientGeometry(_ shading: SwiftUIGradient.Fill.Shading, _ ctm: RBAffine, _ surface: (width: Int, height: Int))
      -> (g0: SIMD2<Float>, g1: SIMD2<Float>, g2: SIMD2<Float>, scale: Float, offset: Float, radial: Bool)? {
      guard var x = ctm.inverted() else { return nil }
      var scale: Float = 0, offset: Float = 0, radial = false
      switch shading {
      case let .axial(start, end):
        let p0 = SIMD2<Float>(Float(start.x), Float(start.y)), p1 = SIMD2<Float>(Float(end.x), Float(end.y))
        let d = p1 - p0
        let length2 = d.x * d.x + d.y * d.y
        // 1/√length², as RenderBox gets it: the estimate and two Newton steps (frsqrte, frsqrts).
        var r = RBFloat.rsqrtEstimate(length2)
        r = RBFloat.rsqrtStep(length2, r * r) * r
        r = r * RBFloat.rsqrtStep(length2, r * r)
        let u = d * r
        let perpendicular = -r * u.y
        let along = u * r
        x.tx -= Double(p0.x)
        x.ty -= Double(p0.y)
        x = x * RBAffine(a: Double(along.x), b: Double(perpendicular), c: Double(along.y), d: Double(along.x), tx: 0, ty: 0)
      case let .radial(center, startRadius, endRadius):
        let c = SIMD2<Float>(Float(center.x), Float(center.y))
        x.tx -= Double(c.x)
        x.ty -= Double(c.y)
        let r0 = Float(startRadius), r1 = Float(endRadius)
        var span = r0 - r1
        if abs(span) < 0.0078125 { span = Float(signOf: span, magnitudeOf: 0.0078125) }
        scale = -1 / span
        offset = r0 / span
        radial = true
      }
      let hx = Double(surface.width) * 0.5, hy = Double(surface.height) * 0.5
      let g0 = SIMD2<Float>(Float(x.a * hx), Float(x.b * hx))
      let g1 = SIMD2<Float>(Float(x.c * -hy), Float(x.d * -hy))
      let g2 = SIMD2<Float>(Float(fmaD(x.c, hy, fmaD(x.a, hx, x.tx))), Float(fmaD(x.d, hy, fmaD(x.b, hx, x.ty))))
      return (g0, g1, g2, scale, offset, radial)
    }
  }

  // MARK: The GPU

  final class Renderer: @unchecked Sendable {
    static let shared: Renderer? = Renderer()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let noise: MTLTexture
    let lock = NSLock()

    private init?() {
      guard let device = MetalDevice.preferred, let queue = device.makeCommandQueue() else { return nil }
      let options = MTLCompileOptions()
      options.mathMode = .fast
      guard let library = try? device.makeLibrary(source: shaderSource, options: options),
            let vertex = library.makeFunction(name: "dew_gradient_vertex"), let fragment = library.makeFunction(name: "dew_gradient_fragment")
      else { return nil }
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = vertex
      descriptor.fragmentFunction = fragment
      descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
      guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
      // RenderBox's noise texture: 32 × 32 BGRA8, its values as read (PublicGradient.noiseTile).
      let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 32, height: 32, mipmapped: false)
      td.usage = .shaderRead
      guard let noise = device.makeTexture(descriptor: td) else { return nil }
      var bgra = [UInt8](repeating: 255, count: 32 * 32 * 4)
      let tile = PublicGradient.noiseTile
      for i in 0..<1024 {
        bgra[i * 4] = tile[i * 3 + 2]
        bgra[i * 4 + 1] = tile[i * 3 + 1]
        bgra[i * 4 + 2] = tile[i * 3]
      }
      noise.replace(region: MTLRegionMake2D(0, 0, 32, 32), mipmapLevel: 0, withBytes: bgra, bytesPerRow: 128)
      self.device = device
      self.queue = queue
      self.pipeline = pipeline
      self.noise = noise
    }

    func render(_ draw: Draw) -> Output? {
      lock.lock()
      defer { lock.unlock() }
      // RenderBox's padded surface on the GPU, then the layer's own pixels copied out into a surface the layer shows.
      if padded.map({ $0.width != draw.surface.width || $0.height != draw.surface.height }) ?? true {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: draw.surface.width, height: draw.surface.height, mipmapped: false)
        td.usage = .renderTarget
        td.storageMode = .private
        padded = device.makeTexture(descriptor: td)
      }
      let props: [IOSurfacePropertyKey: Any] = [.width: draw.pixels.width, .height: draw.pixels.height, .bytesPerElement: 4,
                                                .pixelFormat: UInt32(0x4247_5241)]  // 'BGRA'
      guard let padded, let surface = IOSurface(properties: props) else { return nil }
      // Tagged sRGB, as RenderBox's own surface is: Core Animation then matches it to the display the same way (on a
      // display that isn't sRGB, an untagged surface was 1-2 levels off everywhere: a test Mac, 2x).
      if let space = CGColorSpace(name: GradientMetal.surfaceSpace), let list = space.copyPropertyList() {
        IOSurfaceSetValue(unsafeBitCast(surface, to: IOSurfaceRef.self), kIOSurfaceColorSpace, list)
      }
      let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: draw.pixels.width, height: draw.pixels.height, mipmapped: false)
      td.usage = .shaderRead
      td.storageMode = .shared
      guard let shown = device.makeTexture(descriptor: td, iosurface: unsafeBitCast(surface, to: IOSurfaceRef.self), plane: 0),
            let buffer = queue.makeCommandBuffer() else { return nil }
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = padded
      pass.colorAttachments[0].loadAction = .clear
      pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      pass.colorAttachments[0].storeAction = .store
      guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
      encoder.setRenderPipelineState(pipeline)
      draw.globals.withUnsafeBytes { bytes in
        encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
      }
      draw.stops.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
      encoder.setFragmentTexture(noise, index: 0)
      for strip in draw.strips {
        guard let indices = strip.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }) else { continue }
        encoder.drawIndexedPrimitives(type: .triangleStrip, indexCount: strip.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
      }
      encoder.endEncoding()
      guard let blit = buffer.makeBlitCommandEncoder() else { return nil }
      blit.copy(from: padded, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: draw.pixels.width, height: draw.pixels.height, depth: 1),
                to: shown, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
      blit.endEncoding()
      buffer.commit()
      buffer.waitUntilCompleted()
      guard buffer.status == .completed else { return nil }
      return Output(surface: surface)
    }

    private var padded: MTLTexture?
  }

  /// The color space the surface is tagged with (sRGB; a test harness tags it otherwise to see Core Animation read it).
  nonisolated(unsafe) static var surfaceSpace: CFString = CGColorSpace.sRGB

  /// RenderBox's `primitive_gradient_vertex` and `primitive_gradient_fragment` for one plain gradient fill (pad, even
  /// stops, no clip, normal blend over a cleared surface), with the same operations in the same precision.
  static let shaderSource = """
  #include <metal_stdlib>
  using namespace metal;

  struct Globals {
    float2 m0, m1, m2;
    float2 g0, g1, g2;
    float4 inset;
    float aspect, scale, offset, depth;
    uint radial;
    half last;
  };

  struct Vertex {
    float4 position [[position]];
    float2 shape;
    float2 coord;
  };

  vertex Vertex dew_gradient_vertex(ushort vid [[vertex_id]], constant Globals& g [[buffer(0)]]) {
    ushort k = vid & 3;
    float2 c = float2((k == 0 || k == 3) ? 0.0f : 1.0f, k > 1 ? 1.0f : 0.0f);
    if (vid > 3) {
      float v = g.inset[k];
      float2 o = select(float2(v), -float2(v), c > 0.5f);
      o.x = o.x / g.aspect;
      c = c + o;
    }
    float2 p = fma(float2(c.x), g.m0, fma(float2(c.y), g.m1, g.m2));
    Vertex out;
    out.position = float4(p, g.depth, 1.0f);
    float2 s = c - 0.5f;
    out.shape = float2(g.aspect * s.x, s.y);
    out.coord = fma(float2(p.x), g.g0, fma(float2(p.y), g.g1, g.g2));
    return out;
  }

  fragment half4 dew_gradient_fragment(Vertex in [[stage_in]], constant Globals& g [[buffer(0)]],
                                        constant half4* stops [[buffer(1)]], texture2d<half> noise [[texture(0)]]) {
    half t;
    if (g.radial != 0) {
      t = half(fast::sqrt(dot(in.coord, in.coord)) * g.scale + g.offset);
    } else {
      t = half(in.coord.x);
    }
    half u = saturate(saturate(t)) * g.last;
    short i = short(u);
    half f = fract(u);
    half4 c = mix(stops[i], stops[i + 1], f);
    constexpr sampler nearest(coord::normalized, address::repeat, filter::nearest);
    half3 n = noise.sample(nearest, in.position.xy * 0.03125f).rgb;
    half3 d = fma(n, half3(as_type<half>(ushort(0x2004))), half3(as_type<half>(ushort(0x9C04))));
    half3 rgb = fma(d, half3(c.a), c.rgb);
    return half4(rgb, c.a);
  }
  """
}

// MARK: RenderBox's CPU arithmetic

/// `RB::AffineTransform`: Doubles, multiplied and inverted in RenderBox's order (fused where it fuses).
struct RBAffine: Equatable {
  var a, b, c, d, tx, ty: Double

  func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) { (a * x + c * y + tx, b * x + d * y + ty) }

  /// `RB::operator*(lhs, rhs)`: lhs applied first.
  static func * (lhs: RBAffine, rhs: RBAffine) -> RBAffine {
    RBAffine(a: fmaD(rhs.c, lhs.b, rhs.a * lhs.a), b: fmaD(rhs.d, lhs.b, rhs.b * lhs.a),
             c: fmaD(rhs.c, lhs.d, rhs.a * lhs.c), d: fmaD(rhs.d, lhs.d, rhs.b * lhs.c),
             tx: fmaD(rhs.a, lhs.tx, fmaD(rhs.c, lhs.ty, rhs.tx)), ty: fmaD(rhs.b, lhs.tx, fmaD(rhs.d, lhs.ty, rhs.ty)))
  }

  /// `RB::AffineTransform::invert`.
  func inverted() -> RBAffine? {
    let det = fmaD(a, d, -(c * b))
    guard det != 0 else { return nil }
    let inv = 1 / det
    let c1 = c * inv, b1 = b * inv, d1 = d * inv, a1 = a * inv
    return RBAffine(a: d1, b: -b1, c: -c1, d: a1, tx: fmaD(c1, ty, -(tx * d1)), ty: fmaD(b1, tx, -(ty * a1)))
  }
}

/// RenderBox's `RB::Rect` steps for an axis-aligned transform, in Float.
enum RBRect {
  /// `RB::operator*(Rect, AffineTransform)`: moved only, or both corners through the transform (Double, then Float).
  static func transformed(_ origin: SIMD2<Float>, _ size: SIMD2<Float>, _ t: RBAffine) -> (origin: SIMD2<Float>, size: SIMD2<Float>) {
    if t.a == 1, t.d == 1 { return (origin + SIMD2<Float>(Float(t.tx), Float(t.ty)), size) }
    let far = size + origin
    let p0 = SIMD2<Float>(Float(fmaD(Double(origin.x), t.a, t.tx)), Float(fmaD(Double(origin.y), t.d, t.ty)))
    let p1 = SIMD2<Float>(Float(fmaD(Double(far.x), t.a, t.tx)), Float(fmaD(Double(far.y), t.d, t.ty)))
    let lo = pointwiseMin(p0, p1), hi = pointwiseMax(p0, p1)
    return (lo, hi - lo)
  }

  /// `RB::Rect::is_integral(0.005)`: both corners within 0.005 above a whole pixel.
  static func isIntegral(_ origin: SIMD2<Float>, _ size: SIMD2<Float>) -> Bool {
    let far = size + origin
    return [origin.x, origin.y, far.x, far.y].allSatisfy { $0 - $0.rounded(.down) <= 0.005 }
  }
}

/// `x × y + z`, one rounding.
@inline(__always)
func fmaD(_ x: Double, _ y: Double, _ z: Double) -> Double { z.addingProduct(x, y) }

/// The arm64 estimate instructions RenderBox's CPU code uses, done in software to the Arm architecture's definition
/// (FPRSqrtEstimate / FPRSqrtStepFused, single precision), so the same bits come out anywhere.
enum RBFloat {
  /// FRSQRTE for a positive normal Float.
  static func rsqrtEstimate(_ x: Float) -> Float {
    let bits = x.bitPattern
    let exponent = Int((bits >> 23) & 0xFF)
    guard x > 0, exponent != 0, exponent != 0xFF else { return 1 / x.squareRoot() }
    let fraction = UInt64(bits & 0x7F_FFFF) << 29  // as a 52-bit fraction
    let scaled = exponent & 1 == 0 ? Int(256 | (fraction >> 44)) : Int(128 | (fraction >> 45))
    let resultExponent = (380 - exponent) / 2
    var a = scaled
    if a < 256 { a = a * 2 + 1 } else { a = (((a >> 1) << 1) + 1) * 2 }
    var b = 512
    while a * (b + 1) * (b + 1) < (1 << 28) { b += 1 }
    let estimate = (b + 1) / 2
    return Float(bitPattern: UInt32(resultExponent & 0xFF) << 23 | UInt32(estimate & 0xFF) << 15)
  }

  /// FRECPE for a positive normal Float.
  static func reciprocalEstimate(_ x: Float) -> Float {
    let bits = x.bitPattern
    let exponent = Int((bits >> 23) & 0xFF)
    guard x > 0, exponent != 0, exponent < 253 else { return 1 / x }
    let scaled = 256 | Int((UInt64(bits & 0x7F_FFFF) << 29) >> 44)
    let estimate = ((1 << 19) / (scaled * 2 + 1) + 1) / 2
    return Float(bitPattern: UInt32(253 - exponent) << 23 | UInt32(estimate & 0xFF) << 15)
  }

  /// 1/x as RenderBox's CPU code gets it: FRECPE, then two FRECPS steps ((2 − a × b), fused).
  static func reciprocal(_ x: Float) -> Float {
    var r = reciprocalEstimate(x)
    r = Float(2).addingProduct(-x, r) * r
    return r * Float(2).addingProduct(-x, r)
  }

  /// FRSQRTS: (3 − a × b) / 2, fused.
  static func rsqrtStep(_ a: Float, _ b: Float) -> Float { Float(3).addingProduct(-a, b) / 2 }
}
