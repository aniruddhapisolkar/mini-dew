import Foundation

/// Liquid Glass for the window's frame: the frame behind the page cards and the sidebar drawn on it are one sheet of
/// glass showing what's behind the window, filled with the theme's frame color (`Palette.glassFillOpacity`: 85 % in a
/// dark window, 65 % in a light one), outside full screen (`AppState.frameIsGlass`). The revealed floating sidebar is a
/// panel of its own over the page (`FloatingSidebarBackground`) with the same fill. The glass is Dew's own (`GlassView`,
/// the backdrop layer and filters of `MaxGlassSurfaceView`), never Apple's, so nothing in it needs macOS 26: macOS 15
/// draws the same look. Focus mode's accent-tinted frame and the mini-windows' frosted background are the same glass.
///
/// The tint is a translucent fill inside the glass, not the glass's `tint`: Liquid Glass makes its tint color vivid, so
/// the near-white frame color came out orange.
enum LiquidGlass {
  static var isAvailable: Bool { true }
}
