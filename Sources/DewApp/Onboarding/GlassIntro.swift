import AppKit
import Metal
import MetalKit
import os
import simd
import DewCore

/// The sign-in card's glass on a first launch (`SignInIntro`, `play(limit:follow:)`, the look `SignInIntroShader`): over
/// the desktop, which dims, the glass sheet comes up exactly where the card is; the card shows at once above the glass
/// and builds on it, on the glass's clock.
/// The shader draws it into a transparent window above everything, whose alpha darkens the real desktop (no screenshot
/// or screen-recording permission). It clears the desk as the screen starts to darken (`IntroStage`).
@MainActor
final class GlassIntro: NSObject, MTKViewDelegate {
  /// A look: its Metal source and what the app needs to know of its timing (its shader file gives them).
  struct Look {
    let source: String
    /// When the screen starts to darken (seconds): the other windows slide aside then (`IntroStage`).
    let asideAt: CFTimeInterval
    /// When the glow behind the window is gone (seconds); 0: it goes with the sheet.
    let glowEnd: CFTimeInterval
    /// The ring from the glass's middle that wipes its dew: when it starts (seconds), how fast it grows and its soft edge
    /// (screen heights a second, screen heights); nil: none.
    var ring: (start: CFTimeInterval, speed: Double, soft: Double)?
    /// When a frame costs the GPU the most (seconds; measured): where `fitToGPU` measures it.
    var costliest: CFTimeInterval = 0

    static let signIn = Look(source: SignInIntroShader.source, asideAt: SignInIntroShader.asideAt,
                             glowEnd: SignInIntroShader.glowEnd,
                             ring: SignInIntroShader.ringSpeed > 0
                               ? (SignInIntroShader.ringStart, SignInIntroShader.ringSpeed, SignInIntroShader.ringSoft) : nil,
                             costliest: 4.5)
  }

  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "glass-intro")

  private static let waveSize = (width: 512, height: 320)
  private static let ditherSize = 128
  /// The window light's tables on Apple GPUs: twice 1280x800, so its patch's crisp edges stay as sharp as when they were
  /// worked out per pixel (at 1280x800 the reads between table texels widened them by up to a pixel). Off Apple GPUs
  /// the table stays at `intelLutSize`: twice as big there would lower the glass's resolution on larger screens.
  private static let appleLutSize = (width: 2560, height: 1600)
  private static let intelLutSize = (width: 768, height: 480)
  private static let rippleSize = (width: 512, height: 320)
  private static let leavesSize = (width: 768, height: 542)

  private let overlay: IntroWindow
  private let view: MTKView
  private let device: MTLDevice
  private let queue: MTLCommandQueue
  /// The look (`SignInIntroShader`).
  private let look: Look
  /// Apple GPUs run the exact live-dew tier at 120 fps; other GPUs run the pre-baked tier at 60 fps.
  private let appleTier: Bool
  /// Set once the shader has compiled.
  private var pipelines: Pipelines?
  /// Fixed-size textures: per-frame light LUTs and the tree field, plus static/ripple textures off Apple GPUs.
  private let waveTex: MTLTexture?
  private let ditherTex: MTLTexture?
  private let lut0: MTLTexture
  private let lut1: MTLTexture
  private let rippleTex: MTLTexture?
  private let leavesTex: MTLTexture
  private let treeBuf: MTLBuffer
  /// Screen-size-dependent static textures baked once per drawable size (`dewTex0/1`, and the wall's grain).
  private var bakedSize = (width: 0, height: 0)
  private var dewOrigin = SIMD2<Float>.zero
  private var dewSize = SIMD2<Float>(1, 1)
  private var dewTex0: MTLTexture?
  private var dewTex1: MTLTexture?
  private var grainTex: MTLTexture?
  private var staticFixedBaked = false
  /// The window the glass lines up with, in screen heights from the screen's center (y up).
  private let paneHalf: SIMD2<Float>
  private let paneCenter: SIMD2<Float>
  private let paneRadius: Float
  private var sheet: Float = 1
  private var onDone: (() -> Void)?
  private var start: CFTimeInterval = 0
  private var frame = 0
  private var revealed = false
  /// The window it lines up with, already showing (`play(limit:follow:)`): each frame gets the clock and gives the
  /// sheet's opacity and the story's time; at 0 (and the glow behind the window gone) the glass is done.
  private var follow: ((CFTimeInterval) -> Follow)?
  /// When it's cut short if it hasn't ended (`limit` from the first frame on screen, pushed on while a welcome waits).
  private var deadline = CFTimeInterval.infinity
  /// A frame-stepped capture's time (`step(to:)`), instead of the clock.
  private var steppedTime: CFTimeInterval?
  /// How long it may play at most (`play(limit:follow:)`).
  private var limit: CFTimeInterval = 0
  /// Called once, as the screen starts to darken.
  var onAside: (() -> Void)?
  /// How fast its clock runs: 1, but for developer mode's Replay intro at a Speed (`IntroReplay.rate`). Set before it
  /// plays.
  // Design exception P4: the replay's clock only; a first launch keeps 1.
  var rate: Double = 1

  /// Lines the glass up with `window` (sized and placed), its own window at `level`. Nil without Metal: the window shows
  /// as it is instead. `done` runs once the glass is gone.
  init?(over window: NSWindow, look: Look, level: NSWindow.Level, done: @escaping () -> Void) {
    guard let screen = window.screen ?? NSScreen.main, let device = MetalDevice.preferred,
          let queue = device.makeCommandQueue() else { return nil }
    let appleTier = Self.drawsFullSize(device)
    let lutSize = appleTier ? Self.appleLutSize : Self.intelLutSize
    guard let lut0 = Self.makeTexture(device, width: lutSize.width, height: lutSize.height, format: .rgba16Float)
    else { return nil }
    var waveTex: MTLTexture?
    var ditherTex: MTLTexture?
    var rippleTex: MTLTexture?
    if !appleTier {
      guard let wave = Self.makeTexture(device, width: Self.waveSize.width, height: Self.waveSize.height, format: .rgba16Float),
            let dither = Self.makeTexture(device, width: Self.ditherSize, height: Self.ditherSize, format: .r8Snorm),
            let ripple = Self.makeTexture(device, width: Self.rippleSize.width, height: Self.rippleSize.height, format: .rgba16Float)
      else { return nil }
      waveTex = wave
      ditherTex = dither
      rippleTex = ripple
    }
    guard let lut1 = Self.makeTexture(device, width: lutSize.width, height: lutSize.height, format: .rgba16Float),
          let leavesTex = Self.makeTexture(device, width: Self.leavesSize.width, height: Self.leavesSize.height, format: .r16Float),
          let treeBuf = device.makeBuffer(length: SignInIntroShader.treeBufferBytes, options: .storageModePrivate) else { return nil }
    self.device = device
    self.queue = queue
    self.look = look
    self.appleTier = appleTier
    self.waveTex = waveTex
    self.ditherTex = ditherTex
    self.lut0 = lut0
    self.lut1 = lut1
    self.rippleTex = rippleTex
    self.leavesTex = leavesTex
    self.treeBuf = treeBuf
    let s = screen.frame, f = window.frame, h = s.height
    paneHalf = SIMD2<Float>(Float(f.width / 2 / h), Float(f.height / 2 / h))
    paneCenter = SIMD2<Float>(Float((f.midX - s.midX) / h), Float((f.midY - s.midY) / h))
    paneRadius = Float(WindowCorners.radius(of: window) / h)
    onDone = done

    overlay = IntroWindow(contentRect: s, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    // With `screen:`, the content rect counts from that screen's corner: place it in global coordinates.
    overlay.setFrame(s, display: false)
    overlay.animationBehavior = .none
    overlay.level = level
    overlay.isOpaque = false
    overlay.backgroundColor = .clear
    overlay.hasShadow = false
    overlay.isReleasedWhenClosed = false
    overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    view = MTKView(frame: NSRect(origin: .zero, size: s.size), device: device)
    view.colorPixelFormat = .bgra8Unorm
    view.framebufferOnly = true
    view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    view.layer?.isOpaque = false
    view.preferredFramesPerSecond = 120
    // Its clock starts with the first frame on screen, not while the shader compiles.
    view.isPaused = true
    super.init()
    view.delegate = self
    overlay.contentView = view
  }

  /// Compiles the shader (off the main thread, with macOS's Metal compiler), then plays; if it doesn't compile, it's
  /// done at once.
  private func play() {
    Task { @MainActor [weak self, device, look] in
      var compiled: Pipelines?
      do {
        compiled = try await Self.pipelines(device, look)
      } catch {
        Self.log.error("The glass intro's shader didn't compile: \(String(describing: error), privacy: .public)")
      }
      // Skipped while it compiled: it doesn't come back.
      guard let self, !revealed else { return }
      guard let compiled else { return reveal(fading: 0) }
      self.pipelines = compiled
      if !appleTier {
        if steppedTime == nil {
          await fitToGPU()
          // Skipped while it measured.
          guard !revealed else { return }
        }
        // Pre-bake static textures at the final drawable size before ordering the window front, so frame 0 never stalls.
        guard await prebakeStaticTextures() else { return reveal(fading: 0) }
        guard !revealed else { return }
      }
      // Under the card, which stays key; the card's intro takes the presses, for as long as it plays (`SignInIntro`).
      overlay.orderFrontRegardless()
      view.isPaused = steppedTime != nil
      Self.log.info("Glass intro: on screen")
      // Never outstay the intro, even if no frames come (an asleep display draws none).
      deadline = CACurrentMediaTime() + limit / rate
      Task { @MainActor [weak self] in
        while let self, !revealed, steppedTime == nil {
          let left = deadline - CACurrentMediaTime()
          if left <= 0 { return reveal(fading: 0) }
          try? await Task.sleep(for: .seconds(min(left, 1)))
        }
      }
    }
  }

  /// What the window it follows gives for each frame: the sheet's opacity, the story's time (the clock, or held while a
  /// welcome waits for a press), and whether it's waiting.
  struct Follow {
    var sheet: Double
    var storyTime: CFTimeInterval
    var holding = false
  }

  /// Plays under the window it lines up with, which is already showing, above the glass (`SignInIntro` raises it): no
  /// reveal, and the window stays key. Each frame, `follow` gets the clock (seconds since the first frame on screen) and
  /// gives the sheet's opacity and the story's time; the glass is done when that's 0 and the glow behind the window has
  /// gone (the look's `glowEnd`), or after `limit` seconds, not counting a wait for a press (while frames come). `done`
  /// runs once it's gone.
  func play(limit: CFTimeInterval, follow: @escaping (CFTimeInterval) -> Follow) {
    self.follow = follow
    self.limit = max(limit, look.glowEnd + 1)
    play()
  }

  /// Frame-stepped captures (`SignInIntroCapture`): the glass at `time`, drawn now rather than on the clock.
  func step(to time: CFTimeInterval) {
    steppedTime = time
    view.isPaused = true
    view.enableSetNeedsDisplay = false
    if pipelines != nil { view.draw() }
  }

  /// Ends it early (a Space change, say); `fading`: how long the glass (or the glow left of it) takes to go.
  func skip(fading: CFTimeInterval = 0.3) { reveal(fading: fading) }

  /// A compile started at launch (`compileEarly`), for the intro to pick up.
  private static var early: (device: MTLDevice, task: Task<Pipelines, Error>)?

  /// A look's compiled Metal pipelines: optional one-time static bake (off Apple GPUs), per-frame pre-passes, and the
  /// three zero-overdraw render regions (outside wall/spill, thin pane bevel/rim, and pure glass interior).
  struct Pipelines {
    let bakeWave: MTLComputePipelineState?
    let bakeDither: MTLComputePipelineState?
    let bakeDew: MTLComputePipelineState?
    let bakeGrain: MTLComputePipelineState?
    let tree: MTLComputePipelineState?
    let leaves: MTLComputePipelineState?
    let winLUT: MTLComputePipelineState?
    let ripple: MTLComputePipelineState?
    let outside: MTLRenderPipelineState
    let bevel: MTLRenderPipelineState
    let interior: MTLRenderPipelineState
  }

  /// Starts compiling `look` off the main thread as the app starts, while its browser engine loads (main.swift, on a
  /// launch that may play it): on a first launch macOS has no compiled copy of a new app's shader yet, and building
  /// it took ~0.45 s that the intro waited for, with the screen still untouched.
  static func compileEarly(_ look: Look) {
    guard early == nil, let device = MetalDevice.preferred else { return }
    early = (device, Task.detached(priority: .userInitiated) { try await makePipelines(device, look) })
  }

  /// The early compile if it's for this GPU, else a new one.
  private static func pipelines(_ device: MTLDevice, _ look: Look) async throws -> Pipelines {
    let early = Self.early
    Self.early = nil
    if let early, early.device === device {
      log.info("Glass intro: compiled at launch")
      return try await early.task.value
    }
    return try await makePipelines(device, look)
  }

  /// Compiles a look's compute and render pipelines for the GPU's tier.
  private nonisolated static func makePipelines(_ device: MTLDevice, _ look: Look) async throws -> Pipelines {
    let appleTier = drawsFullSize(device)
    let library = try compileLibrary(device, look.source, appleTier: appleTier)
    func fn(_ name: String) throws -> MTLFunction {
      guard let f = library.makeFunction(name: name) else { throw MTLLibraryError(.functionNotFound) }
      return f
    }
    func cp(_ name: String) async throws -> MTLComputePipelineState {
      try await device.makeComputePipelineState(function: try fn(name))
    }
    func rp(_ vert: String, _ frag: String) async throws -> MTLRenderPipelineState {
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = try fn(vert)
      descriptor.fragmentFunction = try fn(frag)
      descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
      return try await device.makeRenderPipelineState(descriptor: descriptor)
    }

    let bakeWave = appleTier ? nil : try await cp("bakeWave")
    let bakeDither = appleTier ? nil : try await cp("bakeDither")
    let bakeDew = appleTier ? nil : try await cp("bakeDew")
    let ripple = appleTier ? nil : try await cp("buildRippleTex")

    return Pipelines(
      bakeWave: bakeWave, bakeDither: bakeDither, bakeDew: bakeDew,
      bakeGrain: appleTier ? nil : try await cp("bakeGrain"),
      tree: try await cp("autumnTreeBuild"), leaves: try await cp("autumnLeaves"),
      winLUT: try await cp("buildWinLightLUT"), ripple: ripple,
      outside: try await rp("outerStripsVert", "signInOutsideFrag"),
      bevel: try await rp("bevelStripsVert", "signInBevelFrag"),
      interior: try await rp("interiorRectVert", "signInInteriorFrag")
    )
  }

  /// The blocking compile (run off the main actor): it throws only without a library, where the async one also throws
  /// on mere compiler warnings, which would turn the intro off on a macOS whose compiler warns.
  private nonisolated static func compileLibrary(_ device: MTLDevice, _ source: String, appleTier: Bool) throws -> MTLLibrary {
    let options = MTLCompileOptions()
    options.mathMode = .fast
    if appleTier { options.preprocessorMacros = ["DEW_APPLE_TIER": NSNumber(value: 1)] }
    return try device.makeLibrary(source: source, options: options)
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

  func draw(in view: MTKView) {
    let now = CACurrentMediaTime()
    if start == 0 { start = now }
    let clock = steppedTime ?? (now - start) * rate
    var t = clock
    if t >= look.asideAt, let onAside, steppedTime == nil {
      self.onAside = nil
      onAside()
    }
    if let follow, !revealed {
      // The sheet fades in the shader, so the glow behind the window can stay on after it.
      let given = follow(clock)
      t = given.storyTime
      let nextSheet = max(0, given.sheet)
      sheet = Float(nextSheet)
      // A wait for a press isn't playing: the limit counts from where the story is.
      if given.holding, deadline.isFinite { deadline = max(deadline, now + (limit - t) / rate) }
      if nextSheet <= 0, t >= look.glowEnd, steppedTime == nil { return reveal(fading: 0) }
    }
    guard pipelines != nil, let drawable = view.currentDrawable, let cmd = queue.makeCommandBuffer() else { return }
    guard encode(cmd, into: drawable.texture, t: Float(t), clock: Float(clock), sheet: sheet, frame: frame) else {
      reveal(fading: 0)
      return
    }
    cmd.present(drawable)
    cmd.commit()
    frame += 1
  }

  /// Encodes static bakes (once per drawable size off Apple GPUs), per-frame pre-passes, and the three zero-overdraw
  /// render regions. Returns false if a required texture or encoder couldn't be created.
  @discardableResult
  private func encode(_ cmd: MTLCommandBuffer, into target: MTLTexture, t: Float, clock: Float, sheet: Float, frame: Int) -> Bool {
    guard let pipelines else { return false }
    if sheet <= 0 {
      let rp = MTLRenderPassDescriptor()
      rp.colorAttachments[0].texture = target
      rp.colorAttachments[0].loadAction = .clear
      rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      rp.colorAttachments[0].storeAction = .store
      guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return false }
      enc.endEncoding()
      return true
    }

    let W = target.width, H = target.height
    var needsScreenBake = false
    if !appleTier {
      needsScreenBake = bakedSize.width != W || bakedSize.height != H || dewTex0 == nil || dewTex1 == nil
        || grainTex == nil
      if needsScreenBake {
        guard allocateScreenBakeTextures(width: W, height: H) else { return false }
      }
      guard dewTex0 != nil, dewTex1 != nil, grainTex != nil else { return false }
    }

    var U = SignInIntroShader.uniforms(
      t: t, clock: clock, sheet: sheet, width: Float(W), height: Float(H), frame: frame,
      paneHalf: paneHalf, paneCenter: paneCenter, paneRadius: paneRadius,
      dewOrigin: dewOrigin, dewSize: dewSize
    )
    guard let cenc = cmd.makeComputeCommandEncoder() else { return false }
    if !appleTier && (!staticFixedBaked || needsScreenBake) {
      guard encodeStaticBake(cenc, pipelines: pipelines, width: W, height: H, includeFixed: !staticFixedBaked) else {
        cenc.endEncoding()
        return false
      }
      staticFixedBaked = true
      bakedSize = (W, H)
    }
    cenc.setBytes(&U, length: MemoryLayout<SignInIntroShader.Uniforms>.size, index: 2)
    if U.winA.x > 0, let tree = pipelines.tree, let leaves = pipelines.leaves {
      cenc.setComputePipelineState(tree)
      cenc.setBuffer(treeBuf, offset: 0, index: 3)
      cenc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
      cenc.setComputePipelineState(leaves)
      cenc.setTexture(leavesTex, index: 0)
      cenc.setBuffer(treeBuf, offset: 0, index: 3)
      Self.dispatch2D(cenc, width: leavesTex.width, height: leavesTex.height)
    }
    if let winLUT = pipelines.winLUT {
      cenc.setComputePipelineState(winLUT)
      cenc.setTexture(lut0, index: 0)
      cenc.setTexture(lut1, index: 1)
      cenc.setTexture(leavesTex, index: 2)
      Self.dispatch2D(cenc, width: lut0.width, height: lut0.height)
    }
    if !appleTier, U.rippleA.x > 0, let ripple = pipelines.ripple, let rippleTex {
      cenc.setComputePipelineState(ripple)
      cenc.setTexture(rippleTex, index: 0)
      Self.dispatch2D(cenc, width: rippleTex.width, height: rippleTex.height)
    }
    cenc.endEncoding()

    guard let renc = makeRenderEncoder(cmd, target: target) else { return false }
    renc.setVertexBytes(&U, length: MemoryLayout<SignInIntroShader.Uniforms>.size, index: 2)
    renc.setFragmentBytes(&U, length: MemoryLayout<SignInIntroShader.Uniforms>.size, index: 2)
    renc.setFragmentTexture(lut0, index: 0)
    renc.setFragmentTexture(lut1, index: 1)
    if !appleTier {
      guard let waveTex, let dewTex0, let dewTex1, let grainTex, let rippleTex, let ditherTex else {
        renc.endEncoding()
        return false
      }
      renc.setFragmentTexture(waveTex, index: 2)
      renc.setFragmentTexture(dewTex0, index: 3)
      renc.setFragmentTexture(dewTex1, index: 4)
      renc.setFragmentTexture(grainTex, index: 5)
      renc.setFragmentTexture(rippleTex, index: 6)
      renc.setFragmentTexture(ditherTex, index: 7)
    }
    encodeThreeRegions(renc, pipelines: pipelines)
    renc.endEncoding()
    return true
  }

  /// Pre-bakes static textures at the final drawable size off screen before showing the overlay, so frame 0 never pays
  /// the bake cost even when `fitToGPU` scaled the drawable down or `step(to:)` skipped probing.
  private func prebakeStaticTextures() async -> Bool {
    guard !appleTier, let pipelines else { return true }
    let size = view.drawableSize
    let W = max(1, Int(size.width.rounded())), H = max(1, Int(size.height.rounded()))
    let needsScreenBake = bakedSize.width != W || bakedSize.height != H || dewTex0 == nil || dewTex1 == nil
      || grainTex == nil
    guard !staticFixedBaked || needsScreenBake else { return true }
    if needsScreenBake {
      guard allocateScreenBakeTextures(width: W, height: H) else { return false }
    }
    guard let cmd = queue.makeCommandBuffer(), let cenc = cmd.makeComputeCommandEncoder() else { return false }
    guard encodeStaticBake(cenc, pipelines: pipelines, width: W, height: H, includeFixed: !staticFixedBaked) else {
      cenc.endEncoding()
      return false
    }
    cenc.endEncoding()
    staticFixedBaked = true
    bakedSize = (W, H)
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      cmd.addCompletedHandler { _ in done.resume() }
      cmd.commit()
    }
    return true
  }

  /// Allocates pixel-aligned 6 B/px dew textures (`.rgba8Snorm` + `.rg8Unorm`, aligned to `paneCenter`) and the wall's grain.
  private func allocateScreenBakeTextures(width W: Int, height H: Int) -> Bool {
    let wf = Double(W), hf = Double(H)
    let ix0 = Int(floor(0.5 * wf + (Double(paneCenter.x - paneHalf.x) - 0.01) * hf))
    let ix1 = Int(ceil(0.5 * wf + (Double(paneCenter.x + paneHalf.x) + 0.01) * hf))
    let iy0 = Int(floor(0.5 * hf - (Double(paneCenter.y + paneHalf.y) + 0.01) * hf))
    let iy1 = Int(ceil(0.5 * hf - (Double(paneCenter.y - paneHalf.y) - 0.01) * hf))
    let dw = max(1, ix1 - ix0)
    let dh = max(1, iy1 - iy0)
    dewOrigin = SIMD2<Float>(Float(ix0), Float(iy0))
    dewSize = SIMD2<Float>(Float(dw), Float(dh))
    guard let d0 = Self.makeTexture(device, width: dw, height: dh, format: .rgba8Snorm),
          let d1 = Self.makeTexture(device, width: dw, height: dh, format: .rg8Unorm) else {
      dewTex0 = nil
      dewTex1 = nil
      return false
    }
    dewTex0 = d0
    dewTex1 = d1
    guard let g = Self.makeTexture(device, width: max(1, W), height: max(1, H), format: .r8Unorm) else {
      grainTex = nil
      return false
    }
    grainTex = g
    return true
  }

  private func encodeStaticBake(_ cenc: MTLComputeCommandEncoder, pipelines: Pipelines, width W: Int, height H: Int,
                                includeFixed: Bool) -> Bool {
    guard let bakeDew = pipelines.bakeDew, let dewTex0, let dewTex1 else { return false }
    var params = SignInIntroShader.BakeParams(
      paneHalf: paneHalf, paneCenter: paneCenter,
      screenSize: SIMD2<Float>(Float(W), Float(H)), dewOrigin: dewOrigin
    )
    cenc.setBytes(&params, length: MemoryLayout<SignInIntroShader.BakeParams>.size, index: 0)
    if includeFixed {
      guard let bakeWave = pipelines.bakeWave, let waveTex,
            let bakeDither = pipelines.bakeDither, let ditherTex else { return false }
      cenc.setComputePipelineState(bakeWave)
      cenc.setTexture(waveTex, index: 0)
      Self.dispatch2D(cenc, width: waveTex.width, height: waveTex.height)

      cenc.setComputePipelineState(bakeDither)
      cenc.setTexture(ditherTex, index: 0)
      Self.dispatch2D(cenc, width: ditherTex.width, height: ditherTex.height)
    }
    cenc.setComputePipelineState(bakeDew)
    cenc.setTexture(dewTex0, index: 0)
    cenc.setTexture(dewTex1, index: 1)
    Self.dispatch2D(cenc, width: dewTex0.width, height: dewTex0.height)

    if let bakeGrain = pipelines.bakeGrain, let grainTex {
      cenc.setComputePipelineState(bakeGrain)
      cenc.setTexture(grainTex, index: 0)
      Self.dispatch2D(cenc, width: grainTex.width, height: grainTex.height)
    }
    return true
  }

  private func makeRenderEncoder(_ cmd: MTLCommandBuffer, target: MTLTexture) -> MTLRenderCommandEncoder? {
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = target
    rp.colorAttachments[0].loadAction = .dontCare
    rp.colorAttachments[0].storeAction = .store
    return cmd.makeRenderCommandEncoder(descriptor: rp)
  }

  private func encodeThreeRegions(_ renc: MTLRenderCommandEncoder, pipelines: Pipelines) {
    renc.setRenderPipelineState(pipelines.outside)
    renc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 24)
    renc.setRenderPipelineState(pipelines.bevel)
    renc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 24)
    renc.setRenderPipelineState(pipelines.interior)
    renc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
  }

  private static func dispatch2D(_ encoder: MTLComputeCommandEncoder, width: Int, height: Int) {
    encoder.dispatchThreadgroups(MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
  }

  private static func makeTexture(_ device: MTLDevice, width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite]
    descriptor.storageMode = .private
    return device.makeTexture(descriptor: descriptor)
  }

  /// Apple's GPUs draw the live-dew tier at full size without probing; any other (an Intel Mac's) runs the pre-baked
  /// tier and is measured first (`fitToGPU`).
  private nonisolated static func drawsFullSize(_ device: MTLDevice) -> Bool {
    device.supportsFamily(.apple1)
  }

  // Design exception P4 (X22): drawn at a lower resolution on a GPU that can't keep up (2026-12-10).
  /// Where a full-size frame wouldn't fit in a frame's time, the glass is drawn smaller and the screen scales it up,
  /// rather than dropping frames. Measured directly at full size so fixed-resolution pre-passes aren't over-scaled,
  /// and static textures baked during the probe are reused when full size fits.
  private func fitToGPU() async {
    // 60 fps off Apple's GPUs, whatever the screen's top rate (a 120 Hz screen would halve the budget).
    view.preferredFramesPerSecond = 60
    let full = view.drawableSize
    guard full.width >= 2, full.height >= 2, let ms = await measure(of: full) else { return }
    let rate = min((overlay.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60, 60)
    let scale = IntroResolution.scale(probeMs: ms, probeScale: 1, frameInterval: 1 / Double(max(rate, 1)),
                                      screenPixels: Double(full.width * full.height))
    Self.log.info("Glass intro: \(ms, privacy: .public) ms a frame at full size: drawn at \(scale, privacy: .public)")
    guard scale < 1 else { return }
    view.autoResizeDrawable = false
    view.drawableSize = CGSize(width: (full.width * scale).rounded(), height: (full.height * scale).rounded())
  }

  /// The GPU time of a full-size frame at the look's costliest moment, off screen, once the GPU's clock has risen:
  /// six frames, the fastest of the last three (an idle GPU starts slow and climbs over the first few). Nil if it
  /// couldn't be drawn.
  private func measure(of size: CGSize) async -> Double? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: Int(size.width.rounded()), height: Int(size.height.rounded()), mipmapped: false)
    descriptor.usage = [.renderTarget]
    descriptor.storageMode = .private
    guard let target = device.makeTexture(descriptor: descriptor) else { return nil }
    var best: Double?
    for i in 0..<6 {
      guard let cmd = queue.makeCommandBuffer(),
            encode(cmd, into: target, t: Float(look.costliest), clock: Float(look.costliest), sheet: 1, frame: 0)
      else { return nil }
      let ms: Double = await withCheckedContinuation { done in
        cmd.addCompletedHandler { done.resume(returning: ($0.gpuEndTime - $0.gpuStartTime) * 1000) }
        cmd.commit()
      }
      if i >= 3, ms > 0 { best = min(best ?? ms, ms) }
    }
    return best
  }

  /// Fades the glass off the window (once).
  private func reveal(fading duration: CFTimeInterval) {
    guard !revealed else { return }
    revealed = true
    // Not as it fades off (the intro may be over already, the desk put back).
    onAside = nil
    // From here clicks reach the window under the fading glass.
    overlay.ignoresMouseEvents = true
    Self.log.info("Glass intro: fading off")
    // A Core Animation fade, which runs on while the window's first layout keeps the main thread busy (a window alpha
    // animation would stall, then the glass would vanish at once).
    if let layer = view.layer {
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = layer.opacity
      fade.toValue = 0
      fade.duration = duration
      layer.opacity = 0
      layer.add(fade, forKey: "fade")
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(duration))
      self?.finish()
    }
  }

  private func finish() {
    Self.log.info("Glass intro: done")
    view.isPaused = true
    view.delegate = nil
    overlay.orderOut(nil)
    onDone?()
    onDone = nil
  }
}

/// Borderless and above everything, yet able to be the key window, so keys come to the app while it shows.
private final class IntroWindow: NSWindow {
  override var canBecomeKey: Bool { true }
}
