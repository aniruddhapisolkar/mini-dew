import Foundation
import Observation

/// Hooks the modal state machine needs from the rest of the command system.
@MainActor
public protocol ModalCenterDelegate: AnyObject {
  /// Lazy Search dismissal cleanup (fresh new pages, hidden special workspaces).
  func modalCenterLazySearchClickOut(keyboardShortcut: Bool)
  /// Esc or a click out of Lazy Search that doesn't close it: the New Page's own search (`NewPageSearchLook`) steps out
  /// of a mode or clears its text first, and stays where there's nowhere to go back to.
  func modalCenterKeepsLazySearch(keyboardShortcut: Bool) -> Bool
  /// "Yes, close pop-up".
  func modalCenterClosePopup()
  /// Toggle an extension popup closed.
  func modalCenterToggleExtensionPopup(_ extensionID: String)
  /// Blur behind Lazy Search: only when not in Replace mode and the main page isn't a new page.
  func modalCenterShouldBlur(for request: LazySearchRequest) -> Bool
  /// Before the modal changes: nothing has been invalidated for it yet, so what's committed here goes out on its own.
  func modalCenterWillChange(from oldValue: Modal?, to newValue: Modal?)
  func modalCenterDidChange(from oldValue: Modal?, to newValue: Modal?)
}

/// The single modal state: one `Modal?`, a fresh `modalID` per presentation (views use it as their
/// identity so every presentation starts with fresh state) and the click-out/Esc rules.
@MainActor
@Observable
public final class ModalCenter {
  public private(set) var modal: Modal?
  public private(set) var modalID = UUID()
  public var blurBackground = false
  /// The mini-window (by its page's tab) the modal shows in instead of the main window:
  /// the key mini-window when it was presented, for the modals that may show there.
  public private(set) var showingInMiniWindowTabID: UUID?
  public var showingInMiniWindow: Bool { showingInMiniWindowTabID != nil }
  /// Modal was opened with a keyboard shortcut (analytics / nudges only).
  @ObservationIgnored public var keyboardShortcutModal: Bool?
  @ObservationIgnored public weak var delegate: (any ModalCenterDelegate)?
  @ObservationIgnored public var miniWindowTabID: () -> UUID? = { nil }
  /// A modal presented from the key mini-window that shows in the browser window: that window comes forward and takes
  /// the keyboard, so what opened is in front and takes the keys. Only while Dew is the active app.
  @ObservationIgnored public var bringBrowserWindowForward: () -> Void = {}
  /// That modal canceled (Esc, a click outside it, a Cancel button, its own key again): the mini-window it came from
  /// (by its page's tab) comes back in front with the keyboard.
  @ObservationIgnored public var returnToMiniWindow: (UUID) -> Void = { _ in }
  /// The key mini-window (by its page's tab) the modal up now was presented from, while it shows in the browser window:
  /// a cancel goes back there (`returnToMiniWindow`). Kept while the modal is replaced in the browser window (a bar's
  /// command opening Settings); cleared when the modal closes any other way (a pick, a command that ran), and the
  /// moment the keyboard leaves the browser window and its own panels (`forgetMiniWindowReturn`): back after another
  /// app or window, a cancel just closes the modal there. Never set by another agent's input (`dew run`, `dew press`,
  /// `dew ui`: `AgentInput`): what it opens doesn't take the keyboard from the person's mini-window.
  @ObservationIgnored public private(set) var presentedFromMiniWindowTabID: UUID?
  /// A backdrop click leaves this modal up (the import while it waits for a System Settings switch: the click that
  /// brings the window back must not close it). Esc still closes it.
  @ObservationIgnored public var keepsModalOnBackdropClick: (Modal) -> Bool = { _ in false }
  /// Esc does this first while it returns true (History's picked rows: Esc lets them go before it closes the bar).
  /// Cleared with every presentation.
  @ObservationIgnored public var escapeOverride: (() -> Bool)?
  /// A sheet over Settings (`SettingsSheet`) takes Esc (`keyboardShortcut: true`) and a backdrop click first: true, it
  /// handled it (closed, or a confirmation ignoring the click) and Settings stays. Cleared with every presentation.
  @ObservationIgnored public var childClickOut: ((_ keyboardShortcut: Bool) -> Bool)?
  /// The tab Settings shows now (its own state, which `dew ui state` can't otherwise see). Cleared with every presentation.
  @ObservationIgnored public var shownPreferencesCategory: PreferencesCategory?
  /// The sheet Settings shows over itself (`SettingsSheet.id`), if any: a sign-in link opened meanwhile goes to the
  /// sign-in card there rather than replacing Settings. Cleared with every presentation.
  @ObservationIgnored public var shownSettingsSheetID: String?

  public init() {}

  public var isPresented: Bool { modal != nil }

  /// Present (replacing any current modal) or dismiss with `nil`.
  public func present(_ newValue: Modal?, keyboardShortcut: Bool? = nil) {
    // Closing the modal an enqueued one waits on: that one shows instead (any other change drops it).
    let next = newValue == nil ? queued : nil
    queued = nil
    let newValue = newValue ?? next
    let oldValue = modal
    delegate?.modalCenterWillChange(from: oldValue, to: newValue)
    modalID = UUID()
    modal = newValue
    escapeOverride = nil
    childClickOut = nil
    shownPreferencesCategory = nil
    shownSettingsSheetID = nil
    blurBackground = false
    if case .lazySearch(let request) = newValue { blurBackground = delegate?.modalCenterShouldBlur(for: request) ?? false }
    let miniWindowTab = miniWindowTabID()
    showingInMiniWindowTabID = newValue?.canShowInMiniWindow(miniWindowTabID: miniWindowTab) == true ? miniWindowTab : nil
    keyboardShortcutModal = nil
    // Presented from the key mini-window but shown in the browser window: that window comes forward with the keyboard
    // (not ⌥⌘N's bar, in its own panel, nor a page's pop-up, which is its page's). Replaced while the browser window
    // has the keyboard: the way back stays.
    let toBrowserWindow = newValue.map { !$0.isQuickSearch && !$0.isPopup } ?? false
    if toBrowserWindow, let miniWindowTab, showingInMiniWindowTabID == nil, !AgentInput.isActive {
      presentedFromMiniWindowTabID = miniWindowTab
      bringBrowserWindowForward()
    } else if !toBrowserWindow || showingInMiniWindowTabID != nil || miniWindowTab != nil {
      presentedFromMiniWindowTabID = nil
    }
    #if DEW_MAX_GLASS_LAB
    // Max glass's `closetrace` switch: a command-bar close's line starts here.
    if oldValue != nil, newValue == nil { MaxGlassCloseTrace.closing() }
    #endif
    delegate?.modalCenterDidChange(from: oldValue, to: newValue)
  }

  public func dismiss() { present(nil) }

  /// Closed as a cancel by the modal's own close (Settings' close button) or the key that opened it, as Esc closes it: a
  /// modal presented from the key mini-window gives that mini-window the keyboard back.
  public func dismissCancelled() {
    cancelling { dismiss() }
  }

  /// A cancel (a Cancel button, Esc, a click outside): `body`, then, when that closed the modal, the mini-window it was
  /// presented from has the keyboard again. A Cancel that goes back to a parent modal keeps the way back for it.
  public func cancelling(_ body: () -> Void) {
    let cameFrom = presentedFromMiniWindowTabID
    body()
    if modal == nil, let cameFrom { returnToMiniWindow(cameFrom) }
  }

  /// The keyboard left the browser window and its own panels (another app, another Dew window or the mini-window
  /// itself, a system panel such as a file picker; not a Dew popover over Settings): the way back to the mini-window is
  /// forgotten, so coming back, Esc, a click outside, the close button or the opening key only close the modal and the
  /// browser window keeps the keyboard.
  public func forgetMiniWindowReturn() { presentedFromMiniWindowTabID = nil }

  /// `tabID`'s mini-window closed: a modal shown there follows the page to the main window, or goes away with it.
  public func miniWindowDidClose(tabID: UUID, pageReturns: Bool) {
    guard showingInMiniWindowTabID == tabID else { return }
    if pageReturns { showingInMiniWindowTabID = nil } else { dismiss() }
  }

  /// Shows `modal` once the modal up now closes, in its place: a dialog button that opens the next modal (every one
  /// closes its dialog after acting, `SensitiveOperation.presentedButtons`). Nothing up: shown at once. Another modal
  /// presented first drops it.
  public func enqueue(_ modal: Modal) {
    guard isPresented else { return present(modal) }
    queued = modal
  }

  /// `enqueue`'s modal, waiting on the modal up now (every `present` clears it).
  @ObservationIgnored private var queued: Modal?

  /// Toggle helper used by many commands: dismiss when `isSame(current)`, else present.
  public func toggle(_ newValue: Modal, keyboardShortcut: Bool = false, isSame: (Modal) -> Bool) {
    if let modal, isSame(modal) { dismissCancelled() } else { present(newValue, keyboardShortcut: keyboardShortcut) }
  }

  /// Esc (`keyboardShortcut: true`) or backdrop click (`false`). A cancel that closes a
  /// modal presented from the key mini-window gives that mini-window the keyboard back.
  public func clickOut(keyboardShortcut: Bool) {
    cancelling { cancel(keyboardShortcut: keyboardShortcut) }
  }

  private func cancel(keyboardShortcut: Bool) {
    if !keyboardShortcut, let modal, keepsModalOnBackdropClick(modal) { return }
    switch modal {
    case .extensionPopup(let extensionID):
      delegate?.modalCenterToggleExtensionPopup(extensionID)
    case .popup(let tabID):
      present(.sensitiveOperation(SensitiveOperation(
        title: "Close pop-up?",
        message: "Are you sure you want to close this pop-up?",
        icon: nil,
        buttons: [
          ModalButton(title: "Yes, close pop-up", style: .mainAction) { [weak self] in self?.delegate?.modalCenterClosePopup() },
          ModalButton(title: "Cancel", style: .cancelAction) { [weak self] in self?.present(.popup(tabID: tabID)) },
        ])))
    case .sensitiveOperation(let operation):
      // Clicks do nothing; Esc runs the last enabled cancel action, else dismisses.
      guard keyboardShortcut else { return }
      if let cancel = operation.buttons.last(where: { $0.style == .cancelAction && $0.shortcutEnabled }) {
        cancel.action()
      } else {
        dismiss()
      }
    case .modalAlert(let content, _):
      guard keyboardShortcut else { dismiss(); return }
      if let cancel = content.buttons.last(where: { $0.style == .cancelAction && $0.shortcutEnabled }) {
        cancel.action()
      } else {
        dismiss()
      }
    case .displayCapturePermissionPrompt(_, _, let deny):
      deny.action()
      dismiss()
    case .lazySearch(let request):
      if keyboardShortcut, escapeOverride?() == true { return }
      if delegate?.modalCenterKeepsLazySearch(keyboardShortcut: keyboardShortcut) == true { return }
      // ⌥⌘N's bar floats over another app, and a mini-window's address bar is the mini-window's: closing either leaves
      // the main window's pages and workspace alone.
      if !request.opensInMiniWindow && showingInMiniWindowTabID == nil {
        delegate?.modalCenterLazySearchClickOut(keyboardShortcut: keyboardShortcut)
      }
      dismiss()
    case .none:
      break
    case .accountPreferences:
      // A sheet over Settings (`SettingsSheet`) takes Esc and the click first; Settings stays under it.
      if childClickOut?(keyboardShortcut) == true { return }
      dismiss()
    case .workspaceOverview:
      // Esc clears its search before it closes the sheet.
      if keyboardShortcut, escapeOverride?() == true { return }
      dismiss()
    default:
      dismiss()
    }
  }
}

/// Modal widths and top offsets.
public enum ModalLayout {
  /// The sign-in modal (`SignInModalView`, `SignInModal`): the signed-out card's 310 pt column, 35 pt either side, at
  /// a fixed height, centered in the window.
  public static let signInSize = CGSize(width: 380, height: 480)

  /// (width, height); `nil` = intrinsic. Widths are clamped to the window width by the host.
  public static func dimensions(for modal: Modal?) -> (width: CGFloat?, height: CGFloat?) {
    switch modal {
    case .popup, .autoSyncPreferences: return (548, 548)
    case .savePassword, .saveCardDetails, .saveAddress, .addNewCreditCard, .installExtensionPrompt, .extensionPermissionsPrompt,
         .extensionRequestPrompt: return (350, nil)
    case .displayCapturePermissionPrompt, .askForName: return (350, 350)
    case .lazySearch: return (822, nil)
    // The Workspaces sheet sizes itself from the window (`WorkspaceOverviewLayout`).
    case .none, .extensionPopup, .spinner, .accountPreferences, .sensitiveOperation, .modalAlert, .workspaceOverview: return (nil, nil)
    case .archivedWorkspaces, .shelves: return (840, nil)
    case .report, .reports: return (590, nil)
    case .favoritePicker: return (740, nil)
    case .syncBrowserView: return (432, nil)
    case .signIn: return (signInSize.width, nil)
    default: return (548, nil)
    }
  }

  /// Distance from the top of the window content (before adding the top-bar height).
  public static func topOffset(for modal: Modal?, windowHeight height: CGFloat) -> CGFloat {
    switch modal {
    case .spinner: return 0
    case .sensitiveOperation: return height * 0.5 - 350 / 2 - 40
    case .popup, .autoSyncPreferences: return (height - 548) / 2
    case .syncBrowserView, .preferencesList: return height * 0.2
    case .lazySearch: return height * 0.26
    case .accountPreferences: return height * 0.15
    case .archivedWorkspaces, .shelves: return max(0, height - 700) / 2
    case .workspaceOverview: return WorkspaceOverviewLayout.margin
    case .report, .reports: return max(40, height * 0.15)
    case .favoritePicker: return max(0, height - FavoritePicker.modalHeight - 48) / 2
    // Centered under the top bar (about 44 pt, added after), so its fixed height fits a short window.
    case .signIn: return max(0, (height - signInSize.height) / 2 - 22)
    case .none, .extensionPopup: return 0
    default: return height * 0.30
    }
  }

  /// Every modal except the spinner is pushed down by the top-bar height.
  public static func addsTopBarHeight(_ modal: Modal?) -> Bool {
    if case .spinner = modal { return false }
    return true
  }
}

/// Where Settings (`.accountPreferences`) sits in its window, counted from the window's top with the top bar in: its own
/// height at `ModalLayout.topOffset` under the top bar. In a window too short for that, it moves up to `margin` under
/// the top bar, then gets shorter, `margin` clear of the window's bottom (its page and its page list scroll inside), as
/// its width gives way to a narrow window.
public struct SettingsModalRoom: Equatable {
  public static let margin: CGFloat = 20
  public var top: CGFloat
  public var height: CGFloat

  public init(top: CGFloat, height: CGFloat) {
    self.top = top
    self.height = height
  }

  /// `height`: Settings' own (`PreferencesView.height`); `topBar`: what the modal layer adds above it.
  public init(windowHeight: CGFloat, topBar: CGFloat, height: CGFloat) {
    let fitted = min(height, max(0, windowHeight - topBar - 2 * Self.margin))
    let placed = topBar + ModalLayout.topOffset(for: .accountPreferences(nil), windowHeight: windowHeight)
    self.init(top: max(topBar + Self.margin, min(placed, windowHeight - Self.margin - fitted)), height: fitted)
  }
}

/// The Workspaces sheet's size in its window: as wide and as tall as the window lets it, a margin all round (the sheet
/// starts under the top bar), up to a width a strip of cards reads well at.
public enum WorkspaceOverviewLayout {
  public static let margin: CGFloat = 24
  public static let maximumWidth: CGFloat = 1180
  public static let maximumHeight: CGFloat = 760
  public static let minimumHeight: CGFloat = 320
  public static let cardWidth: CGFloat = 280
  public static let cardSpacing: CGFloat = 14

  /// `window`: the window's content; `topBarHeight`: what the modal layer adds above the sheet.
  public static func size(in window: CGSize, topBarHeight: CGFloat) -> CGSize {
    let width = min(maximumWidth, max(cardWidth + 2 * margin, window.width - 2 * margin))
    let height = min(maximumHeight, max(minimumHeight, window.height - topBarHeight - 2 * margin))
    return CGSize(width: min(width, window.width), height: height)
  }
}
