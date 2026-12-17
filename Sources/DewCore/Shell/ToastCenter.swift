import Foundation
import Observation

/// A bottom-center toast.
///
/// The download toast carries `progress` (updated via `ToastCenter.update(id:_:)`), not the download itself.
public struct Toast: Identifiable, Sendable {
  /// Icon tint: success (teal) / failure (alertRed) for positive / negative sentiment, otherwise the
  /// theme accent (primary-page toast) or accentAlt (side-page toast).
  public enum IconColorRole: Hashable, Sendable {
    case success, failure, accent, accentAlt
  }

  /// Main action pill ("Undo ⌘Z", "Open →"). Performing it also dismisses the toast.
  public struct Action: Sendable {
    public var title: String
    /// Key caps shown after the title (e.g. `["command", "Z"]`); empty shows an `arrow.right` instead.
    public var shortcutHint: [String]
    /// The title alone, no arrow (the slow page's "Try Again").
    public var plain: Bool
    public var perform: @MainActor @Sendable () -> Void

    public init(title: String, shortcutHint: [String] = [], plain: Bool = false, perform: @escaping @MainActor @Sendable () -> Void) {
      self.title = title
      self.shortcutHint = shortcutHint
      self.plain = plain
      self.perform = perform
    }
  }

  public static let defaultIcon = "bell.circle.fill"

  public let id: String
  public var title: String
  public var text: String
  /// A line under `text`, struck through: what a name was before ("Download renamed": the file's old name).
  public var struckText: String?
  /// SF Symbol name.
  public var icon: String
  public var iconColorRole: IconColorRole
  /// Sticky toasts survive auto-dismiss (e.g. an in-progress download).
  public var sticky: Bool
  /// Shows the ✕ button. Any toast with a dismiss button lengthens the auto-dismiss delay to 2.5 s.
  public var showsDismissButton: Bool
  public var action: Action?
  /// A quieter second action after `action`, its title alone in the secondary color ("Stop" after "Try Again"). It
  /// doesn't dismiss the toast: its `perform` decides (the slow page's toast turns into "Stopped loading").
  public var secondaryAction: Action?
  /// More quiet actions, on a row of their own under `action` and `secondaryAction`, in `secondaryAction`'s look (the
  /// protected video bar's Try in WebKit). Each dismisses the toast, then runs.
  public var moreActions: [Action] = []
  /// Download progress 0…1, or `nil` for no progress bar.
  public var progress: Double?
  /// Key caps under the title, after `keysLabel`: a nudge naming its key ("Hit ⌥ N", "Hold fn").
  public var keys: [String]
  public var keysLabel: String?
  /// The keys as a tip's are: Lazy Search's clear glass (`HintGlassKey`), not the toasts' solid caps.
  public var glassKeys: Bool
  /// The person took it away themselves (its ✕, or "Clear all"). Not called when the app removes it (`ToastCenter.dismiss`).
  public var onDismiss: (@MainActor @Sendable () -> Void)?

  /// - Parameter showsDismissButton: defaults to `sticky || action == nil`.
  public init(
    id: String = UUID().uuidString,
    title: String,
    text: String = "",
    struckText: String? = nil,
    icon: String = Toast.defaultIcon,
    iconColorRole: IconColorRole = .accent,
    sticky: Bool = false,
    showsDismissButton: Bool? = nil,
    action: Action? = nil,
    secondaryAction: Action? = nil,
    progress: Double? = nil,
    keys: [String] = [],
    keysLabel: String? = nil,
    glassKeys: Bool = false,
    onDismiss: (@MainActor @Sendable () -> Void)? = nil
  ) {
    self.id = id
    self.title = title
    self.text = text
    self.struckText = struckText
    self.icon = icon
    self.iconColorRole = iconColorRole
    self.sticky = sticky
    self.showsDismissButton = showsDismissButton ?? (sticky || action == nil)
    self.action = action
    self.secondaryAction = secondaryAction
    self.progress = progress
    self.keys = keys
    self.keysLabel = keysLabel
    self.glassKeys = glassKeys
    self.onDismiss = onDismiss
  }
}

/// Toast stack with auto-dismiss, hover and "Clear all".
///
/// - The UI shows the last `visibleLimit` (5) toasts (`visibleToasts`); older ones stay in `toasts`
///   so a sticky toast pushed out of view
///   reappears once newer ones clear.
/// - Non-sticky toasts auto-dismiss 1.5 s (2.5 s if any toast has a dismiss button) after the LAST
///   add/remove. Hovering the stack pauses auto-dismiss; un-hovering restarts the full delay.
/// - Hovering for 0.4 s reveals the "Clear all" capsule (`showsClearAll`).
///
/// Two bugs deliberately avoided:
/// - Orphaned dismissal handle: clearing non-sticky toasts reschedules, so a handle set to nil after it would orphan
///   the new task and hover couldn't cancel it. The handle is cleared before clearing, and nothing is scheduled when
///   only sticky toasts remain.
/// - "Clear all" capsule stuck visible: un-hovering within 0.4 s cancels the pending reveal.
@MainActor
@Observable
public final class ToastCenter {
  public static let visibleLimit = 5
  public static let dismissDelay: Duration = .milliseconds(1500)
  public static let dismissDelayWithDismissButton: Duration = .milliseconds(2500)
  public static let clearAllRevealDelay: Duration = .milliseconds(400)

  @ObservationIgnored private let scheduler: any ShellScheduler
  @ObservationIgnored private var dismissalWork: ScheduledWork?
  @ObservationIgnored private var clearAllWork: ScheduledWork?

  public init(scheduler: any ShellScheduler) {
    self.scheduler = scheduler
  }

  /// All live toasts, oldest first.
  public private(set) var toasts: [Toast] = []

  /// The toasts to render (the most recent `visibleLimit`), oldest first.
  public var visibleToasts: [Toast] {
    Array(toasts.suffix(Self.visibleLimit))
  }

  /// Pointer is over the toast stack. Pauses auto-dismiss and drives the "Clear all" reveal.
  public var isHovered: Bool = false {
    didSet {
      guard oldValue != isHovered else { return }
      clearAllWork?.cancel()
      clearAllWork = nil
      if isHovered, !toasts.isEmpty {
        clearAllWork = scheduler.schedule(after: Self.clearAllRevealDelay) { [weak self] in
          guard let self, !toasts.isEmpty else { return }
          clearAllWork = nil
          showsClearAll = true
        }
      } else {
        showsClearAll = false
      }
      scheduleDismissal()
      if !isHovered, toasts.isEmpty { onEmpty?() }
    }
  }

  /// Auto-dismiss is allowed (not paused by hover).
  public var canDismiss: Bool {
    !isHovered
  }

  /// "Clear all" capsule is visible (after hovering the stack for 0.4 s).
  public private(set) var showsClearAll: Bool = false

  /// An auto-dismiss is pending.
  public var isDismissalScheduled: Bool {
    dismissalWork != nil
  }

  /// Called right before a new toast is added so deferred overlay layers can mount on demand.
  @ObservationIgnored public var onPost: (@MainActor () -> Void)?
  /// Called after the toast list becomes empty so deferred toast hosting layers can reclaim idle memory.
  @ObservationIgnored public var onEmpty: (@MainActor () -> Void)?

  // MARK: - Mutations

  /// Adds a toast. Ignored (returns `false`) if a toast with the same id is already live.
  @discardableResult
  public func post(_ toast: Toast) -> Bool {
    guard !toasts.contains(where: { $0.id == toast.id }) else { return false }
    let wasEmpty = toasts.isEmpty
    onPost?()
    toasts.append(toast)
    if wasEmpty, isHovered, !showsClearAll, clearAllWork == nil {
      clearAllWork = scheduler.schedule(after: Self.clearAllRevealDelay) { [weak self] in
        guard let self, !toasts.isEmpty else { return }
        clearAllWork = nil
        showsClearAll = true
      }
    }
    scheduleDismissal()
    return true
  }

  /// Removes a toast (✕ button, or programmatic cancel such as after an undo).
  public func dismiss(id: Toast.ID) {
    guard toasts.contains(where: { $0.id == id }) else { return }
    toasts.removeAll { $0.id == id }
    if toasts.isEmpty {
      clearAllWork?.cancel()
      clearAllWork = nil
      showsClearAll = false
    }
    scheduleDismissal()
    if toasts.isEmpty { onEmpty?() }
  }

  /// The toast's ✕: removes it and tells it the person did (`Toast.onDismiss`).
  public func dismissByPerson(id: Toast.ID) {
    let onDismiss = toasts.first { $0.id == id }?.onDismiss
    dismiss(id: id)
    onDismiss?()
  }

  /// Performs a toast's main action and dismisses it.
  public func performAction(id: Toast.ID) {
    guard let action = toasts.first(where: { $0.id == id })?.action else { return }
    dismiss(id: id)
    action.perform()
  }

  /// Performs a toast's second action; the toast stays (the action may update or dismiss it).
  public func performSecondaryAction(id: Toast.ID) {
    toasts.first(where: { $0.id == id })?.secondaryAction?.perform()
  }

  /// Performs one of a toast's `moreActions` (by index): the toast goes, then it runs.
  public func performMoreAction(id: Toast.ID, index: Int) {
    guard let actions = toasts.first(where: { $0.id == id })?.moreActions, actions.indices.contains(index) else { return }
    dismiss(id: id)
    actions[index].perform()
  }

  /// Removes every non-sticky toast (what auto-dismiss does).
  public func clearNonSticky() {
    guard toasts.contains(where: { !$0.sticky }) else { return }
    toasts.removeAll { !$0.sticky }
    if toasts.isEmpty {
      clearAllWork?.cancel()
      clearAllWork = nil
      showsClearAll = false
    }
    scheduleDismissal()
    if toasts.isEmpty { onEmpty?() }
  }

  /// Clears hover state only once the toast stack (`ToastStack`) has gone after its slide-out completes, so its hover
  /// doesn't fall out of step when another toast posts before then.
  public func resetHoverIfEmpty() {
    guard toasts.isEmpty else { return }
    showsClearAll = false
    isHovered = false
  }

  /// "Clear all": removes every toast, including sticky ones, and resets the hover state.
  public func clearAll() {
    let told = toasts.compactMap(\.onDismiss)
    let wasEmpty = toasts.isEmpty
    toasts.removeAll()
    clearAllWork?.cancel()
    clearAllWork = nil
    showsClearAll = false
    isHovered = false
    scheduleDismissal()
    for onDismiss in told { onDismiss() }
    if !wasEmpty { onEmpty?() }
  }

  /// Edits a live toast in place (download progress, title after completion). Returns `false` if no
  /// toast has that id. Content-only edits do not restart the auto-dismiss timer (progress ticks would
  /// otherwise keep every toast alive); changing `sticky`/`showsDismissButton` does.
  @discardableResult
  public func update(id: Toast.ID, _ mutate: (inout Toast) -> Void) -> Bool {
    guard let index = toasts.firstIndex(where: { $0.id == id }) else { return false }
    var toast = toasts[index]
    let before = (toast.sticky, toast.showsDismissButton)
    mutate(&toast)
    toasts[index] = toast
    if (toast.sticky, toast.showsDismissButton) != before {
      scheduleDismissal()
    }
    return true
  }

  // MARK: - Auto-dismiss

  /// (Re)starts the auto-dismiss timer from now. Cancels any pending one first; schedules nothing when
  /// paused or when there is no non-sticky toast to clear.
  func scheduleDismissal() {
    dismissalWork?.cancel()
    dismissalWork = nil
    guard canDismiss, toasts.contains(where: { !$0.sticky }) else { return }

    let delay = toasts.contains { $0.showsDismissButton } ? Self.dismissDelayWithDismissButton : Self.dismissDelay
    dismissalWork = scheduler.schedule(after: delay) { [weak self] in
      guard let self else { return }
      // Clear the handle BEFORE clearing so a reschedule from clearNonSticky() is kept (not orphaned).
      dismissalWork = nil
      clearNonSticky()
    }
  }
}
