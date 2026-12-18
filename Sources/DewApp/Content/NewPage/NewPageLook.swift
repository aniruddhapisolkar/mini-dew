import DewCore
import Foundation

/// The new page's backdrop look for the theme (`NewPageBackgroundView.look`).
enum NewPageLook {
  @MainActor static func look(_ palette: Palette, preferences: Preferences? = nil, on date: Date? = nil) -> NewPageBackdrop.Look {
    let dark = switch palette.setting {
    case .light: false
    case .dark: true
    case .system, .magic: palette.systemIsDark
    case .custom: palette.customTheme.appearance.isDark(systemIsDark: palette.systemIsDark)
    }
    // E2E captures of the New Page's own search (`NewPageSearchLooksProbe`): one picture in every theme, Magic too.
    if let scene = pinnedScene {
      return NewPageBackdrop.Look(.linear(degrees: 160), [("808080", 0), ("808080", 1)], art: "backdrop-\(scene)-\(dark ? "dark" : "light")")
    }
    // Custom uploaded homepage background takes precedence when enabled and available.
    if let preferences,
       preferences.usesCustomHomepageBackground,
       let filename = preferences.customHomepageBackgroundFile {
      let artName = HomepageBackgroundStore.artName(for: filename)
      if BackdropArt.named(artName) != nil {
        return NewPageBackdrop.customLook(artName: artName)
      }
    }
    // The day's picture in every theme: Personal colors (the app's, or a workspace's own) tint the frame, not the page.
    return NewPageBackdrop.pick(on: pinnedDate ?? date ?? Date()).look(dark: dark)
  }

  /// DevTools: `--ui-date=YYYY-MM-DD` pins the day the new page's background is picked for (it changes by day), so two
  /// builds' pictures taken either side of midnight show the same one; the `dither-look` probe sets it to show each in
  /// turn. Nil: today.
  /// The captures' picture (`D1-clouds`, `D21-glitch`), its -light or -dark art by the appearance; nil: the day's or
  /// the theme's.
  @MainActor static var pinnedScene: String?

  @MainActor static var pinnedDate: Date? = {
    guard let day = TestLaunch.value("ui-date") else { return nil }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    // Noon, so no time zone moves it to another day.
    return formatter.date(from: day).map { $0.addingTimeInterval(12 * 3600) }
  }()
}
