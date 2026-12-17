import AppKit
import DewCore
import DewEngine
import IOKit.ps

/// Settings › Advanced "High refresh rate" while Dew runs (`HighRefreshRate`): keeps pages at the display's rate or at
/// 60 Hz as the choice and the power source say, without a restart, on an engine with Chromium patch 0027
/// (`DewEngineBootstrap.setMainFrameFullRate`). macOS tells it when the Mac is plugged in or unplugged
/// (`IOPSNotificationCreateRunLoopSource`, on the main run loop). On an engine without the patch the rate chosen at
/// launch (`EnginePreferences.launchFeatures`) holds until a restart, and this only keeps its state for diagnostics.
@MainActor
final class HighRefreshRateWatch {
  static private(set) var shared: HighRefreshRateWatch?

  private(set) var mode: HighRefreshRate
  /// `PowerSourceOverride` (`--power-source`), measurement and tests only.
  private(set) var forcedOnBattery: Bool?
  private(set) var onBattery: Bool?
  /// What the engine was last told (or started with).
  private(set) var pagesAtFullRate: Bool
  private var source: CFRunLoopSource?

  /// The power source Dew goes by: the override, else macOS's (nil: a Mac without a battery).
  static func currentOnBattery(forced: Bool?) -> Bool? { forced ?? MacHealth.onBattery() }

  /// Made at launch, before the engine starts (`EngineWiring.makeEngine`), with what the engine starts with.
  @discardableResult
  static func start(mode: HighRefreshRate, forcedOnBattery: Bool?) -> HighRefreshRateWatch {
    let watch = HighRefreshRateWatch(mode: mode, forcedOnBattery: forcedOnBattery)
    shared = watch
    return watch
  }

  private init(mode: HighRefreshRate, forcedOnBattery: Bool?) {
    self.mode = mode
    self.forcedOnBattery = forcedOnBattery
    onBattery = Self.currentOnBattery(forced: forcedOnBattery)
    pagesAtFullRate = mode.pagesAtFullRate(onBattery: onBattery)
  }

  /// Starts following the power source (only "When plugged in" needs it; harmless otherwise). Once the engine runs.
  func watchPowerSource() {
    guard source == nil, forcedOnBattery == nil else { return }
    // Unretained: the watch lives as long as the app (`shared`). macOS calls back on the main run loop.
    let context = Unmanaged.passUnretained(self).toOpaque()
    guard let made = IOPSNotificationCreateRunLoopSource({ context in
      guard let context else { return }
      let address = UInt(bitPattern: context)
      MainActor.assumeIsolated {
        guard let pointer = UnsafeRawPointer(bitPattern: address) else { return }
        Unmanaged<HighRefreshRateWatch>.fromOpaque(pointer).takeUnretainedValue().powerSourceChanged()
      }
    }, context)?.takeRetainedValue() else { return }
    source = made
    CFRunLoopAddSource(CFRunLoopGetMain(), made, .defaultMode)
    powerSourceChanged()  // a plug or unplug since `start` (the engine started in between)
  }

  /// The choice changed (Settings, `dew settings`). Returns whether it took effect now (false: after a restart).
  @discardableResult
  func setMode(_ mode: HighRefreshRate) -> Bool {
    self.mode = mode
    return apply()
  }

  /// Measurement and tests: take `onBattery` as the power source from now on (nil: macOS's again).
  @discardableResult
  func setForcedOnBattery(_ forced: Bool?) -> Bool {
    forcedOnBattery = forced
    if forced == nil { watchPowerSource() }
    onBattery = Self.currentOnBattery(forced: forced)
    return apply()
  }

  private func powerSourceChanged() {
    guard forcedOnBattery == nil else { return }
    let now = MacHealth.onBattery()
    guard now != onBattery else { return }
    onBattery = now
    apply()
  }

  @discardableResult
  private func apply() -> Bool {
    let fullRate = mode.pagesAtFullRate(onBattery: onBattery)
    guard DewEngineBootstrap.mainFrameRateIsLive else { return fullRate == pagesAtFullRate }
    pagesAtFullRate = fullRate
    return DewEngineBootstrap.setMainFrameFullRate(fullRate)
  }
}
