import CoreGraphics
import DewCore
import Dispatch
import Foundation

/// The CPU counterpart of `GradientMetal`, for a fill the GPU route doesn't port: every pixel goes through the
/// arithmetic RenderBox's gradient shader does (read from its Metal library's `primitive_gradient_fragment`), and the
/// finished 8-bit picture is handed to Core Animation as a `CGImage`. Not quite exact: t comes from the CPU's own
/// plane, not the GPU's interpolation, so about 1 pixel in 100,000 lands across a half's rounding edge and is 1 level
/// off (19 Nov 2026: 91 of 8.5M).
///
/// Per pixel, in RenderBox's order and precision: 1. the gradient's value t at the pixel's center, in Float (axial: the
/// projection on the axis; radial: the distance from the center over the radius), rounded to half precision; 2. t
/// clamped to 0...1; the stops (33 even ones here) are looked up as RenderBox does: `u = t × (n − 1)`, the stop below
/// `u` and the one above, mixed by `fract(u)`, all in half precision. The stops' colors reach the shader as halves of
/// `SwiftUIGradient.renderBoxComponent` (SwiftUI's two Float conversions); 3. the dither: a 32 × 32 noise tile (one
/// 8-bit value per channel, `noiseTile`), sampled at the pixel's position in the layer, taken to `n × 2/255 − 1/255`
/// (in half, by RenderBox's two half constants) and added to the color, in half; 4. the 8-bit write: the half value ×
/// 255, rounded to nearest.
///
/// The tile was read once (19 Nov 2026, macOS 26.6.2) from RenderBox's output: flat fills at all 15,361 half
/// values in 0...1 fixed every texel's noise value with no ambiguity; nothing is read at run time.
enum PublicGradient {
  /// The picture `fill` gives in a layer `pixels` big, drawn at `scale` pixels per point; nil if it can't be drawn.
  /// Opaque 8-bit sRGB, one row after another from the layer's top.
  static func image(_ fill: SwiftUIGradient.Fill, pixels: (width: Int, height: Int), scale: CGFloat) -> CGImage? {
    let width = pixels.width, height = pixels.height
    guard width > 0, height > 0, fill.stops.count >= 2 else { return nil }
    guard let plan = Plan(fill, scale: scale) else { return nil }
    let bytesPerRow = width * 4
    let data = NSMutableData(length: bytesPerRow * height)!
    let base = data.mutableBytes.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)
    let tile = Self.dither
    // Rows in bands across the cores: each pixel depends only on its own position.
    let bands = min(height, max(1, ProcessInfo.processInfo.activeProcessorCount * 4))
    DispatchQueue.concurrentPerform(iterations: bands) { band in
      let y0 = band * height / bands, y1 = (band + 1) * height / bands
      for y in y0..<y1 {
        let row = base + y * bytesPerRow
        let tileRow = (y & 31) * 32
        for x in 0..<width {
          let color = plan.color(x: x, y: y)
          let d = tileRow + (x & 31)
          let p = row + x * 4
          p[0] = write(color.r, tile.r[d])
          p[1] = write(color.g, tile.g[d])
          p[2] = write(color.b, tile.b[d])
          p[3] = 255
        }
      }
    }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)
  }

  /// The color plus its dither offset, in half, written as 8 bits (the half × 255 is exact in Float).
  @inline(__always)
  private static func write(_ color: Half, _ dither: Half) -> UInt8 {
    let o = Float(Half(Float(color) + Float(dither)))
    return UInt8(max(0, min(255, (o * 255).rounded(.toNearestOrEven))))
  }

  // MARK: The gradient's value and color

  private struct Plan {
    /// Pixel center → the gradient's space: `gx = ax·x + bx·y + cx`, `gy = ay·x + by·y + cy`.
    let ax, bx, cx, ay, by, cy: Double
    let radial: Bool
    /// Radial: t = |g| × scale + offset (RenderBox's fma); axial: t = gx.
    let scale, offset: Float
    /// The color for each half t in 0...1 (index = its bit pattern), the stops mixed as the shader mixes them.
    let lut: [(r: Half, g: Half, b: Half)]

    init?(_ fill: SwiftUIGradient.Fill, scale deviceScale: CGFloat) {
      // The display list's matrix: drawing space → transform → moved by origin → device pixels (y down from the top).
      let toPixels = fill.transform
        .concatenating(CGAffineTransform(translationX: fill.origin.x, y: fill.origin.y))
        .concatenating(CGAffineTransform(scaleX: deviceScale, y: deviceScale))
      let toDrawing = toPixels.inverted()
      var m = toDrawing
      switch fill.shading {
      case let .axial(start, end):
        let dx = Double(end.x - start.x), dy = Double(end.y - start.y)
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return nil }
        // t = ((q − start) · (end − start)) / |end − start|²
        m = m.concatenating(CGAffineTransform(a: dx / len2, b: 0, c: dy / len2, d: 0, tx: -(Double(start.x) * dx + Double(start.y) * dy) / len2, ty: 0))
        radial = false
        scale = 1
        offset = 0
      case let .radial(center, startRadius, endRadius):
        let span = Double(endRadius - startRadius)
        guard span != 0 else { return nil }
        m = m.concatenating(CGAffineTransform(translationX: -center.x, y: -center.y))
        radial = true
        scale = Float(1 / span)
        offset = Float(-Double(startRadius) / span)
      }
      ax = Double(m.a); bx = Double(m.c); cx = Double(m.tx)
      ay = Double(m.b); by = Double(m.d); cy = Double(m.ty)
      lut = Self.table(fill.stops)
    }

    @inline(__always)
    func color(x: Int, y: Int) -> (r: Half, g: Half, b: Half) {
      let px = Double(x) + 0.5, py = Double(y) + 0.5
      let gx = Float(ax * px + bx * py + cx)
      let t: Float
      if radial {
        let gy = Float(ay * px + by * py + cy)
        t = offset.addingProduct((gx * gx + gy * gy).squareRoot(), scale)  // fma(sqrt(g·g), scale, offset)
      } else {
        t = gx
      }
      let h = Half(t).bitPattern
      // saturate: NaN and below 0 → 0, above 1 → 1. On the bits: a set sign bit is below 0 (or −NaN), above +∞ is NaN,
      // and from 0x3C00 (1) up is 1 or more.
      let index = h & 0x8000 != 0 || h > 0x7C00 ? 0 : Int(min(h, 0x3C00))
      return lut[index]
    }

    /// The shader's stop lookup for every half t in 0...1.
    static func table(_ stops: [SwiftUIGradient.Stop]) -> [(r: Half, g: Half, b: Half)] {
      let colors = stops.map { stop in
        (Half(SwiftUIGradient.renderBoxComponent(stop.r)), Half(SwiftUIGradient.renderBoxComponent(stop.g)),
         Half(SwiftUIGradient.renderBoxComponent(stop.b)))
      }
      let last = Half(Float(colors.count - 1))
      var lut = [(r: Half, g: Half, b: Half)](repeating: (Half(bitPattern: 0), Half(bitPattern: 0), Half(bitPattern: 0)), count: 0x3C01)
      for bits in 0...0x3C00 {
        let t = Half(bitPattern: UInt16(bits))
        let u = Half(Float(t) * Float(last))
        let i = min(Int(Float(u)), colors.count - 1)
        let f = u - Half(Float(i))
        let a = colors[i], b = colors[min(i + 1, colors.count - 1)]
        lut[bits] = (mixed(a.0, b.0, f), mixed(a.1, b.1, f), mixed(a.2, b.2, f))
      }
      return lut
    }

    /// Metal's `mix(a, b, f)` in half as the GPU does it (matched against 4 other orders): fma(b, f, fma(−a, f, a)).
    static func mixed(_ a: Half, _ b: Half, _ f: Half) -> Half {
      Half(Double(b) * Double(f) + Double(Half(Double(a) - Double(a) * Double(f))))
    }
  }

  // MARK: The dither tile

  /// Each channel's 32 × 32 dither offsets in half: the noise value n (0...255) → n/255 as a half → `fma(n, 2/255,
  /// −1/255)` with RenderBox's half constants (0x2004, 0x9C04), one rounding.
  private static let dither: (r: [Half], g: [Half], b: [Half]) = {
    let scale = Double(Half(bitPattern: 0x2004)), bias = Double(Half(bitPattern: 0x9C04))
    func offsets(_ channel: Int) -> [Half] {
      (0..<1024).map { i in
        let n = Double(Half(Double(noiseTile[i * 3 + channel]) / 255))
        return Half(n * scale + bias)
      }
    }
    return (offsets(0), offsets(1), offsets(2))
  }()

  /// RenderBox's noise tile, row by row from the layer's top-left, r g b per texel (read from its output).
  static let noiseTile: [UInt8] = {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(3072)
    var iterator = noiseTileHex.utf8.makeIterator()
    func nibble(_ c: UInt8) -> UInt8 { c <= 57 ? c - 48 : c - 87 }
    while let hi = iterator.next(), let lo = iterator.next() { bytes.append(nibble(hi) << 4 | nibble(lo)) }
    return bytes
  }()

  private static let noiseTileHex = """
    5462c26b7f987a81af937193c2b981c194dd304498b46da54951ad438180c9344d33dbe158cda7a7644e3329ef5852bb5d99441659bed0f207815aa7b08c4b5f28866ccdc24c2d779f4c373881ad738e84619082638a6965e514d0828970a46d\
    798677af474f37780542809a83b86b8deb45423421ef509eb5dbbe46806fbb8d8b8a7d47996745799ba6137d13cede73bb8fb354554b8999ac79666f75aa66506026bf73de6e501a8a9ea6869f6be07178df2a584ee2ba5b03bbbb78998f9534\
    7b2a9a96a78ecb6fc3984fb06b6f3c2848b38785b1addb6f1e2722e1469679c1982c44c757b158c1418b4d7a9ae2f6b35c4787b375842ea688c2aa9f6b44b165e481a8309ad9e1a34884744973d51c5f4f8b803a8a83ae709a4b7f7dbf2c9374\
    bf945240bcbd7dcfaa5b8632b0668ed258ed8d74795a8b284b78b554cb8c86672b857866ee79d8c5698b646943610f7e7c47706aa86d4c3e6dcf43d33e57267484ba366c788fb835492f6bd8c86073c1954baaf4ce71633d2a38a4c1737784ae\
    85c24712201dd4776d6969c09c85245acf3587ec4a798bebc50d9c91cf359745c033a8532c567f5ce2466a8ab438c392d29f219c7f5d5b83bdc7ab0abe9b86b3c5646d7878ed72ae766fd47f2a76a531336c5d57a9ca8dc5608c8e8de07f3e46\
    8484f38230a6a1cc26674f8b0d8ded6c20839138b8a78a9f707f7746c280c77ad0be7e7c676d54e0613f9047df4ee3619373ceea81ea26956c1f9bac77a8495435e95d0f493be83f7d677180d6b26898a283897448788d2e857e2f523bc080ad\
    2747979f6a73b3e6f0a3748d9ac42a93737a5e773d5f76367e681eb14d6449338763697c16d8dad17377725a798e66a1293e50707527629074b01ba797a559618ca3bf71ae3fc66ca65a7cbe31930fc124c28eb08f4fa69bc02163f9a8f47635\
    46aa325fa5721d63609c2d86c2a3676a818783aec2c066a76ceaeb1090b8c3b63dddda7b805f787090825f6b5ab8744185c293768365e18aaf8e3a6884b24e92437ea08989a88970e35fb035876e90857aa38685dc0f80472be1847e518cbe94\
    ad74b5df8381602b508cbd96493e933e78b4aaad75458c5ee186aa542a1a6d76b472328236627078a948a965db4fad86b3419a44b4916a57d06ebd5561b39d3ecc9661996a49af5812a1408556e56c3b1f37ed5d787eb758ac6c8454788742a8\
    23607187a9c082ac5a5ccc70b86c5fc274b77a380b804a2f5f4babab9d8beb968a7a934a7c60bbdaa99c1e8344b5aa6fbb7e9f7a9149486e539e3b6a7947779436719f2aafbe35ccb8994485b2c2da91a87a5e69bd9d7088c02e80a27299253f\
    b6d4387964799aada3a5157d3aa96947a67e4297d2dfeb92367a5a458b783a678942b71bea87e2a32d8243a3b043124671628f65a075b69ea779858fb598a3c7d02a598f8b375242f07ca62772584f5a4c648fe44378797d24ce48cbf39a95b3\
    233bd48a6eb1503864a7c98a882890a4a0916f3f95cd7d543c80d3e458bea594a244a699417d502b7b68a484269fe470e93ff541a451706b87abb97c4e5bb42356b875dd7467ca5f7b9caf84572a8392b3ab8f45b442709b94117e817c8e8143\
    86726f90cc884f725c77429dc3a31c5294b58e7c37a08b2c4979928ebb10a2356db4706d7e35bfb6c67cd08ca32f775f7545c181d07f90532842809b4c5c12af516eb974bb844583a698975353a67d9798968bba156547f3c3a15b306e9d822d\
    9a285af2e42b77abe3786a7d5de065416be48263857d6ac560869b806d7c3199b64da654b751467179696588e05c7c266baaa09d4e1ab7458eb0c0cad7bc7bc767ab57d77b25372c869b91dd5e281adc45a1a87a8da7cc43268936b5d16ed3c6\
    7d5399385472676a5273445ab4257de89f87489220a05c6a8e7e8ff4684d6c6cb379caba98a4957faa8b414462ee4f7c7550ef29c94d6d8ba63621d73aab3b133248ba538195a6ba5f7e85c236e87a4ea0cd39577f75447da79ad7914a705c93\
    4441af60af7fa38db371e9c41e5fa3828b3195bcc03f8cca8ce2673472c33e9d12c95ab5770c35796bc042c660bece75a8a85d885c6d9ed6a5c9503e689a80c68aaab78b807df3625763244e9b9f6fa86f1daba2b61b8b1e893f9c6353e08f91\
    697348825a9684aa7df557289e8970555ab1b43258785192c06b056d5577bc395890bebe17b94e5b4e67f0c19b282195974b4e2ba3c5872270b7c744458b9971a0885e477c48477d9a75e2a18e379978768ec875d2b5b26b41d063d6765ff364\
    a59a666bc26ba67f646c3b6734a7977cd99d8f645a18b8979b6e7abcbdd66d7cbf94c24cb86d8fc3478c448d3684afa430436ebc5c87a0c96d3c747a6339b3a1996f9a9f698259b7907741d58cbe2b4e934b491ccb6f5c5475a32b4d91ed097f\
    605f9ca356cf384baa65b5c47e9d5fed4d4b4c68a9978eb26992241968de758f1e5a3d684ec5909a38c1c794cf4f5c38d9e2647f80da6c427ca98a539063e9b471357ede4c4f7ad56a7d439ec0685378d494a69946a424ddc696929121618edd\
    62b3136f547681bc43a4893e7f2cb974489f79cf23b064a5a36d8eb96c62bb6a9786837e3b785d70a8a98988492c9c7c8a85af80997c877e1b2ebe469057d74c8b5c91187073a0a5477975d56d175d1774a2d3db250cc9a646cd7b4a3e60c177\
    b081b19b8ab2976029ad90b16b977579abb82eb736614fd6b0763518c2796753deaf5e53acd165896c5360755fd02f678375895149dd82b3a8c7b5988f7c66388b40b6b6a1886187bc98c00a97a1e6ab412f6669e9bd17a3bc643290e0b2736c\
    a59c55332eb853b7ea386f24954aa8c1c6796b303edf77ae83883a37aabadc9e25bd49be2a9db9a222c752de86acaeb55b7637ad1d375d7f504b06a4ac6ca26088dd92a03e64a935b6088a70c5c46a7e78bd55794f82b7429b5e4a6482885aac\
    81ab445d486cacc465c14f6659735c49aaecb9263b4ca4d677766a3a82916e8c303a6b8387978a7c730c3669a4c2289547e8837fcf8c9ccc9c8a9185e8680f2f539bcd89a55a319d5ba19d664122a760be54c287a3299fe07525837873a99f44\
    7c5bc8bb5679d47c323bdcbf349077dd446d6fc55c37cd97e68df9ba0f3ab9938a44d4b8ec8d929c412c74bfb4daba7c5f1eb64f6935c6b47731527d27a98389ad424db89fd8971e45a9a3dab8421cbf55838287227cadad849d5b55d94cc97c\
    c1ef480b68b470a9c475279295a29e946d8f586f7369371aae7090869f672a567580899d9d247846b45e568a73725a5a9b8c6e82588a811fcec6a8f6954d437cacc57017826575cb856ca7986052aa1ff38d911690b789a59d2b6270a8742681\
    6556b88ea49e921d0b73965bc64153a7815e3ea4b9a45e71378c91a7f06d38397085c5a2d8556b4397c25374a7cd8bc49f817417b43b7ab45b5386368dbd3c6a4fc0d9935d8e83605c5e4d9cd5b7367859a920ad409b96bf976c524e9aa3a71e\
    9f56607172835df274709e9984b7db83305b5ff7839b8db8658e715d1872e67c8850e272763e818b9b419567da44450f70d568c14fc0b96e6ed76ac61e6082b35c7970755c5ad47c7475938b795e84b9ac6960a4b0ba5b9835a423c525d294e7\
    6d7f399f6b3ed670e188307a09aa839a5f79a08666c82b2e7c9be4a687a48c4d8c97446d7cc66253866cd19f70a8377189aa8c5844c42aa68d433f34c284ac45f6794182817a385ec58bb55a268a75702692e830296b7ca122c493619432c898\
    58ab947418d750da496f7253865e80b0a4a3207ba06d6f6e65738639e80d9d978d39d06f770f826f5baa62c0ac639271589a90828b4f7f8a85cbb19090968c9d6091b961866996c2be9d6945ad85ee7695a057df809f3f4f9f96d48b4cac3157\
    b78b9d3ab3a7c0a45e685c56f3718d657a13c694a25ca46d586d819c6f65c424879c74cc6f8b88f3a49273683b66825fa321d4f1a30e55668f8faa7b4027433f80b9dc852344916c7484ab114643b28faa277ca173628d8b6a8330fe809f6da8\
    5d631e362153d1abb064558f14eee7a178a14a7d87dd5e93db50d7324cc193d44916b055719a8e73485f259f9c8ea7882a54bd7dbcca6888407c72ae99884b6f83b13c4942df7bf18c51357b9e85508749bbc735864b72bba49294663b6559b3\
    cce7bcf9a89053931e5d507b822f918d660e4d6f6160d5666bc8226dd25cc229719b41d0825919cc64a9c8d954ac7d4bab445fc3924b613ebb4f6f8e9192edb59d3e85b75b65d9a18b5280aad58da040d5976e692d68a4c073a95d33a02a7662
    """
}
