import AppKit
import Observation

// The tooltip's model: what a tooltip says, where its control is, and one control's tooltip state.

/// One tooltip row: a title, an SF Symbol before it, and its shortcut as key caps.
public struct DewToolTip: Identifiable, Equatable, Sendable {
  public var title: String
  /// SF Symbol shown before the title (20 pt slot).
  public var icon: String?
  /// Key-cap strings in display order (`["command", "arrow.left"]`, `["shift", "["]`, `["space"]` …).
  public var shortcut: [String]
  /// The title is markdown (a Settings tile's explanation). Titles are plain text otherwise: a page's title can hold
  /// `*` and `_`.
  public var markdown: Bool

  public init(_ title: String, icon: String? = nil, shortcut: [String] = [], markdown: Bool = false) {
    self.title = title
    self.icon = icon
    self.shortcut = shortcut
    self.markdown = markdown
  }

  public var id: String { title + "." + shortcut.joined(separator: ".") }
}

/// Where a tooltip's control is, for when it stays hidden (`DewToolTipCenter.gate`).
public enum DewToolTipLayer: Sendable, Equatable {
  /// The window's own controls: hidden while a modal covers them.
  case base
  /// A modal's own controls (Peek's buttons, a pop-up's bar).
  case modal
  /// A panel that shows while Dew isn't the active app (the permission guide over System Settings): never hidden by a
  /// modal or by the app going to the background.
  case standalone
}

/// One control's tooltip state: the pointer is over it, and its delay is over.
@MainActor
@Observable
final class DewToolTipSession {
  private(set) var hovering = false
  /// The delay is over: the tooltip may show.
  private(set) var ready = false
  /// It showed at once after another one (`DewToolTipTiming`): no fade.
  private(set) var instant = false
  /// Counts `retry` calls: a change redraws the view, which shows the tooltip if it may show now.
  private(set) var retries = 0
  /// It was up for its whole time with the pointer still resting on the control (`DewToolTipTiming.lifetime`): it
  /// fades out, and stays away until the pointer leaves the control and comes back.
  private(set) var expired = false
  /// Its bubble is up (`DewToolTipAnchor.Coordinator`).
  @ObservationIgnored var presented = false { didSet { if presented != oldValue { presentedChanged() } } }
  @ObservationIgnored private var lifeTask: Task<Void, Never>?
  @ObservationIgnored var kind = DewToolTipKind.hint
  @ObservationIgnored var layer = DewToolTipLayer.base
  /// Its control is inside a row (`dewToolTipLane`).
  @ObservationIgnored var inLane = false
  /// Takes its bubble off the screen now (`DewToolTipAnchor.Coordinator`).
  @ObservationIgnored var closeNow: (() -> Void)?
  /// This window moved or changed size: whether that took the control from under the pointer
  /// (`DewToolTipAnchor.Coordinator`).
  @ObservationIgnored var leftPointer: ((ObjectIdentifier) -> Bool)?
  /// The pointer is over the control (`DewToolTipAnchor.Coordinator`): which of two bubbles stays (`mayPresent`).
  @ObservationIgnored var pointerIsOver: (() -> Bool)?
  /// It takes no part in tooltips showing at once after one another: a cut-off text, a control inside a row.
  var alwaysWaits: Bool { kind == .reveal || inLane }
  @ObservationIgnored private var task: Task<Void, Never>?
  /// When the waiting tooltip shows (uptime).
  @ObservationIgnored private var showsAt: TimeInterval = 0

  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  func hover(_ inside: Bool) {
    let center = DewToolTipCenter.shared
    if !inside, presented, !alwaysWaits { center.timing.hid(at: now) }
    reset()
    if hovering != inside { hovering = inside }
    guard inside else {
      center.remove(self)
      return
    }
    center.add(self)
    let delay = self.delay
    guard delay > 0 else {
      instant = true
      ready = true
      return
    }
    showsAt = now + delay
    task = Task { @MainActor [weak self] in
      // A scroll meanwhile moves `showsAt` on (`wait`).
      while let self, self.now < self.showsAt {
        do { try await Task.sleep(for: .seconds(self.showsAt - self.now)) } catch { return }
      }
      guard let self, !Task.isCancelled else { return }
      self.task = nil
      self.ready = true
    }
  }

  /// A click, a key, a scroll or a modal took it away: gone at once, with no fade (the person is acting; and a bubble
  /// still fading as the click closes its window kept that window alive), until the pointer leaves the control and
  /// comes back.
  func dismiss() {
    reset()
    closeNow?()
    DewToolTipCenter.shared.remove(self)
  }

  /// Its delay is over but it wasn't allowed to show (`DewToolTipCenter.gate`), and now may be: shows it.
  func retry() {
    if ready, !presented { retries += 1 }
  }

  /// A scroll while it waits: it waits its whole delay again (what's under the pointer is moving).
  func wait() {
    guard task != nil else { return }
    showsAt = now + delay
  }

  private func presentedChanged() {
    lifeTask?.cancel()
    lifeTask = nil
    guard presented else { return }
    let lifetime = DewToolTipTiming.lifetime(for: kind)
    lifeTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(lifetime)) } catch { return }
      guard let self, self.presented else { return }
      self.lifeTask = nil
      // It fades out, also one that showed at once after another (no fade then).
      if self.instant { self.instant = false }
      self.expired = true
    }
  }

  /// The control is gone.
  func end() {
    task?.cancel()
    task = nil
    lifeTask?.cancel()
    lifeTask = nil
    DewToolTipCenter.shared.remove(self)
  }

  private var delay: TimeInterval {
    let center = DewToolTipCenter.shared
    return center.timing.delay(for: kind, reduceHints: center.reduceHints, now: now, inRow: alwaysWaits,
                               anotherShown: center.anotherShown(than: self))
  }

  private func reset() {
    task?.cancel()
    task = nil
    if ready { ready = false }
    if instant { instant = false }
    if expired { expired = false }
  }
}
