import Metal

/// The GPU Dew's own Metal drawing runs on (the New Page gradient, the card shadow, the intros, key colors). On a
/// MacBook Pro with two GPUs, `MTLCreateSystemDefaultDevice()` switches the whole Mac to the discrete one (heat, fans,
/// battery), automatic graphics switching or not, and keeps it there while the app runs; listing the devices switches
/// nothing. So it's the low-power GPU whenever the Mac has one, else the default: on Apple silicon, whose one GPU isn't
/// marked low-power, that is the same device as before.
public enum MetalDevice {
  /// Nil on a Mac without Metal. Chosen once, on first use.
  public static let preferred: MTLDevice? = choose(MTLCopyAllDevices(), isLowPower: \.isLowPower,
                                                   fallback: MTLCreateSystemDefaultDevice)

  /// The first low-power device, else what `fallback` gives (asked only then).
  static func choose<Device>(_ devices: [Device], isLowPower: (Device) -> Bool, fallback: () -> Device?) -> Device? {
    devices.first(where: isLowPower) ?? fallback()
  }
}
