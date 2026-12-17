import AppKit
import CoreText
import Foundation

/// Bundled fonts. Dew's display type (onboarding, sign-in, "welcome home", report and tip titles) is the brand font (a
/// variable font, `wght` 100–900) when the build has it; everything else is the system font (SF Pro). The brand font is
/// licensed and not in the public repository: Dew's own builds bundle it from `Private/`, and a build without it draws
/// its display type in the system font at the same weight. Press Start 2P (SIL Open
/// Font License, `Licenses/manual.json`) is the pixel font of the mascot's pet name on the Welcome member card, and
/// always bundled.
public enum DewFont {
  /// Press Start 2P's PostScript name.
  public static let pixelPostScriptName = "PressStart2P-Regular"
  /// The brand font's resource in DewCore's bundle, when the build has it.
  public static let brandFontResource = "BrandDisplay"

  /// The bundled fonts this build has, each registered for this process once, whichever thread asks first.
  private static let registered: [String: Bool] = Dictionary(
    uniqueKeysWithValues: [brandFontResource, "PressStart2P-Regular"].compactMap { resource in
      fontURL(resource).map { (resource, register($0)) }
    })

  /// A bundled font's file, or nil when the build doesn't have it.
  public static func fontURL(_ resource: String) -> URL? {
    Bundle.dewCore.url(forResource: resource, withExtension: "ttf")
  }

  private static func register(_ url: URL) -> Bool {
    var error: Unmanaged<CFError>?
    if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { return true }
    // Already registered in this process counts as success.
    let code = error.map { CFErrorGetCode($0.takeRetainedValue()) }
    return code == CTFontManagerError.alreadyRegistered.rawValue
  }

  /// Registers the bundled fonts this build has (idempotent, thread-safe). True when each one it has registered; a
  /// build without the brand font is not a failure.
  @discardableResult
  public static func registerBundledFonts() -> Bool {
    registered.values.allSatisfy { $0 }
  }

  /// Whether this build has the brand font, registered.
  public static var hasBrandFont: Bool {
    registered[brandFontResource] == true
  }

  /// The brand font's family name, as its file names it (nil when the build doesn't have it). Its named instances'
  /// PostScript names are this family's, so nothing here spells it.
  public static let brandFamily: String? = fontURL(brandFontResource).flatMap { url in
    (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])?.lazy
      .compactMap { CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String }.first
  }

  /// Display type at `size` and `weight`: the brand font's named instance nearest the weight when the build has it,
  /// else the system font at that weight.
  public static func display(_ size: CGFloat, weight: NSFont.Weight) -> NSFont {
    if hasBrandFont, let name = brandInstance(weight), let font = NSFont(name: name, size: size) { return font }
    return .systemFont(ofSize: size, weight: weight)
  }

  /// The brand font's PostScript name for `weight` (`<family>-Light`, Regular, Medium, Semibold, Bold or Heavy), or nil
  /// when the build doesn't have it.
  public static func brandInstance(_ weight: NSFont.Weight) -> String? {
    guard let family = brandFamily else { return nil }
    let instances: [(NSFont.Weight, String)] = [
      (.light, "Light"), (.regular, "Regular"), (.medium, "Medium"), (.semibold, "Semibold"), (.bold, "Bold"),
      (.heavy, "Heavy"),
    ]
    let nearest = instances.min { abs($0.0.rawValue - weight.rawValue) < abs($1.0.rawValue - weight.rawValue) }
    return "\(family)-\(nearest?.1 ?? "Regular")"
  }
}
