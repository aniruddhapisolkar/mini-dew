import AppKit
import DewCore

/// The override key's dim over one web area (in Core Animation): black at 40 % over the area's hole, its corners the
/// cards' (RootView clips it to the card radius), while `OverrideDim` says the area dims (the key held is what gives
/// Dew the keys, `overrideGivesDewTheKeys`, with the sidebar showing; where Dew has them anyway nothing dims). Read in
/// the value-compared observation, never in layout. It comes at once and goes on a fade on `.fastSnap`, not gated by
/// "Enable animations". It takes the clicks while the key is held, never while it fades out.
///
/// RootView shows it only in the active window, with the command system there: the root hides it otherwise (`active`).
@MainActor
final class OverrideDimView: NSView {
  private let app: AppState
  private let area: OverrideDim.Area
  /// The root's say: the active window and the command system are there (RootView's `if app.isActiveWindow, let env`).
  var active = false { didSet { if active != oldValue { refresh(motion: nil) } } }
  private var dimmed = false
  private var fadingOut = false
  private var fadeGeneration = 0
  /// The override key dims this area (read outside layout: the root sets `active` in its layout pass).
  private var wantsDim = false
  private var observation: StateObservation?

  init(app: AppState, area: OverrideDim.Area) {
    self.app = app
    self.area = area
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    layer?.backgroundColor = NSColor.black.withAlphaComponent(0.4).cgColor
    layer?.cornerCurve = WindowCorners.layerCurve
    layer?.opacity = 0
    setAccessibilityElement(false)
    observation = StateObservation(value: { [weak self] () -> Bool in self?.readDim() ?? false }, changed: { [weak self] motion in
      guard let self else { return }
      self.wantsDim = self.readDim()
      self.refresh(motion: motion)
    })
    wantsDim = readDim()
  }

  private func readDim() -> Bool {
    guard let env = app.commandSystem?.env else { return false }
    return OverrideDim.dimmed(area, env: env)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Where it goes and how round (`.clipShape(RoundedRectangle(cornerRadius: geo.cornerRadius)).placed(in: hole)`), on the
  /// shell's motion.
  func place(_ hole: CGRect, cornerRadius: CGFloat, motion: Animation?) {
    if dimmed || fadingOut, isHidden { isHidden = false }
    layer?.cornerRadius = cornerRadius
    LayerMotion.set(self, frame: hole, animation: motion)
  }

  private func refresh(motion: Animation?) {
    let now = active && wantsDim
    if now, isHidden { isHidden = false }
    guard now != dimmed, let layer else { return }
    dimmed = now
    fadeGeneration &+= 1
    let generation = fadeGeneration
    if now {
      fadingOut = false
      isHidden = false
      LayerMotion.set(layer, "opacity", to: 1, animation: nil)
    } else {
      let fade = Motion.scaled(.fastSnap)
      LayerMotion.set(layer, "opacity", to: 0, animation: fade, gated: false)
      let wait = fade.duration
      if wait <= 0 {
        fadingOut = false
        isHidden = true
      } else {
        fadingOut = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
          MainActor.assumeIsolated {
            guard let self, self.fadeGeneration == generation, !self.dimmed else { return }
            self.fadingOut = false
            self.isHidden = true
          }
        }
      }
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard dimmed, app.commandSystem?.env.keyboard.overrideMode == true else { return nil }
    return super.hitTest(point)
  }

  // Held: the click stops here.
  // Pointer action: none — the dim takes the click
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — the dim takes the click
  override func rightMouseDown(with event: NSEvent) {}
  // Pointer action: none — the dim takes the click
  override func otherMouseDown(with event: NSEvent) {}
}

/// A page's cover until its first load starts (PaneCards.swift's `pageOverlays`: `if !tab.liveState.startedFirstLoad {
/// palette.titleBar }`): the theme's title-bar color over the whole card, under the band, so a page that hasn't painted
/// yet isn't a white flash. It comes and goes at once. Never hit. The card sets its color (`color`).
@MainActor
final class PrePaintCover: NSView {
  var color: NSColor? { didSet { if color != oldValue { needsDisplay = true } } }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerCurve = WindowCorners.layerCurve
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    layer?.backgroundColor = color?.cgColor(in: effectiveAppearance)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
