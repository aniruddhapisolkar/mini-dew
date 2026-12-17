import Foundation

/// Developer mode's Replay intro (`DeveloperAction.replayIntro`): the first-launch intro played again, as a first launch
/// on this Mac would play it now, in a card window of its own. A replay never counts as the intro played and never
/// reads or writes the account or setup. This is what it plays and on what clock; the app plays it (`SignInIntro`).
public enum IntroReplay {
  /// What it plays: what a first launch would, without the first launch's gates (signed out, a profile's first launch,
  /// automation, a dev or test copy's hold-back), which a replay asked for doesn't wait on. The ripple, Reduce Motion's
  /// fade (or the fade without a GPU for the glass), or the card as it is with the app's animations off.
  public static func mode(animationsAllowed: Bool, reduceMotion: Bool, canDrawRipple: @autoclosure () -> Bool) -> FirstLaunchIntro.Mode {
    FirstLaunchIntro.mode(signedOut: true, firstLaunch: true, automated: false, animationsAllowed: animationsAllowed,
                          reduceMotion: reduceMotion, canDrawRipple: canDrawRipple())
  }

  /// How fast its clock runs: developer mode's Speed (`speedFactor`, how many times longer a move takes), whichever way
  /// Speed slows, read as the replay starts. The first launch's intro stays at its own clock (design rule P4).
  public static func rate(speedFactor: Double) -> Double {
    1 / min(max(speedFactor, DeveloperSpeed.factors.lowerBound), DeveloperSpeed.factors.upperBound)
  }

  /// How many times longer a Core Animation move of the replay is made (Reduce Motion's fade): Speed's factor while it
  /// slows only Dew's moves; 1 while it slows the whole clock, where the window's own clock already slows it
  /// (`DeveloperWindowClock`).
  public static func layerStretch(speedFactor: Double, slowsWholeClock: Bool) -> Double {
    slowsWholeClock ? 1 : 1 / rate(speedFactor: speedFactor)
  }
}
