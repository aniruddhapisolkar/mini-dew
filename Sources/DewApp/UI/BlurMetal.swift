import CoreGraphics
import DewCore
import Foundation
import Metal

/// The public route to the cards' shadow slice (`DEW_RENDER=public`): RenderBox's GPU
/// blur done again by the app's own Metal shaders, on the same GPU as the app, with public API only.
///
/// What RenderBox does for SwiftUI's `Cast` (its own description of the list, 19 Nov 2026; its arm64 code and its
/// Metal library's `filter_blur_fragment`):
/// - each layer is drawn at a filter scale `min(1, 5.25 / (radius × device scale))` (0.875 for the 6 pt lift at 1x, 0.4375
///   at 2x), so its blur is 5.25 layer pixels; the contact layer's 0.5 pt offset lands on a whole pixel;
/// - the fill is black at the opacity as a half (0.219971), times the shape's coverage;
/// - the blur is separable: per pass, pairs of linear taps from `NarrowBlurKernel` (exp(−i²/2σ²) for i in 1…15, the center
///   halved into the first pair, normalized by 1 + 2Σ; pair k at 2k + w(2k+1)/(w(2k)+w(2k+1)) with that sum as its
///   weight; 4 pairs up to σ² 12.25, 6 up to 30.25, 8 above; pairs under 1/2048 dropped; the first pair takes the rest of
///   the half), sampled −offset then +offset and summed by fma in Float, written as halves;
/// - the layer is drawn back at the device scale (linear) and the layers composited source-over.
///
/// Not every detail of RenderBox's could be read (its coverage of a continuous corner, its passes' textures and
/// clamps); `BlurMetal.exactness` in the return says how close this is.
enum BlurMetal {
  /// The details the code didn't settle, as a test harness tried them (19 Nov 2026); the defaults fit best.
  struct Variant {
    var horizontalFirst = true
    var halfComposite = false
    /// The layer's own texture (the fill) and the blur passes' textures: 8-bit (`.rgba8Unorm`) or half float.
    var source8 = true
    var pass8 = true
    /// Where the scaled layer's texels sit in the output, in layer pixels (0: texel centers at (p + 0.5) × scale).
    var shift: Float = 0
    /// Draw the layer back as a quad over its own extent with interpolated texture coordinates (RenderBox's way).
    var quad = true
    /// A shape off whole pixels gets RenderBox's 2-pixel ramp (coverage of the shape under a 2-pixel box) instead of area
    /// coverage.
    var rampAA = false
  }
  nonisolated(unsafe) static var variant = Variant()

  /// The picture's alpha, rows from the top (`RenderBoxShadow.alpha`'s shape); nil when Metal can't.
  static func alpha(canvas: CGSize, card: CGRect, cornerRadius: CGFloat, continuous: Bool, layers: [RenderBoxShadow.Layer],
                    scale: CGFloat) -> (alpha: [UInt8], width: Int, height: Int)? {
    guard let renderer = Renderer.shared else { return nil }
    let width = Int((canvas.width * scale).rounded()), height = Int((canvas.height * scale).rounded())
    guard width > 0, height > 0 else { return nil }
    return renderer.render(width: width, height: height, card: card, cornerRadius: cornerRadius, continuous: continuous, layers: layers,
                           scale: scale)
  }

  // MARK: NarrowBlurKernel

  struct Kernel {
    var offsets: [Float]
    var weights: [Float]
  }

  /// RenderBox's `NarrowBlurKernel::construct(σ²)`.
  static func kernel(variance s: Float) -> Kernel {
    let inv = 1 / (2 * Double(s))
    var w = [Double](repeating: 0, count: 16)
    var sum = 0.0
    for i in 1...15 {
      w[i] = exp(-Double(i * i) * inv)
      sum += w[i]
    }
    let norm = 1 / (1 + 2 * sum)
    for i in 1...15 { w[i] *= norm }
    w[0] = norm * 0.5
    var offsets = [Float](repeating: 0, count: 8), weights = [Float](repeating: 0, count: 8)
    var total = 0.0
    for k in 0..<8 {
      let a = w[2 * k], b = w[2 * k + 1]
      let weight = Float(a + b)
      var offset = Float(b / Double(weight) + Double(2 * k))
      var kept = weight
      // RenderBox's limits (read from its constants, macOS 26.6.2): 4 pairs up to σ² 12.25, 6 up to 27.5625,
      // and a pair under 0.002 dropped.
      if (k > 3 && s <= 12.25) || (k > 5 && s <= 27.5625) || Double(weight) < 0.002 {
        offset = 0
        kept = 0
      }
      offsets[k] = offset
      weights[k] = kept
      total += Double(kept)
    }
    weights[0] = Float(0.5 - total + Double(weights[0]))
    return Kernel(offsets: offsets, weights: weights)
  }

  // MARK: The GPU

  private final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let blur: MTLRenderPipelineState
    let blur8: MTLRenderPipelineState
    let fill: MTLRenderPipelineState
    let quad: MTLRenderPipelineState
    let fill16: MTLRenderPipelineState
    let composite: MTLRenderPipelineState
    let composite16: MTLRenderPipelineState
    let convert: MTLRenderPipelineState
    let linear: MTLSamplerState
    let nearest: MTLSamplerState

    nonisolated(unsafe) static let shared: Renderer? = Renderer()

    init?() {
      guard let device = MetalDevice.preferred, let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.source, options: nil),
            let vertex = library.makeFunction(name: "dew_blur_vertex"), let blurFn = library.makeFunction(name: "dew_blur_fragment"),
            let compositeFn = library.makeFunction(name: "dew_composite_fragment"), let convertFn = library.makeFunction(name: "dew_convert_fragment"),
            let fillFn = library.makeFunction(name: "dew_fill_fragment"), let quadVertex = library.makeFunction(name: "dew_quad_vertex"),
            let quadFragment = library.makeFunction(name: "dew_quad_fragment")
      else { return nil }
      func pipeline(_ fragment: MTLFunction, _ format: MTLPixelFormat, blend: Bool, vertexFunction: MTLFunction? = nil) -> MTLRenderPipelineState? {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vertexFunction ?? vertex
        d.fragmentFunction = fragment
        d.colorAttachments[0].pixelFormat = format
        if blend {
          d.colorAttachments[0].isBlendingEnabled = true
          d.colorAttachments[0].sourceRGBBlendFactor = .one
          d.colorAttachments[0].sourceAlphaBlendFactor = .one
          d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
          d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        return try? device.makeRenderPipelineState(descriptor: d)
      }
      let s = MTLSamplerDescriptor()
      s.minFilter = .linear
      s.magFilter = .linear
      s.sAddressMode = .clampToZero
      s.tAddressMode = .clampToZero
      s.normalizedCoordinates = true
      let n = MTLSamplerDescriptor()
      n.minFilter = .nearest
      n.magFilter = .nearest
      n.sAddressMode = .clampToZero
      n.tAddressMode = .clampToZero
      guard let blur = pipeline(blurFn, .rgba16Float, blend: false), let blur8 = pipeline(blurFn, .rgba8Unorm, blend: false),
            let fill = pipeline(fillFn, .rgba8Unorm, blend: false), let quad = pipeline(quadFragment, .rgba8Unorm, blend: true, vertexFunction: quadVertex), let fill16 = pipeline(fillFn, .rgba16Float, blend: false), let composite = pipeline(compositeFn, .rgba8Unorm, blend: true),
            let composite16 = pipeline(compositeFn, .rgba16Float, blend: true), let convert = pipeline(convertFn, .rgba8Unorm, blend: false),
            let linear = device.makeSamplerState(descriptor: s), let nearest = device.makeSamplerState(descriptor: n) else { return nil }
      self.device = device
      self.queue = queue
      self.blur = blur
      self.blur8 = blur8
      self.fill = fill
      self.quad = quad
      self.fill16 = fill16
      self.composite = composite
      self.composite16 = composite16
      self.convert = convert
      self.linear = linear
      self.nearest = nearest
    }

    struct BlurUniforms {
      var size: SIMD2<Float>
      var direction: SIMD2<Float>
      var count: Int32
      var pad: Int32 = 0
      var offsets: (Float, Float, Float, Float, Float, Float, Float, Float)
      var weights: (Float, Float, Float, Float, Float, Float, Float, Float)
    }

    struct CompositeUniforms {
      /// Output pixel → layer texture coordinates (normalized): uv = (p × scale − origin) / size.
      var scale: Float
      var pad: Float = 0
      var origin: SIMD2<Float>
      var size: SIMD2<Float>
    }

    func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat) -> MTLTexture? {
      let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
      d.usage = [.renderTarget, .shaderRead]
      d.storageMode = .shared
      return device.makeTexture(descriptor: d)
    }

    func render(width: Int, height: Int, card: CGRect, cornerRadius: CGFloat, continuous: Bool, layers: [RenderBoxShadow.Layer],
                scale: CGFloat) -> (alpha: [UInt8], width: Int, height: Int)? {
      let variant = BlurMetal.variant
      guard let out = texture(width, height, variant.halfComposite ? .rgba16Float : .rgba8Unorm), let commands = queue.makeCommandBuffer()
      else { return nil }
      let clear = MTLRenderPassDescriptor()
      clear.colorAttachments[0].texture = out
      clear.colorAttachments[0].loadAction = .clear
      clear.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      clear.colorAttachments[0].storeAction = .store
      commands.makeRenderCommandEncoder(descriptor: clear)?.endEncoding()
      var keep: [MTLTexture] = []
      for layer in layers {
        let rpx = layer.blur * scale
        let ls = min(1, 5.25 / rpx)
        let k = ls * scale  // layer pixels per point
        let dy = (layer.y * scale).rounded() / scale
        let shape = card.offsetBy(dx: 0, dy: dy)
        // The layer's texture: the whole canvas at the layer scale, rounded up.
        let lw = Int((CGFloat(width) * ls).rounded(.up)), lh = Int((CGFloat(height) * ls).rounded(.up))
        guard let coverage = texture(lw, lh, .r32Float), let source = texture(lw, lh, variant.source8 ? .rgba8Unorm : .rgba16Float),
              let across = texture(lw, lh, variant.pass8 ? .rgba8Unorm : .rgba16Float),
              let blurred = texture(lw, lh, variant.pass8 ? .rgba8Unorm : .rgba16Float) else { return nil }
        // Coverage on the CPU (Core Graphics, a float context); the fill pass multiplies it by the opacity as a half and
        // writes the layer's texture, so the GPU rounds it as RenderBox's fill is rounded.
        var cover = [Float](repeating: 0, count: lw * lh)
        do {
          let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          var rgbaCover = [Float](repeating: 0, count: lw * lh * 4)
          rgbaCover.withUnsafeMutableBytes { c in
            guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
                  let ctx = CGContext(data: c.baseAddress, width: lw, height: lh, bitsPerComponent: 32, bytesPerRow: lw * 16, space: space,
                                      bitmapInfo: info) else { return }
            ctx.translateBy(x: 0, y: CGFloat(lh))
            ctx.scaleBy(x: k, y: -k)
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.addPath(continuous ? Shapes.continuous(shape, radius: cornerRadius) : Shapes.circular(shape, radius: cornerRadius))
            ctx.fillPath()
          }
          for i in 0..<(lw * lh) { cover[i] = rgbaCover[i * 4 + 3] }
        }
        let onWholePixels = [shape.minX, shape.minY, shape.maxX, shape.maxY].allSatisfy { ($0 * k).rounded() == $0 * k }
        if variant.rampAA, !onWholePixels {
          cover = Self.rampCoverage(shape, cornerRadius: cornerRadius, continuous: continuous, k: k, width: lw, height: lh)
        }
        cover.withUnsafeBytes { coverage.replace(region: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: lw * 4) }
        do {
          let pass = MTLRenderPassDescriptor()
          pass.colorAttachments[0].texture = source
          pass.colorAttachments[0].loadAction = .dontCare
          pass.colorAttachments[0].storeAction = .store
          guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
          encoder.setRenderPipelineState(variant.source8 ? fill : fill16)
          var opacity = Float(Half(Float(layer.alpha)))
          encoder.setFragmentBytes(&opacity, length: 4, index: 0)
          encoder.setFragmentTexture(coverage, index: 0)
          encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
          encoder.endEncoding()
        }
        let sigma = Float(rpx * ls)
        let kernel = BlurMetal.kernel(variance: sigma * sigma)
        // The shader's mode: 8 pairs when the 7th is kept, else 6 (5th), 4 (3rd) or 2.
        let w = kernel.weights
        let count = w[6] > 0 ? 8 : w[4] > 0 ? 6 : w[2] > 0 ? 4 : 2
        let passes: [(MTLTexture, MTLTexture, SIMD2<Float>)] = variant.horizontalFirst
          ? [(source, across, SIMD2(1, 0)), (across, blurred, SIMD2(0, 1))]
          : [(source, across, SIMD2(0, 1)), (across, blurred, SIMD2(1, 0))]
        for (from, to, direction) in passes {
          let pass = MTLRenderPassDescriptor()
          pass.colorAttachments[0].texture = to
          pass.colorAttachments[0].loadAction = .dontCare
          pass.colorAttachments[0].storeAction = .store
          guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
          encoder.setRenderPipelineState(variant.pass8 ? blur8 : blur)
          var u = BlurUniforms(size: SIMD2(Float(lw), Float(lh)), direction: direction, count: Int32(count),
                               offsets: (kernel.offsets[0], kernel.offsets[1], kernel.offsets[2], kernel.offsets[3], kernel.offsets[4], kernel.offsets[5],
                                         kernel.offsets[6], kernel.offsets[7]),
                               weights: (kernel.weights[0], kernel.weights[1], kernel.weights[2], kernel.weights[3], kernel.weights[4], kernel.weights[5],
                                         kernel.weights[6], kernel.weights[7]))
          encoder.setFragmentBytes(&u, length: MemoryLayout<BlurUniforms>.stride, index: 0)
          encoder.setFragmentTexture(from, index: 0)
          encoder.setFragmentSamplerState(linear, index: 0)
          encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
          encoder.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = out
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        if variant.quad, !variant.halfComposite {
          // The quad: the layer's texture over its own extent in output pixels (lw / ls wide), texture coordinates 0…1.
          encoder.setRenderPipelineState(quad)
          var q = SIMD4<Float>(Float(CGFloat(lw) / ls), Float(CGFloat(lh) / ls), Float(width), Float(height))
          encoder.setVertexBytes(&q, length: 16, index: 0)
          encoder.setFragmentTexture(blurred, index: 0)
          encoder.setFragmentSamplerState(ls == 1 ? nearest : linear, index: 0)
          encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
          encoder.endEncoding()
          keep += [coverage, source, across, blurred]
          continue
        }
        encoder.setRenderPipelineState(variant.halfComposite ? composite16 : composite)
        var u = CompositeUniforms(scale: Float(ls), origin: SIMD2(repeating: ls == 1 ? 0 : variant.shift), size: SIMD2(Float(lw), Float(lh)))
        encoder.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
        encoder.setFragmentTexture(blurred, index: 0)
        encoder.setFragmentSamplerState(ls == 1 ? nearest : linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        keep += [coverage, source, across, blurred]
      }
      var final = out
      if variant.halfComposite {
        guard let eight = texture(width, height, .rgba8Unorm) else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = eight
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(convert)
        encoder.setFragmentTexture(out, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        final = eight
      }
      commands.commit()
      commands.waitUntilCompleted()
      _ = keep
      var rgba = [UInt8](repeating: 0, count: width * height * 4)
      rgba.withUnsafeMutableBytes { final.getBytes($0.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
      return (stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }, width, height)
    }

    /// The shape's coverage under a 2 × 2 layer-pixel box centered on each pixel (RenderBox's anti-aliasing for a shape off
    /// whole pixels: grown by one pixel each side, a linear ramp across), from an 8× supersampled fill.
    static func rampCoverage(_ shape: CGRect, cornerRadius: CGFloat, continuous: Bool, k: CGFloat, width: Int, height: Int) -> [Float] {
      let n = 8
      let hw = width * n, hh = height * n
      var fine = [UInt8](repeating: 0, count: hw * hh)
      fine.withUnsafeMutableBytes { b in
        guard let ctx = CGContext(data: b.baseAddress, width: hw, height: hh, bitsPerComponent: 8, bytesPerRow: hw, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return }
        ctx.translateBy(x: 0, y: CGFloat(hh))
        ctx.scaleBy(x: k * CGFloat(n), y: -k * CGFloat(n))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.addPath(continuous ? Shapes.continuous(shape, radius: cornerRadius) : Shapes.circular(shape, radius: cornerRadius))
        ctx.fillPath()
      }
      // Rows then columns: the mean over 2n fine samples centered on each coarse pixel center.
      var rows = [Float](repeating: 0, count: width * hh)
      for y in 0..<hh {
        var prefix = [Float](repeating: 0, count: hw + 1)
        for x in 0..<hw { prefix[x + 1] = prefix[x] + Float(fine[y * hw + x]) / 255 }
        for cx in 0..<width {
          let c = cx * n + n / 2
          let a = max(0, c - n), b = min(hw, c + n)
          rows[y * width + cx] = (prefix[b] - prefix[a]) / Float(2 * n)
        }
      }
      var out = [Float](repeating: 0, count: width * height)
      for cx in 0..<width {
        var prefix = [Float](repeating: 0, count: hh + 1)
        for y in 0..<hh { prefix[y + 1] = prefix[y] + rows[y * width + cx] }
        for cy in 0..<height {
          let c = cy * n + n / 2
          let a = max(0, c - n), b = min(hh, c + n)
          out[cy * width + cx] = (prefix[b] - prefix[a]) / Float(2 * n)
        }
      }
      return out
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 position [[position]]; };
    vertex V dew_blur_vertex(uint id [[vertex_id]]) {
      float2 p = float2((id & 1) ? 1.0 : -1.0, (id & 2) ? -1.0 : 1.0);
      V v; v.position = float4(p, 0, 1); return v;
    }
    struct BlurUniforms { float2 size; float2 direction; int count; int pad; float offsets[8]; float weights[8]; };
    fragment half4 dew_blur_fragment(V in [[stage_in]], constant BlurUniforms &u [[buffer(0)]], texture2d<half> t [[texture(0)]],
                                      sampler s [[sampler(0)]]) {
      float2 uv = in.position.xy / u.size;
      float2 step = u.direction / u.size;
      float4 acc = 0;
      for (int k = 0; k < u.count; k++) {
        float2 o = step * u.offsets[k];
        float4 a = float4(t.sample(s, uv - o));
        acc = fma(a, float4(u.weights[k]), acc);
        float4 b = float4(t.sample(s, uv + o));
        acc = fma(b, float4(u.weights[k]), acc);
      }
      return half4(acc);
    }
    struct CompositeUniforms { float scale; float pad; float2 origin; float2 size; };
    fragment half4 dew_composite_fragment(V in [[stage_in]], constant CompositeUniforms &u [[buffer(0)]], texture2d<half> t [[texture(0)]],
                                           sampler s [[sampler(0)]]) {
      float2 uv = (in.position.xy * u.scale - u.origin) / u.size;
      return t.sample(s, uv);
    }
    struct Q { float4 position [[position]]; float2 uv [[center_no_perspective]]; };
    vertex Q dew_quad_vertex(uint id [[vertex_id]], constant float4 &e [[buffer(0)]]) {
      float2 c = float2((id & 1) ? 1.0 : 0.0, (id & 2) ? 1.0 : 0.0);
      float2 px = c * e.xy;
      Q q; q.position = float4(px.x / e.z * 2 - 1, 1 - px.y / e.w * 2, 0, 1); q.uv = c; return q;
    }
    fragment half4 dew_quad_fragment(Q in [[stage_in]], texture2d<half> t [[texture(0)]], sampler s [[sampler(0)]]) {
      return t.sample(s, in.uv);
    }
    fragment half4 dew_fill_fragment(V in [[stage_in]], constant float &opacity [[buffer(0)]], texture2d<float> c [[texture(0)]]) {
      half a = half(c.read(uint2(in.position.xy)).r) * half(opacity);
      return half4(0, 0, 0, a);
    }
    fragment half4 dew_convert_fragment(V in [[stage_in]], texture2d<half> t [[texture(0)]]) {
      return t.read(uint2(in.position.xy));
    }
    """
  }
}
