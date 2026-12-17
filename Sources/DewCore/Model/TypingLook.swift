import CoreGraphics
import Foundation

/// How a page card shows that a field in it is being typed in: a small halo pulse under the page's card, not a
/// typing ring flashed and held.
///
/// - `halo` (default): no ring is drawn or held; as typing starts one soft glow pulses out from under the page's card and
///   fades (`TypingHalo`), nothing drawn over the page and nothing left on screen.
/// - `ring`: the accent 2 pt outline and glow held while typing, as before (`DEW_TYPING_LOOK=ring`).
/// - `none`: neither (`DEW_TYPING_LOOK=none`), to measure what the pulse costs.
///
/// Only the card's look changes: the focus reports, keys, single-key shortcuts and the top bar's "typing" icon still follow
/// `TabLiveState.isEditableFocused` in every look.
public enum TypingLook: String, Sendable, CaseIterable {
  case halo, ring, none

  public init(environmentValue: String?) {
    self = environmentValue.flatMap { TypingLook(rawValue: $0.lowercased()) } ?? .halo
  }

  /// Read once at launch from `DEW_TYPING_LOOK`.
  public static let current = TypingLook(environmentValue: ProcessInfo.processInfo.environment["DEW_TYPING_LOOK"])
}

/// When the typing halo pulses: once, when the field's own focus rises in the same tab (`focusRose`: not on a switch of
/// tab or split pane, nor the typing look's setting coming back, which only reset what the halo remembers) while the look
/// shows there (`shows`: the focused pane, `showsTypingIndicator`); only after the person's own key, click or scroll
/// (`personJustActed`), with animations allowed and Reduce Motion off. A field the page focuses by script (autofocus;
/// Speedometer does it ~240 times a run) gets no pulse, the same rule the ring's spring follows. Nor does a field that
/// lost the focus less than `refocusQuiet` ago (a page that blurs and refocuses its field as you type), or one pulsing
/// still (no restart from nothing mid-glow).
public enum TypingHalo {
  public static let refocusQuiet: TimeInterval = 0.5

  public static func pulses(focusRose: Bool, shows: Bool, personJustActed: Bool, animationsAllowed: Bool, reduceMotion: Bool,
                            sinceFocusLost: TimeInterval, pulseRunning: Bool) -> Bool {
    focusRose && shows && personJustActed && animationsAllowed && !reduceMotion && sinceFocusLost >= refocusQuiet
      && !pulseRunning
  }
}

/// How strong the halo's glow is, by the theme's tone: on a light theme the glow is fuller and a little wider, to read
/// against a light window; on a dark one it stays soft. The tone is the palette's `resolvedColorScheme` (the theme's
/// own, or the system's when the theme follows it), as the card's other colors are.
public struct TypingHaloLook: Equatable, Sendable {
  /// The glow's opacity at its peak.
  public var peakOpacity: Float
  /// Its blur (Core Animation's shadow radius), in points.
  public var blur: CGFloat
  /// How far outside the card its shape starts, in points.
  public var spread: CGFloat

  public static let soft = TypingHaloLook(peakOpacity: 0.55, blur: 14, spread: 0)
  public static let strong = TypingHaloLook(peakOpacity: 1, blur: 18, spread: 3)

  /// The look on a dark theme or a light one (`look(for:)` takes the app's `ColorScheme`).
  public static func look(dark: Bool) -> TypingHaloLook { dark ? .soft : .strong }
}

extension TypingHaloLook {
  /// The look for the palette's resolved tone (the app's `ColorScheme`).
  public static func look(for tone: ColorScheme) -> TypingHaloLook { look(dark: tone == .dark) }
}
