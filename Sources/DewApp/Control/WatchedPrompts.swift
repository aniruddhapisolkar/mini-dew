import DewCore
import Foundation
import Observation

/// A page's permission or camera / microphone question as Dew shows it (`AppEffects.present`), with its answer kept:
/// `dew dialog ask` waits for the person's.
@MainActor
protocol WatchedPrompt: AnyObject {
  /// What it asks for, as the person reads it ("your camera").
  var wants: String { get }
  var outcome: DewPermissionPrompts.Outcome? { get }
  /// Called once, with the answer (now, when it's already in).
  func whenAnswered(_ handler: @escaping @MainActor (DewPermissionPrompts.Outcome) -> Void)
}

/// A question's answer once it's in, and who waits for it.
@MainActor
final class PromptAnswer {
  private(set) var outcome: DewPermissionPrompts.Outcome?
  private var handlers: [@MainActor (DewPermissionPrompts.Outcome) -> Void] = []

  func whenAnswered(_ handler: @escaping @MainActor (DewPermissionPrompts.Outcome) -> Void) {
    if let outcome { handler(outcome) } else { handlers.append(handler) }
  }

  func answered(_ outcome: DewPermissionPrompts.Outcome) {
    self.outcome = outcome
    let waiting = handlers
    handlers = []
    waiting.forEach { $0(outcome) }
  }
}

@MainActor
final class WatchedPermissionRequest: PermissionRequest, WatchedPrompt {
  let base: any PermissionRequest
  private let answer = PromptAnswer()
  /// Chromium closed it unanswered (B): it reported closed, and an answer after does nothing.
  private(set) var closedByEngine = false
  var onClose: (@MainActor () -> Void)?

  init(_ base: any PermissionRequest) {
    self.base = base
    // The engine's close reaches whoever shows this one now (`ModalPresenter.present`), and `dew dialog ask` hears closed.
    base.onClose = { [weak self] in
      guard let self, self.outcome == nil else { return }
      self.closedByEngine = true
      self.answer.answered(.closed)
      self.onClose?()
    }
  }

  var origin: URL? { base.origin }
  var kinds: Set<PermissionKind> { base.kinds }
  var canAllowOnce: Bool { base.canAllowOnce }
  var wants: String { DewPermissionPrompts.wants(kinds) }
  var outcome: DewPermissionPrompts.Outcome? { answer.outcome }

  func respond(_ decision: PermissionDecision, remember: Bool) {
    guard outcome == nil else { return }
    base.respond(decision, remember: remember)
    answer.answered(decision == .allow ? .allowed : decision == .deny ? .denied : .closed)
  }

  func dismissUnseen() {
    guard outcome == nil else { return }
    base.dismissUnseen()
    answer.answered(.closed)
  }

  func whenAnswered(_ handler: @escaping @MainActor (DewPermissionPrompts.Outcome) -> Void) { answer.whenAnswered(handler) }
}

@MainActor @Observable
final class WatchedMediaCaptureRequest: MediaCaptureRequest, WatchedPrompt {
  @ObservationIgnored let base: any MediaCaptureRequest
  /// A screen share's picker (`AppEffects.screenSharePicker`): the card shows it instead of Allow / Don't allow. Made
  /// again when its page shows again with other pages to offer (`PageCards.refreshPicker`), and the card with it.
  var picker: ScreenSharePicker?
  /// A lasting camera / microphone answer (`remember`: "Always allow", "Never allow"; not Allow once or Don't allow, not
  /// screen sharing), for the kinds asked: the app keeps it as the site's row (`TabRuntime.keepMediaAnswer`).
  @ObservationIgnored var lasting: ((_ allowed: Bool, _ kinds: Set<MediaCaptureKind>) -> Void)?
  @ObservationIgnored private let answer = PromptAnswer()

  init(_ base: any MediaCaptureRequest) { self.base = base }

  var origin: URL? { base.origin }
  var kinds: Set<MediaCaptureKind> { base.kinds }
  var site: URL? { base.site }
  var macOSTurnedOff: Set<MediaCaptureKind> { base.macOSTurnedOff }
  var canAllowOnce: Bool { base.canAllowOnce }
  var screenShare: ScreenShareOptions? { base.screenShare }
  var wants: String { DewPermissionPrompts.wants(kinds) }
  var outcome: DewPermissionPrompts.Outcome? { answer.outcome }

  func respond(allowed: Set<MediaCaptureKind>, remember: Bool) {
    guard outcome == nil else { return }
    let all = kinds, asked = kinds.intersection([.camera, .microphone]), share = screenShare
    base.respond(allowed: allowed, remember: remember)
    if remember, share == nil, !asked.isEmpty, all == asked {
      lasting?(asked.isSubset(of: allowed), asked)
    }
    // Don't allow and a click beside it are the same answer here.
    answer.answered(allowed.isEmpty ? .denied : .allowed)
  }

  @discardableResult
  func share(_ source: ScreenShareSource, sound: Bool) -> Bool {
    guard outcome == nil else { return false }
    // A choice the engine refused refuses the page: `dew dialog` hears it as refused.
    let shared = base.share(source, sound: sound)
    answer.answered(shared ? .allowed : .denied)
    return shared
  }

  func whenAnswered(_ handler: @escaping @MainActor (DewPermissionPrompts.Outcome) -> Void) { answer.whenAnswered(handler) }
}

extension ModalPresenter.Modal {
  /// A page's permission or camera / microphone question.
  var watchedPrompt: (any WatchedPrompt)? {
    switch self {
    case .permission(let r, _): return r as? any WatchedPrompt
    case .mediaCapture(let r, _, _): return r as? any WatchedPrompt
    default: return nil
    }
  }

  /// A site's device chooser and its questions about files count as permissions too: what they give (a device, the
  /// person's files) is the person's to give.
  var isPermissionPrompt: Bool {
    switch self {
    case .permission, .mediaCapture, .deviceChooser, .fileAccess, .passkey: return true
    default: return false
    }
  }

  /// A site asking only to send notifications: never a reason to call the person away from what they're doing. It waits
  /// on its page's own card, unanswered, for when they go to the page: no needs-you card (`PageCards.noteUnseen`), not
  /// held for a job's page (`NeedsYou.holds`) nor turned down there (`AppEffects.present(permission:for:)`).
  var onlyAsksToNotify: Bool {
    if case .permission(let r, _) = self { return r.kinds == [.notifications] }
    return false
  }

  /// What a permission question asks for ("your camera"); nil for other questions.
  var promptWants: String? {
    switch self {
    case .permission(let r, _): return DewPermissionPrompts.wants(r.kinds)
    case .mediaCapture(let r, _, _): return DewPermissionPrompts.wants(r.kinds)
    case .deviceChooser: return "to connect to a device (USB, HID, serial or Bluetooth)"
    case .fileAccess(let r): return DewPermissionPrompts.wants(fileAccess: r)
    case .passkey(let r): return r.state.isCreate ? "to create a passkey" : "to sign in with a passkey"
    case .fillAsk(let r): return r.copies ? "to copy a saved password or card number" : "to fill a saved login or card"
    default: return nil
    }
  }
}
