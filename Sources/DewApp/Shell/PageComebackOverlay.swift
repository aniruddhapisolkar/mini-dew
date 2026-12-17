import AppKit
import DewCore

/// A page freed to save memory and coming back (Content/Feedback/PageComebackOverlay.swift's `PageComebackOverlay`, in
/// AppKit): its last picture (`ComebackPictureNSView`, with its sweep of light) over the page view until the live page
/// has painted, then fading out on a 0.2 s ease-out; only while it fits the page (its width within 2 pt) and the page
/// isn't stuck or crashed. A touch on it hands the page back early.
@MainActor
final class PageComebackOverlay: NSView {
  private let app: AppState
  let tab: BrowserTab
  private let picture = ComebackPictureNSView()
  private var observation: StateObservation?
  /// The page's picture while it fits the page (its address and cookie jar) and the page isn't stuck or crashed, its
  /// phase, and the palette's background: read in its observation; `layout()` reads only these.
  private var candidate: PageComeback?
  private var phase: PageComeback.Phase?
  private var background: NSColor = .windowBackgroundColor

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    super.init(frame: .zero)
    wantsLayer = true
    picture.touched = { [weak tab, weak app] in if let tab { app?.runtime.comebacks.pageTouched(tab) } }
    addSubview(picture)
    setAccessibilityElement(false)
    observation = StateObservation(value: { [weak self] in self?.read() ?? Reads() }, changed: { [weak self] _ in
      self?.take()
      self?.refresh(animated: true)
    })
    take()
    refresh(animated: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func removeFromSuperview() {
    observation?.cancel()
    picture.stopWatching()
    super.removeFromSuperview()
  }

  private func read() -> Reads {
    var r = Reads()
    let comeback = tab.liveState.comeback
    r.same(comeback)
    r.add(comeback?.phase)
    r.add(tab.liveState.trouble)
    r.add(comeback.map { app.runtime.comebacks.fits($0, tab) })
    r.add(app.palette.background)
    return r
  }

  private func take() {
    let comeback = tab.liveState.comeback
    candidate = comeback.flatMap { tab.liveState.trouble == nil && app.runtime.comebacks.fits($0, tab) ? $0 : nil }
    phase = comeback?.phase
    background = app.palette.background
  }

  /// The picture that fits now (also its width, within 2 pt), if any.
  private var fitting: PageComeback? {
    guard let comeback = candidate, abs(comeback.pointSize.width - bounds.width) <= 2 else { return nil }
    return comeback
  }

  private func refresh(animated: Bool) {
    guard let comeback = fitting else {
      picture.isHidden = true
      picture.stopWatching()
      return
    }
    picture.isHidden = false
    picture.show(comeback, backing: comeback.background?.nsColor ?? background, sweeps: AnimationPolicy.app.enabled)
    picture.wantsLayer = true
    LayerMotion.set(picture.layer!, "opacity", to: phase == .live ? 0 : 1,
                        animation: animated ? AnimationPolicy.app(.easeOut(duration: 0.2)) : nil)
  }

  /// A new size: shown or not by the width (its fade is the observation's, not this).
  override func layout() {
    super.layout()
    picture.frame = bounds
    let fits = fitting != nil
    if fits == picture.isHidden { refresh(animated: false) }
  }
}
