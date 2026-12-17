import Darwin
import Foundation
import os

/// Preferences › Advanced › Experimental "Hardware video on YouTube" (on by default; it can be turned off there if
/// YouTube changes). YouTube streams AV1 to browsers that say they play
/// it, and Macs before M3 decode AV1 in software (about 70 % of a core per 1080p video in its renderer, measured on an
/// M2). With the preference on, YouTube's pages (and their embedded players) are told AV1 isn't supported, so YouTube
/// picks another codec (VP9 or H.264) that the Mac decodes in hardware. Every other answer is the browser's own. Only
/// on a Mac without AV1 hardware decoding; it applies to YouTube pages loaded after it's turned on.
public enum YouTubeVideoCodec {
  private static let cacheValueKey = "dew.youtube.av1HardwareDecode"
  private static let cacheHardwareKey = "dew.youtube.av1HardwareKey"

  /// Manages the per-machine hardware AV1 capability cache and background VideoToolbox probe.
  /// Keeps seeded disk cache values separate from the live probe result so every launch still verifies the real
  /// capability asynchronously off the main thread.
  final class AV1Probe: Sendable {
    private struct State: Sendable {
      var seeded: Bool?
      var seededLoaded = false
      var probed: Bool?
      var started = false
      var waiters: [@Sendable (Bool) -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let suiteName: String?
    private let hardwareKeyProvider: @Sendable () -> String
    private let probeFn: @Sendable () -> Bool

    init(suiteName: String? = nil,
         hardwareKeyProvider: @escaping @Sendable () -> String = YouTubeVideoCodec.currentHardwareKey,
         probe: @escaping @Sendable () -> Bool = YouTubeVideoCodec.probeHardwareAV1Decode) {
      self.suiteName = suiteName
      self.hardwareKeyProvider = hardwareKeyProvider
      self.probeFn = probe
    }

    private func defaults() -> UserDefaults {
      if let suiteName, let suite = UserDefaults(suiteName: suiteName) { return suite }
      return .standard
    }

    private func readSeededFromDisk() -> Bool? {
      let store = defaults()
      let expectedKey = hardwareKeyProvider()
      guard store.string(forKey: YouTubeVideoCodec.cacheHardwareKey) == expectedKey,
            store.object(forKey: YouTubeVideoCodec.cacheValueKey) != nil else { return nil }
      return store.bool(forKey: YouTubeVideoCodec.cacheValueKey)
    }

    private func writeToDisk(_ supported: Bool) {
      let store = defaults()
      store.set(supported, forKey: YouTubeVideoCodec.cacheValueKey)
      store.set(hardwareKeyProvider(), forKey: YouTubeVideoCodec.cacheHardwareKey)
    }

    /// Returns the live probed value if finished, else the hardware+OS-keyed cached value from a prior launch, else nil.
    var cachedValue: Bool? {
      let current = state.withLock { s -> (value: Bool?, needsSeed: Bool) in
        if let probed = s.probed { return (probed, false) }
        if s.seededLoaded { return (s.seeded, false) }
        return (nil, true)
      }
      if !current.needsSeed { return current.value }
      let diskValue = readSeededFromDisk()
      return state.withLock { s in
        if !s.seededLoaded {
          s.seeded = diskValue
          s.seededLoaded = true
        }
        return s.probed ?? s.seeded
      }
    }

    @discardableResult
    func warm(onResolved: (@Sendable (Bool) -> Void)? = nil) -> Bool? {
      // Ensure disk seed is loaded without blocking on VideoToolbox.
      _ = cachedValue
      let (probed, seeded, shouldStart): (Bool?, Bool?, Bool) = state.withLock { s in
        if let probed = s.probed { return (probed, s.seeded, false) }
        if let onResolved { s.waiters.append(onResolved) }
        if !s.started {
          s.started = true
          return (nil, s.seeded, true)
        }
        return (nil, s.seeded, false)
      }
      if let probed { return probed }
      if shouldStart {
        DispatchQueue.global(qos: .utility).async { [self] in
          let supported = probeFn()
          writeToDisk(supported)
          let waiters = state.withLock { s -> [@Sendable (Bool) -> Void] in
            s.probed = supported
            s.seeded = supported
            s.seededLoaded = true
            let pending = s.waiters
            s.waiters.removeAll()
            return pending
          }
          for callback in waiters { callback(supported) }
        }
      }
      return seeded
    }

    var resolvedValue: Bool {
      if let probed = state.withLock({ $0.probed }) { return probed }
      let supported = probeFn()
      writeToDisk(supported)
      let waiters = state.withLock { s -> [@Sendable (Bool) -> Void] in
        s.probed = supported
        s.seeded = supported
        s.seededLoaded = true
        s.started = true
        let pending = s.waiters
        s.waiters.removeAll()
        return pending
      }
      for callback in waiters { callback(supported) }
      return supported
    }
  }

  private static let sharedProbe = AV1Probe()

  /// Queries `VTIsHardwareDecodeSupported('av01')` via `dlopen` so `DewCore` does not link `VideoToolbox` (and its
  /// transitive media frameworks) into the pre-main dyld closure on cold launch.
  static func probeHardwareAV1Decode() -> Bool {
    guard let handle = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY | RTLD_LOCAL) else {
      return false
    }
    defer { dlclose(handle) }
    guard let symbol = dlsym(handle, "VTIsHardwareDecodeSupported") else { return false }
    typealias ProbeFn = @convention(c) (UInt32) -> UInt8
    let fn = unsafeBitCast(symbol, to: ProbeFn.self)
    // kCMVideoCodecType_AV1 == 'av01'
    return fn(0x6176_3031) != 0
  }

  static func currentHardwareKey() -> String {
    var size = 0
    var model = "unknown"
    if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 {
      var buffer = [CChar](repeating: 0, count: size)
      if sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 {
        model = String(cString: buffer)
      }
    }
    return "\(model)|\(ProcessInfo.processInfo.operatingSystemVersionString)"
  }

  /// Live probed result if resolved, else the hardware+macOS-keyed cached value from an earlier launch, without blocking.
  public static var cachedHardwareDecodesAV1: Bool? {
    sharedProbe.cachedValue
  }

  /// Starts probing hardware AV1 decode on a background queue so cold launch never blocks on VideoToolbox / IOKit
  /// (`VTIsHardwareDecodeSupported` can take 10–35 ms on real Macs and up to 15 s in virtualized macOS). Always runs
  /// the live probe once per launch (even when a disk-cached seed exists) and invokes `onResolved` on completion.
  @discardableResult
  public static func warmHardwareAV1Decode(onResolved: (@Sendable (Bool) -> Void)? = nil) -> Bool? {
    sharedProbe.warm(onResolved: onResolved)
  }

  /// The Mac decodes AV1 in hardware (M3 and later): the preference does nothing there.
  public static var hardwareDecodesAV1: Bool {
    sharedProbe.resolvedValue
  }

  /// The script applies: the preference is on and the Mac has no AV1 hardware decoding.
  public static func applies(preferenceOn: Bool, hardwareDecodesAV1: Bool = hardwareDecodesAV1) -> Bool {
    preferenceOn && !hardwareDecodesAV1
  }

  public static let matches = [
    "https://www.youtube.com/*", "https://m.youtube.com/*", "https://music.youtube.com/*", "https://youtube.com/*",
    "https://www.youtube-nocookie.com/*",
  ]

  /// Main world, before YouTube's scripts, in every frame (embedded players): AV1 types are unsupported in
  /// `MediaSource.isTypeSupported` (and `ManagedMediaSource`'s), `HTMLMediaElement.canPlayType` and
  /// `navigator.mediaCapabilities.decodingInfo`; other types get the browser's answer.
  public static let source = #"""
  (() => {
    if (window.__dewNoAV1) return;
    Object.defineProperty(window, '__dewNoAV1', { value: true });
    const isAV1 = (type) => typeof type === 'string' && /(^|[^a-z0-9])av0?1([.,"' ;]|$)/i.test(type);
    const wrapIsTypeSupported = (MS) => {
      if (!MS || typeof MS.isTypeSupported !== 'function') return;
      const original = MS.isTypeSupported;
      Object.defineProperty(MS, 'isTypeSupported', { configurable: true, writable: true,
        value: function isTypeSupported(type) { return isAV1(type) ? false : original.call(this, type); } });
    };
    wrapIsTypeSupported(window.MediaSource);
    wrapIsTypeSupported(window.ManagedMediaSource);
    const element = window.HTMLMediaElement && HTMLMediaElement.prototype;
    if (element && typeof element.canPlayType === 'function') {
      const canPlayType = element.canPlayType;
      Object.defineProperty(element, 'canPlayType', { configurable: true, writable: true,
        value: function canPlayType_(type) { return isAV1(type) ? '' : canPlayType.call(this, type); } });
    }
    const capabilities = navigator.mediaCapabilities;
    if (capabilities && typeof capabilities.decodingInfo === 'function') {
      const decodingInfo = capabilities.decodingInfo;
      Object.defineProperty(capabilities, 'decodingInfo', { configurable: true, writable: true,
        value: function decodingInfo_(config) {
          const type = config && config.video && config.video.contentType;
          if (isAV1(type)) return Promise.resolve({ supported: false, smooth: false, powerEfficient: false });
          return decodingInfo.call(this, config);
        } });
    }
  })();
  """#

  public static let userScript = UserScript(name: "dew-youtube-codec", source: source, injectionTime: .documentStart,
                                            allFrames: true, matches: matches)
}
