import CoreGraphics
import Foundation
import Observation

/// Engine-agnostic core of the built-in password manager ("Dew Keychain"): turns the content
/// script's messages into per-tab state (login fields found, the suggestions list next to a focused field, a pending
/// "Save password?"), and fills through `PasswordsPageScript.dispatchScript`.
///
/// Security rules (bodies are untrusted, `origin` / `isMainFrame` come from the engine):
/// - nothing happens unless Dew is the default password manager (`isActive`);
/// - logins are saved for the host of the frame that submitted them, or an update for the host of the saved login it
///   updates (never a host named by the page), and only asked about while the store can save (`PasswordStore.canSave`:
///   an account owns the open data) and none of the site's saved logins already has them (`pendingSave`);
/// - suggestions / fills only for http(s) frames of the same site as the tab's main frame, with logins of that site;
///   a fill targets the exact frame origin and token that reported the field, and needs a user action (click / ⏎ on a
///   suggestion, or the credentials modal), after the app's authentication (Touch ID / password);
/// - a one-time-code field lists the site's logins that have a one-time code, and a pick fills the login's current code
///   (worked out at that moment from its seed, `OneTimeCodeSeed`) the same way, by the same checks.
@MainActor
@Observable
public final class PasswordsController {
  public struct Suggestion: Equatable, Sendable {
    public var token: String
    public var frameOrigin: String
    public var isMainFrame: Bool
    public var pageHost: String
    public var field: PasswordsPageMessage.Field
    /// Field rect in CSS px of its frame's viewport.
    public var rect: CGRect
    public var devicePixelRatio: Double
    /// Sub-frame position in the page (CSS px), from the top frame; `.zero` for the main frame.
    public var frameOffset: CGPoint?
    public var credentials: [SavedCredential]
    public var showsImportRow: Bool
    /// Highlighted row (passkeys, "Use a phone or security key", credentials, then "More Passwords", then the import
    /// row); old default 0.
    public var selectedIndex: Int
    public var visible: Bool
    /// Last page-script list request sequence accepted for this suggestion (echoed in `list` replies).
    public var seq: Int? = nil
    /// The page's passkey autofill request's passkeys (Dew's own, Chromium patch 0067): the first rows.
    public var passkeys: [PasskeyOffer] = []
    /// "Use a phone or security key" after them (the request can take a passkey from another device).
    public var offersOtherDevice = false
    /// When the list last appeared: a touch doesn't pick a row for `touchDelay` after (`armTouch`).
    public var shownAt: Date = .distantPast
    /// The person focused its field: their own click or Tab just before (`lastPersonFocusInput`), or it's the field they
    /// focused that way with no click or Tab of theirs since (the window back in front). A touch picks only from such a
    /// list (`touchRow`): never one a page's or an agent's focus opened.
    public var byPerson = false

    /// A one-time-code field: its rows are the logins with a code, and nothing else.
    public var isCode: Bool { field == .code }

    /// Rows before the logins: passkeys, then "Use a phone or security key" (never on a code field).
    public var firstCredentialRow: Int { passkeys.count + (offersOtherDevice ? 1 : 0) }
    /// Rows: passkeys (+ another device) + credentials + "More Passwords" (+ "From Safari, Chrome…"); a code field's,
    /// its credentials alone.
    public var rowCount: Int { isCode ? credentials.count : firstCredentialRow + credentials.count + 1 + (showsImportRow ? 1 : 0) }

    /// Field rect in the page's CSS px (frame offset applied); nil while a sub-frame's offset is unknown.
    public var pageRect: CGRect? {
      if isMainFrame { return rect }
      guard let frameOffset else { return nil }
      return rect.offsetBy(dx: frameOffset.x, dy: frameOffset.y)
    }
  }

  public struct PendingSave: Equatable, Sendable {
    public var host: String
    public var username: String
    public var password: String
    /// A login for (host, username) exists with another password.
    public var isUpdate: Bool
  }

  /// The exact page origin, frame origin, stream token, and kind captured when the person chooses a login or code fill
  /// (before Touch ID / device password authentication), required to still be the live target after authentication.
  public struct FillTarget: Equatable, Sendable {
    public var token: String
    public var frameOrigin: String
    public var pageOrigin: String
    public var isCode: Bool
    /// True when the fill was chosen for a focused input (so moving focus to another field or code box invalidates it);
    /// false when targeting a tab's reported login form (e.g. title-bar key button / credentials modal).
    public var fromFocus: Bool
    /// Private page-script input identifier captured at selection (focused field, or reported form anchor).
    public var fieldId: Int?
    /// Per-tab focus generation at selection, so focus changes or detach/reattach during Touch ID invalidate the target.
    public var focusGeneration: Int?
    /// Controller active-state generation at selection; bumped whenever Dew is disabled.
    public var activeGeneration: Int?

    public init(token: String, frameOrigin: String, pageOrigin: String, isCode: Bool = false, fromFocus: Bool = false,
                fieldId: Int? = nil, focusGeneration: Int? = nil, activeGeneration: Int? = nil) {
      self.token = token
      self.frameOrigin = frameOrigin
      self.pageOrigin = pageOrigin
      self.isCode = isCode
      self.fromFocus = fromFocus
      self.fieldId = fieldId
      self.focusGeneration = focusGeneration
      self.activeGeneration = activeGeneration
    }
  }

  public enum RowAction: Equatable, Sendable {
    case fill(SavedCredential)
    /// A pick on a one-time-code field's list: the login's code, not its password.
    case fillCode(SavedCredential)
    case moreCredentials(host: String, typedUsername: String)
    case importPasswords
    /// A passkey from the page's autofill request: the engine signs in with it (Touch ID first).
    case usePasskey(PasskeyOffer)
    /// "Use a phone or security key": the request becomes Dew's passkey card.
    case passkeyFromAnotherDevice
  }

  /// A passkey a page's autofill request offers (names and ids only, never a key).
  public struct PasskeyOffer: Equatable, Sendable, Identifiable {
    public var credentialID: Data
    public var rpID: String
    public var userName: String
    public var displayName: String
    /// Kept in Dew's own store: a touch in the list can sign in with it. False for Apple Passwords' (iCloud Keychain),
    /// which macOS asks for itself.
    public var inDew: Bool
    public var id: Data { credentialID }
    public init(credentialID: Data, rpID: String, userName: String, displayName: String = "", inDew: Bool = true) {
      self.credentialID = credentialID; self.rpID = rpID; self.userName = userName; self.displayName = displayName
      self.inDew = inDew
    }
    public var accountName: String { userName.isEmpty ? displayName : userName }
  }

  // MARK: State

  public private(set) var suggestions: [UUID: Suggestion] = [:]
  public private(set) var pendingSaves: [UUID: PendingSave] = [:]
  /// The page the save prompt was shown for, and the login it shows (`promptDidShow`). A later login on that page
  /// replaces its pending save (a page's own form after its frame's), but the prompt still shows the first one.
  private var promptedSave: (tabID: UUID, host: String, username: String)?
  public private(set) var tabsWithLoginFields: Set<UUID> = []
  /// Tabs where Dew Agent hands a sign-in to the person, or signs in, while another password manager is the default
  /// (`watchForAgent`): the login script runs there only to notice the person's own sign-in and to take Dew Agent's fill,
  /// never to suggest, prompt or fill on its own.
  /// Each watched tab's host when it was watched: the watch ends when the tab's page goes to another site (`tabDidNavigate`), and re-arms on
  /// the same site's next page (`PasswordsSystem.tabDidNavigate`), as a two-step sign-in moves between pages.
  @ObservationIgnored private var agentSites: [UUID: (host: String, since: Date)] = [:]
  /// The watched tabs, while their watch lasts (`agentWatchLifetime`).
  public var agentTabs: Set<UUID> { Set(agentSites.filter { now().timeIntervalSince($0.value.since) <= agentWatchLifetime }.keys) }
  /// How long a watch lasts: it ends sooner when Dew Agent's offer is answered or its sign-in finishes (`endAgentWatch`).
  @ObservationIgnored public var agentWatchLifetime: TimeInterval = 10 * 60
  /// The login the person signed in with on an agent tab, for Dew Agent's "Let Dew Agent use this login next time?"
  /// (`takeNoticedLogin`): gone once taken, or when the watch ends or runs out.
  @ObservationIgnored private var noticedLogins: [UUID: PendingSave] = [:]
  /// The login form each tab reported (`fields`), same site as its page, the main frame's first: what a pick from the
  /// title-bar key button's list fills when no field was focused yet.
  @ObservationIgnored private var reportedForms: [UUID: (token: String, frameOrigin: String, isMainFrame: Bool, fieldId: Int?)] = [:]
  /// Last same-site field focus reported by the page script, tracked independently of `suggestions` (so focusing a
  /// code field with no saved codes still invalidates a pending password Touch-ID target).
  @ObservationIgnored private var lastFocusedField: [UUID: (token: String, frameOrigin: String, field: PasswordsPageMessage.Field, isCode: Bool, seq: Int?, fieldId: Int?)] = [:]
  /// Monotonically incremented whenever a tab reports a field focus or resets focus, invalidating title-bar fills if focus changes during Touch ID.
  @ObservationIgnored private var focusGeneration: [UUID: Int] = [:]
  /// Every live frame that reported login fields in a tab (`fields` adds, `reset` withdraws), so resetting one iframe
  /// recomputes `reportedForms` and `tabsWithLoginFields` from the remaining live reports.
  @ObservationIgnored private var reportedFrameTokens: [UUID: [String: (frameOrigin: String, isMainFrame: Bool, sameSite: Bool, fieldId: Int?)]] = [:]
  /// Hashed tokens (64-bit FNV-1a) of live login frames that overflowed `reportedFrameTokens` capacity (capped at 4096),
  /// paired with their frame origin, so a reset from a never-reported frame can never decrement another frame's record.
  @ObservationIgnored private var overflowFrameOrigins: [UUID: [UInt64: String]] = [:]
  /// Tabs where even `overflowFrameOrigins` reached capacity; keeps the title-bar key lit until navigation.
  @ObservationIgnored private var overflowSaturated: Set<UUID> = []
  /// Monotonically incremented whenever Dew is disabled, invalidating any pending manual Touch ID fill targets.
  @ObservationIgnored private var manualActiveGeneration = 0
  /// Bumped whenever saved logins change (views reload lists).
  public private(set) var revision = 0
  public var isActive: Bool {
    didSet {
      if !isActive {
        deactivateManualFills()
      }
    }
  }
  /// Until true, suggestions offer "From Safari, Chrome…".
  public var importedPasswords: Bool

  @ObservationIgnored public let store: any PasswordStore
  @ObservationIgnored private var offsets: [UUID: [String: CGPoint]] = [:]
  @ObservationIgnored private var recentUsernames: [UUID: (host: String, username: String, date: Date)] = [:]
  @ObservationIgnored private var hideTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var cachedCredentials: [SavedCredential]?
  /// The logins with a one-time code (`SavedCredential.id`), cached like the list.
  @ObservationIgnored private var cachedCodeLogins: Set<String>?
  /// When the store last refused to list logins (`allCredentials`).
  @ObservationIgnored private var failedReadAt: Date?
  /// Logins the user declined to save in a tab ("Not now"): not offered again until the tab closes.
  @ObservationIgnored private var declined: [UUID: Set<String>] = [:]
  /// Each tab's live passkey autofill request (Chromium patch 0067): its passkeys, and whether another device can
  /// answer. Gone when it ends, is used, or the page goes.
  public private(set) var passkeyRequests: [UUID: (passkeys: [PasskeyOffer], otherDevice: Bool)] = [:]

  // MARK: Hooks (app)

  /// Evaluate JS in a tab's main frame (unit tests / engines without direct-frame IPC).
  @ObservationIgnored public var runScript: (UUID, String) -> Void = { _, _ in }
  /// The same, waiting for its JSON-encoded answer (nil: none, or the page couldn't run it): Dew Agent's sign-in.
  @ObservationIgnored public var evaluate: (UUID, String) async -> String? = { _, _ in nil }
  /// Deliver a password payload privately to its exact reporting frame via engine IPC (never via `postMessage` relay).
  @ObservationIgnored public var deliverToFrame: ((UUID, PasswordsPageScript.DispatchPayload) -> Void)?
  /// Deliver a password payload privately to its exact reporting frame and return its JSON answer.
  @ObservationIgnored public var evaluateInFrame: ((UUID, PasswordsPageScript.DispatchPayload) async -> String?)?
  /// Probe the main frame's renderer-owned document-stream token for an unreported-form Dew Agent fill.
  @ObservationIgnored public var probeAgentStream: ((UUID) async -> String?)?
  /// Current main-frame URL of a tab.
  @ObservationIgnored public var mainFrameURL: (UUID) -> URL? = { _ in nil }
  /// A row was chosen (click / ⏎): the app authenticates, then calls `fill(tabID:credential:)` — or opens the
  /// credentials modal / the import view.
  @ObservationIgnored public var onRowAction: (UUID, RowAction) -> Void = { _, _ in }
  /// A row a touch picked in the list (`touched`): the app fills with the touch's proof instead of asking again.
  @ObservationIgnored public var onTouchedRowAction: (UUID, RowAction, TouchProof) -> Void = { _, _, _ in }
  /// A save / update prompt is pending for a tab.
  @ObservationIgnored public var onPendingSave: (UUID, PendingSave) -> Void = { _, _ in }
  /// How long a list shows before a touch may pick a row (a finger already on the sensor mustn't).
  @ObservationIgnored public var touchDelay: TimeInterval = 0.5
  /// Whether a list may open on the tab now: false while one of its page's cards is up (Dew's fill card, a passkey card,
  /// a site's question), which the person answers first; its field focused again under it (Dew back in front) opens
  /// nothing.
  @ObservationIgnored public var opensLists: (UUID) -> Bool = { _ in true }
  /// When the person last clicked the tab's page or pressed Tab in it: the app's own events (a page, `dew key` or `dew ui`
  /// can't make one); nil when they haven't.
  @ObservationIgnored public var lastPersonFocusInput: (UUID) -> Date? = { _ in nil }
  /// How soon after that click or Tab a field's focus counts as the person's.
  @ObservationIgnored public var focusInputWindow: TimeInterval = 1
  /// Per tab, the field the person last focused themselves, and when (`byPerson`).
  @ObservationIgnored private var personFields: [UUID: (token: String, frameOrigin: String, field: PasswordsPageMessage.Field, fieldId: Int?, at: Date)] = [:]
  /// Each tab's armed Touch ID row (`armTouch`), and the last arm's number.
  @ObservationIgnored private var touchArms: [UUID: ListTouchArm] = [:]
  @ObservationIgnored private var touchArmCount = 0
  /// Delay before a blur hides the list (lets a click on the popover land first).
  @ObservationIgnored public var blurDelay: Duration = .milliseconds(250)
  @ObservationIgnored public var now: () -> Date = Date.init
  /// How long a refused read lists nothing before the store is asked again. A locked login keychain may ask to be
  /// unlocked on each read, and logins are read on every login-field focus and Settings redraw.
  @ObservationIgnored public var retryAfterFailedRead: TimeInterval = 60
  /// Waits out the last moments of a one-time code before filling one for Dew Agent (tests make it instant).
  @ObservationIgnored public var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }

  public init(store: any PasswordStore, isActive: Bool = true, importedPasswords: Bool = false) {
    self.store = store
    self.isActive = isActive
    self.importedPasswords = importedPasswords
  }

  // MARK: Saved logins

  /// Every saved login (no secrets), cached until `storeDidChange()`. A read the store refused (a locked keychain, a
  /// denied prompt) lists nothing, and the store is asked again after `storeDidChange()` (Settings › Passwords calls
  /// it when unlocked) or `retryAfterFailedRead`, not on every call: before, the empty list was kept until a save.
  public func allCredentials() -> [SavedCredential] {
    if let cachedCredentials { return cachedCredentials }
    if let failedReadAt, now().timeIntervalSince(failedReadAt) < retryAfterFailedRead { return [] }
    do {
      let all = try store.credentials()
      cachedCredentials = all
      failedReadAt = nil
      return all
    } catch {
      failedReadAt = now()
      return []
    }
  }

  public func credentials(forPageHost host: String, typedUsername: String = "") -> [SavedCredential] {
    SiteMatching.credentials(allCredentials(), forPageHost: host, typedUsername: typedUsername)
  }

  /// The logins that have a one-time code (`SavedCredential.id`s): none when the store won't say.
  public func loginsWithOneTimeCodes() -> Set<String> {
    if let cachedCodeLogins { return cachedCodeLogins }
    let ids = (try? store.loginsWithOneTimeCodes()) ?? []
    cachedCodeLogins = ids
    return ids
  }

  /// Whether `credential` has a one-time code.
  public func hasOneTimeCode(_ credential: SavedCredential) -> Bool { loginsWithOneTimeCodes().contains(credential.id) }

  /// Call after any change to the store made elsewhere (manager, import).
  public func storeDidChange() {
    cachedCredentials = nil
    cachedCodeLogins = nil
    failedReadAt = nil
    revision += 1
  }

  // MARK: Messages

  /// Handles a `didReceiveScriptMessage`; returns false for other message names.
  @discardableResult
  public func handle(name: String, body: String, origin: URL?, isMainFrame: Bool, tabID: UUID) -> Bool {
    guard name == PasswordsPageScript.messageName else { return false }
    guard let message = PasswordsPageMessage.decode(body), let origin, let frameHost = SiteMatching.host(of: origin),
          let frameOrigin = Self.originString(origin) else { return true }
    // Frame retirements (`reset`) always run, even while another password manager is active, so switching back later
    // never resurrects a departed iframe's registration or title-bar key.
    if case let .reset(token) = message {
      handleReset(token: token, frameOrigin: frameOrigin, isMainFrame: isMainFrame, tabID: tabID)
      return true
    }
    guard isActive || agentTabs.contains(tabID) else { return true }
    // Another password manager is the default: only what Dew Agent needs (the form, and the person's own sign-in), no list,
    // no keys, no "Save password?".
    if !isActive {
      switch message {
      case .fields, .username: break
      case let .submit(_, rawUsername, password):
        var username = rawUsername
        if username.isEmpty, let recent = recentUsernames[tabID], SiteMatching.samePasswordSite(recent.host, frameHost),
           now().timeIntervalSince(recent.date) < 600 {
          username = recent.username
        }
        if !username.isEmpty, let pageHost = SiteMatching.host(of: mainFrameURL(tabID)), SiteMatching.samePasswordSite(pageHost, frameHost) {
          let existing = try? store.password(host: frameHost, username: username)
          noticedLogins[tabID] = PendingSave(host: frameHost, username: username, password: password, isUpdate: existing != nil)
        }
        return true
      default: return true
      }
    }
    switch message {
    case let .fields(token, _, fieldId):
      let sameSite = SiteMatching.host(of: mainFrameURL(tabID)).map { SiteMatching.samePasswordSite($0, frameHost) } ?? false
      let selectsTarget = sameSite && !(reportedForms[tabID]?.isMainFrame == true && !isMainFrame)
      var frames = reportedFrameTokens[tabID] ?? [:]
      if let existing = frames[token], existing.frameOrigin != frameOrigin { return true }
      if frames[token] == nil && frames.count >= 512 {
        let selectedToken = reportedForms[tabID]?.token
        if selectsTarget,
           let victim = frames.first(where: { $0.key != selectedToken && !$0.value.sameSite })
             ?? frames.first(where: { $0.key != selectedToken && !$0.value.isMainFrame })
             ?? frames.first(where: { $0.key != selectedToken }) {
          frames[victim.key] = nil
          recordOverflowFrame(tabID: tabID, token: victim.key, frameOrigin: victim.value.frameOrigin)
          frames[token] = (frameOrigin, isMainFrame, sameSite, fieldId)
        } else {
          recordOverflowFrame(tabID: tabID, token: token, frameOrigin: frameOrigin)
        }
      } else {
        frames[token] = (frameOrigin, isMainFrame, sameSite, fieldId)
      }
      reportedFrameTokens[tabID] = frames
      tabsWithLoginFields.insert(tabID)
      if selectsTarget {
        reportedForms[tabID] = (token, frameOrigin, isMainFrame, fieldId)
      }

    case .reset:
      break

    case let .focus(token, field, rect, dpr, empty, typed, seq, fieldId):
      if let prev = suggestions[tabID], prev.token == token, let prevSeq = prev.seq, let seq, seq < prevSeq { return true }
      if let prevFocus = lastFocusedField[tabID], prevFocus.token == token, let prevSeq = prevFocus.seq, let seq, seq < prevSeq { return true }
      guard let pageHost = SiteMatching.host(of: mainFrameURL(tabID)), SiteMatching.samePasswordSite(pageHost, frameHost) else { return true }
      let isCode = field == .code
      // Record the live focused field kind and private fieldId before `empty` / `credentials.isEmpty` guards so
      // focusing a code field with no saved codes (or a non-empty box / second form) invalidates an in-flight Touch-ID target.
      // Same-field reposition reports (scroll/resize/follow) keep the current focusGeneration intact.
      let prevFocused = lastFocusedField[tabID]
      if prevFocused == nil || prevFocused?.token != token || prevFocused?.frameOrigin != frameOrigin ||
          prevFocused?.field != field || prevFocused?.fieldId != fieldId {
        focusGeneration[tabID, default: 0] += 1
      }
      lastFocusedField[tabID] = (token: token, frameOrigin: frameOrigin, field: field, isCode: isCode, seq: seq, fieldId: fieldId)
      let byPerson = personFocused(tabID: tabID, token: token, frameOrigin: frameOrigin, field: field, fieldId: fieldId)
      let dismissPriorPicker = {
        if let prev = self.suggestions[tabID] {
          if prev.token == token && prev.frameOrigin == frameOrigin {
            self.hide(tabID: tabID, token: token, seq: seq)
          } else {
            self.hide(tabID: tabID)
          }
        }
      }
      guard empty else {
        dismissPriorPicker()
        return true
      }
      // The list opens only with something to offer: the site's logins (a code field: those with a one-time code), or
      // the page's passkeys (never on a code field). With none, nothing; the title-bar key
      // button still opens every login and Import.
      let credentials = isCode ? credentials(forPageHost: frameHost).filter(hasOneTimeCode) : credentials(forPageHost: frameHost, typedUsername: typed)
      let passkeyRequest = isCode ? nil : passkeyRequests[tabID]
      guard !credentials.isEmpty || passkeyRequest?.passkeys.isEmpty == false, opensLists(tabID) else {
        dismissPriorPicker()
        return true
      }
      cancelHide(tabID)
      let previous = suggestions[tabID]
      var suggestion = Suggestion(
        token: token, frameOrigin: frameOrigin, isMainFrame: isMainFrame, pageHost: pageHost, field: field, rect: rect,
        devicePixelRatio: dpr, frameOffset: isMainFrame ? .zero : offsets[tabID]?[token], credentials: credentials,
        showsImportRow: !importedPasswords && !isCode, selectedIndex: previous?.token == token && previous?.visible == true ? previous!.selectedIndex : 0,
        visible: true, seq: seq)
      suggestion.shownAt = previous?.token == token && previous?.visible == true ? previous!.shownAt : now()
      suggestion.byPerson = byPerson
      suggestion.passkeys = passkeyRequest?.passkeys ?? []
      suggestion.offersOtherDevice = passkeyRequest.map { $0.otherDevice && !$0.passkeys.isEmpty } ?? false
      suggestions[tabID] = suggestion
      tabsWithLoginFields.insert(tabID)
      sendListState(tabID)

    case let .hide(token, seq):
      guard suggestions[tabID]?.frameOrigin == frameOrigin else { return true }
      hide(tabID: tabID, token: token, seq: seq)

    case let .blur(token, seq, detached):
      if detached {
        let focusedMatches = lastFocusedField[tabID]?.token == token && lastFocusedField[tabID]?.frameOrigin == frameOrigin
        let suggestionMatches = suggestions[tabID]?.token == token && suggestions[tabID]?.frameOrigin == frameOrigin
        guard focusedMatches || suggestionMatches else { return true }
        if let seq {
          if focusedMatches, let prevSeq = lastFocusedField[tabID]?.seq, seq < prevSeq { return true }
          if suggestionMatches, let prevSeq = suggestions[tabID]?.seq, seq < prevSeq { return true }
        }
        if focusedMatches {
          lastFocusedField[tabID] = nil
        }
        focusGeneration[tabID, default: 0] += 1
        if suggestionMatches {
          cancelHide(tabID)
          if suggestions[tabID]?.visible == true {
            suggestions[tabID]?.visible = false
            sendListState(tabID)
          }
          suggestions[tabID] = nil
        }
        return true
      }
      guard var suggestion = suggestions[tabID], suggestion.token == token, suggestion.frameOrigin == frameOrigin else { return true }
      if let seq, let prevSeq = suggestion.seq, seq < prevSeq { return true }
      if let seq {
        suggestion.seq = seq
        suggestions[tabID] = suggestion
      }
      cancelHide(tabID)
      let delay = blurDelay
      hideTasks[tabID] = Task { @MainActor [weak self] in
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        self?.hide(tabID: tabID, token: token)
      }

    case let .key(token, key):
      guard var suggestion = suggestions[tabID], suggestion.token == token, suggestion.frameOrigin == frameOrigin,
            suggestion.visible else { return true }
      switch key {
      case .up:
        suggestion.selectedIndex = max(-1, suggestion.selectedIndex - 1)
      case .down:
        suggestion.selectedIndex = (suggestion.selectedIndex + 1) % suggestion.rowCount
      case .escape:
        hide(tabID: tabID, token: token)
        return true
      case .enter:
        selectRow(tabID: tabID, index: suggestion.selectedIndex)
        return true
      }
      suggestions[tabID] = suggestion
      sendListState(tabID)

    case let .offset(token, x, y):
      // Only the main frame knows where its sub-frames are.
      guard isMainFrame else { return true }
      var tabOffsets = offsets[tabID] ?? [:]
      tabOffsets[token] = CGPoint(x: x, y: y)
      if tabOffsets.count > 32 { tabOffsets = [token: CGPoint(x: x, y: y)] }
      offsets[tabID] = tabOffsets
      if var suggestion = suggestions[tabID], suggestion.token == token, !suggestion.isMainFrame {
        suggestion.frameOffset = CGPoint(x: x, y: y)
        suggestions[tabID] = suggestion
      }

    case let .username(_, username):
      recentUsernames[tabID] = (frameHost, username, now())

    case let .submit(_, rawUsername, password):
      // With neither an account nor a folder to keep it, a save would only fail ("Sign in to save passwords"): no prompt.
      guard store.canSave else { return true }
      var username = rawUsername
      if username.isEmpty, let recent = recentUsernames[tabID], SiteMatching.samePasswordSite(recent.host, frameHost),
         now().timeIntervalSince(recent.date) < 600 {
        username = recent.username
      }
      guard !username.isEmpty, let pending = pendingSave(frameHost: frameHost, username: username, password: password),
            declined[tabID]?.contains(SavedCredential(host: pending.host, username: pending.username).id) != true,
            pendingSaves[tabID] != pending else { return true }
      pendingSaves[tabID] = pending
      onPendingSave(tabID, pending)
    }
    return true
  }

  private nonisolated static func tokenHash(_ token: String) -> UInt64 {
    var h: UInt64 = 14_695_981_039_346_656_037
    for b in token.utf8 {
      h ^= UInt64(b)
      h &*= 1_099_511_628_211
    }
    return h
  }

  private func recordOverflowFrame(tabID: UUID, token: String, frameOrigin: String) {
    var overflow = overflowFrameOrigins[tabID] ?? [:]
    let key = Self.tokenHash(token)
    if overflow[key] != nil || overflow.count < 4096 {
      overflow[key] = frameOrigin
      overflowFrameOrigins[tabID] = overflow
    } else {
      overflowSaturated.insert(tabID)
    }
  }

  private func handleReset(token: String, frameOrigin: String, isMainFrame _: Bool, tabID: UUID) {
    var matchedOwner = false
    if var frames = reportedFrameTokens[tabID], frames[token]?.frameOrigin == frameOrigin {
      matchedOwner = true
      frames[token] = nil
      reportedFrameTokens[tabID] = frames.isEmpty ? nil : frames
    } else if var overflow = overflowFrameOrigins[tabID] {
      let key = Self.tokenHash(token)
      if overflow[key] == frameOrigin {
        matchedOwner = true
        overflow[key] = nil
        overflowFrameOrigins[tabID] = overflow.isEmpty ? nil : overflow
      }
    }
    if reportedForms[tabID]?.token == token, reportedForms[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      let frames = reportedFrameTokens[tabID] ?? [:]
      let replacement = frames.first(where: { $0.value.sameSite && $0.value.isMainFrame })
        ?? frames.first(where: { $0.value.sameSite })
      reportedForms[tabID] = replacement.map { ($0.key, $0.value.frameOrigin, $0.value.isMainFrame, $0.value.fieldId) }
    }
    if suggestions[tabID]?.token == token, suggestions[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      cancelHide(tabID)
      suggestions[tabID] = nil
    }
    if lastFocusedField[tabID]?.token == token, lastFocusedField[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      focusGeneration[tabID, default: 0] += 1
      lastFocusedField[tabID] = nil
    }
    if matchedOwner, var tabOffsets = offsets[tabID] {
      tabOffsets[token] = nil
      offsets[tabID] = tabOffsets.isEmpty ? nil : tabOffsets
    }
    if (reportedFrameTokens[tabID]?.isEmpty ?? true) && (overflowFrameOrigins[tabID]?.isEmpty ?? true)
        && !overflowSaturated.contains(tabID) && suggestions[tabID] == nil {
      tabsWithLoginFields.remove(tabID)
    }
  }

  /// What a login sent from `frameHost` asks, or nil when nothing (also when the store won't say: a refused read, where
  /// a save would likely fail too).
  /// - The frame's host's own login with this username decides when there is one: it's the one Dew lists first and fills
  ///   there. The same password asks nothing; another offers to update it, whatever the site's other hosts hold (a stale
  ///   copy there would otherwise keep being filled).
  /// - Otherwise the site's logins decide, the ones Dew suggests and fills there (`credentials(forPageHost:)`, any host
  ///   of the site), so a login saved for `example.com` and sent from `login.example.com` is already saved: nil when one
  ///   has this username (case and surrounding spaces aside) and this password; a changed password updates the one with
  ///   this exact username, under its host; else it's a new login, saved for the frame's host.
  private func pendingSave(frameHost: String, username: String, password: String) -> PendingSave? {
    func saved(_ credential: SavedCredential) throws -> String? {
      try store.password(host: credential.host, username: credential.username)
    }
    do {
      if let own = try saved(SavedCredential(host: frameHost, username: username)) {
        return own == password ? nil : PendingSave(host: frameHost, username: username, password: password, isUpdate: true)
      }
      let key = Self.usernameKey(username)
      var update: SavedCredential?
      for credential in credentials(forPageHost: frameHost) where credential.host != frameHost || credential.username != username {
        guard Self.usernameKey(credential.username) == key, let saved = try saved(credential) else { continue }
        if saved == password { return nil }
        if update == nil, credential.username == username { update = credential }
      }
      if let update { return PendingSave(host: update.host, username: username, password: password, isUpdate: true) }
      return PendingSave(host: frameHost, username: username, password: password, isUpdate: false)
    } catch {
      return nil
    }
  }

  // MARK: Suggestions

  /// Click on a row, or ⏎ on the highlighted one.
  public func selectRow(tabID: UUID, index: Int) { _ = pick(tabID: tabID, index: index, proof: nil) }

  /// A pick: the person's click or ⏎ (`proof` nil: the app asks before it fills), or a touch on the armed row (`touched`).
  /// True when a row was taken.
  private func pick(tabID: UUID, index: Int, proof: TouchProof?) -> Bool {
    guard let suggestion = suggestions[tabID], suggestion.visible else { return false }
    let action: RowAction
    let login = index - suggestion.firstCredentialRow
    if let passkey = suggestion.passkeys[safe: index] {
      action = .usePasskey(passkey)
      passkeyRequests[tabID] = nil
    } else if suggestion.offersOtherDevice, index == suggestion.passkeys.count {
      action = .passkeyFromAnotherDevice
      passkeyRequests[tabID] = nil
    } else if login >= 0, let credential = suggestion.credentials[safe: login] {
      // Which fill a pick is travels with it: a list hidden since doesn't turn a later fill into a code fill.
      action = suggestion.isCode ? .fillCode(credential) : .fill(credential)
    } else if suggestion.isCode {
      return false
    } else if login == suggestion.credentials.count {
      action = .moreCredentials(host: suggestion.pageHost, typedUsername: "")
    } else if suggestion.showsImportRow, login == suggestion.credentials.count + 1 {
      action = .importPasswords
    } else {
      return false
    }
    hide(tabID: tabID, token: suggestion.token)
    if let proof { onTouchedRowAction(tabID, action, proof) } else { onRowAction(tabID, action) }
    return true
  }

  // MARK: Passkey autofill

  /// A tab's passkey autofill request has these passkeys (replacing earlier ones); a list already up shows them.
  public func setPasskeyRequest(tabID: UUID, passkeys: [PasskeyOffer], otherDevice: Bool) {
    passkeyRequests[tabID] = (passkeys, otherDevice)
    guard var suggestion = suggestions[tabID], suggestion.visible, !suggestion.isCode else { return }
    suggestion.passkeys = passkeys
    suggestion.offersOtherDevice = otherDevice && !passkeys.isEmpty
    suggestion.selectedIndex = min(suggestion.selectedIndex, suggestion.rowCount - 1)
    suggestions[tabID] = suggestion
  }

  /// The tab's passkey autofill request ended (aborted, or its page went).
  public func endPasskeyRequest(tabID: UUID) {
    guard passkeyRequests.removeValue(forKey: tabID) != nil, var suggestion = suggestions[tabID] else { return }
    suggestion.passkeys = []
    suggestion.offersOtherDevice = false
    // Opened for the passkeys alone (no logins for the site): it closes, imported or not, as a list never opens with
    // only More Passwords and the import row.
    if suggestion.visible, suggestion.credentials.isEmpty {
      suggestion.visible = false
    }
    suggestion.selectedIndex = min(suggestion.selectedIndex, suggestion.rowCount - 1)
    suggestions[tabID] = suggestion
    sendListState(tabID)
  }

  public func highlight(tabID: UUID, index: Int) {
    guard var suggestion = suggestions[tabID], suggestion.selectedIndex != index else { return }
    suggestion.selectedIndex = index
    suggestions[tabID] = suggestion
    sendListState(tabID)
  }

  /// The pointer is over the popover: keep it through the field's blur.
  public func cancelHide(_ tabID: UUID) {
    hideTasks.removeValue(forKey: tabID)?.cancel()
  }

  public func hide(tabID: UUID, token: String? = nil, seq: Int? = nil) {
    guard var suggestion = suggestions[tabID], token == nil || suggestion.token == token else { return }
    if let seq, let prevSeq = suggestion.seq, seq < prevSeq { return }
    cancelHide(tabID)
    if let seq { suggestion.seq = seq }
    guard suggestion.visible else {
      suggestions[tabID] = suggestion
      return
    }
    suggestion.visible = false
    suggestions[tabID] = suggestion
    touchArms[tabID] = nil
    sendListState(tabID)
  }

  private func dispatch(_ tabID: UUID, _ payload: PasswordsPageScript.DispatchPayload) {
    if let deliverToFrame {
      deliverToFrame(tabID, payload)
    } else {
      runScript(tabID, PasswordsPageScript.dispatchScript(payload))
    }
  }

  private func sendListState(_ tabID: UUID) {
    guard let suggestion = suggestions[tabID] else { return }
    let payload = PasswordsPageScript.DispatchPayload.list(origin: suggestion.frameOrigin, token: suggestion.token, showing: suggestion.visible,
                                                           highlighted: suggestion.visible && suggestion.selectedIndex >= 0, seq: suggestion.seq)
    dispatch(tabID, payload)
  }

  // MARK: Fill

  public enum FillError: Error, Equatable, Sendable {
    case noLoginField, notSameSite, missingPassword, missingCode
  }

  /// Where an agent fill for the tab goes: the field it last reported focused, else the active suggestion, else the
  /// login form it reported.
  private func fillTarget(_ tabID: UUID) -> (token: String, frameOrigin: String)? {
    if let focused = lastFocusedField[tabID] { return (focused.token, focused.frameOrigin) }
    if let suggestion = suggestions[tabID] { return (suggestion.token, suggestion.frameOrigin) }
    return reportedForms[tabID].map { ($0.token, $0.frameOrigin) }
  }

  private func deactivateManualFills() {
    manualActiveGeneration += 1
    for tabID in Set(suggestions.keys).union(lastFocusedField.keys).union(reportedForms.keys) {
      focusGeneration[tabID, default: 0] += 1
    }
    for task in hideTasks.values { task.cancel() }
    hideTasks.removeAll()
    for tabID in Array(suggestions.keys) {
      if suggestions[tabID]?.visible == true {
        suggestions[tabID]?.visible = false
        sendListState(tabID)
      }
    }
    suggestions.removeAll()
    lastFocusedField.removeAll()
  }

  /// Stream tokens currently pinned by a tab's active suggestion, focused field, or reported form (so host-side
  /// frame caches never evict an open picker or pending fill target).
  public func activeTokens(for tabID: UUID) -> Set<String> {
    var tokens: Set<String> = []
    if let tok = suggestions[tabID]?.token, !tok.isEmpty { tokens.insert(tok) }
    if let tok = lastFocusedField[tabID]?.token, !tok.isEmpty { tokens.insert(tok) }
    if let tok = reportedForms[tabID]?.token, !tok.isEmpty { tokens.insert(tok) }
    return tokens
  }

  /// Withdraws a frame token whose host-side frame binding was evicted or invalidated.
  public func dropFrameBinding(token: String, origin: URL?, isMainFrame: Bool, tabID: UUID) {
    guard !token.isEmpty, let origin, let frameOrigin = Self.originString(origin) else { return }
    handleReset(token: token, frameOrigin: frameOrigin, isMainFrame: isMainFrame, tabID: tabID)
  }

  /// Captures the exact page origin, frame origin, stream token, and field kind at selection (before Touch ID / device
  /// password), so a replacement frame, detachment, manager switch, or focus change during authentication cannot receive the fill.
  public func passwordFillTarget(tabID: UUID, code: Bool = false) -> FillTarget? {
    guard isActive else { return nil }
    guard let pageURL = mainFrameURL(tabID), let pageOrigin = Self.originString(pageURL) else { return nil }
    let focusGen = focusGeneration[tabID] ?? 0
    if code {
      guard let suggestion = suggestions[tabID], suggestion.isCode else { return nil }
      if let focused = lastFocusedField[tabID],
         !focused.isCode || focused.token != suggestion.token || focused.frameOrigin != suggestion.frameOrigin {
        return nil
      }
      return FillTarget(token: suggestion.token, frameOrigin: suggestion.frameOrigin, pageOrigin: pageOrigin, isCode: true,
                        fromFocus: true, fieldId: lastFocusedField[tabID]?.fieldId, focusGeneration: focusGen,
                        activeGeneration: manualActiveGeneration)
    }
    if let focused = lastFocusedField[tabID], !focused.isCode {
      return FillTarget(token: focused.token, frameOrigin: focused.frameOrigin, pageOrigin: pageOrigin, isCode: false,
                        fromFocus: true, fieldId: focused.fieldId, focusGeneration: focusGen,
                        activeGeneration: manualActiveGeneration)
    }
    if let reported = reportedForms[tabID] {
      return FillTarget(token: reported.token, frameOrigin: reported.frameOrigin, pageOrigin: pageOrigin, isCode: false,
                        fromFocus: false, fieldId: reported.fieldId, focusGeneration: focusGen,
                        activeGeneration: manualActiveGeneration)
    }
    if let suggestion = suggestions[tabID], !suggestion.isCode {
      return FillTarget(token: suggestion.token, frameOrigin: suggestion.frameOrigin, pageOrigin: pageOrigin, isCode: false,
                        fromFocus: true, focusGeneration: focusGen, activeGeneration: manualActiveGeneration)
    }
    return nil
  }

  private func prepareFillPayload(tabID: UUID, credential: SavedCredential,
                                  target expected: FillTarget? = nil) throws -> PasswordsPageScript.DispatchPayload {
    guard isActive else { throw FillError.noLoginField }
    if let expected, let gen = expected.activeGeneration, gen != manualActiveGeneration {
      throw FillError.noLoginField
    }
    let target: (token: String, frameOrigin: String)
    var expectedFieldId: Int? = nil
    var fromFocus = false
    if let expected {
      guard !expected.isCode else { throw FillError.noLoginField }
      if let expectedGen = expected.focusGeneration, (focusGeneration[tabID] ?? 0) != expectedGen {
        throw FillError.noLoginField
      }
      if expected.fromFocus {
        guard let focused = lastFocusedField[tabID], !focused.isCode,
              focused.token == expected.token, focused.frameOrigin == expected.frameOrigin,
              expected.fieldId == nil || focused.fieldId == expected.fieldId else {
          throw FillError.noLoginField
        }
        target = (focused.token, focused.frameOrigin)
        expectedFieldId = expected.fieldId
        fromFocus = true
      } else {
        guard (lastFocusedField[tabID] == nil || lastFocusedField[tabID]?.isCode == true),
              let reported = reportedForms[tabID],
              reported.token == expected.token, reported.frameOrigin == expected.frameOrigin,
              expected.fieldId == nil || reported.fieldId == expected.fieldId else {
          throw FillError.noLoginField
        }
        target = (reported.token, reported.frameOrigin)
        expectedFieldId = expected.fieldId ?? reported.fieldId
        fromFocus = false
      }
      if evaluateInFrame != nil, expectedFieldId == nil {
        throw FillError.noLoginField
      }
    } else if let focused = lastFocusedField[tabID], !focused.isCode {
      target = (focused.token, focused.frameOrigin)
      expectedFieldId = focused.fieldId
      fromFocus = true
    } else if let reported = reportedForms[tabID] {
      target = (reported.token, reported.frameOrigin)
      expectedFieldId = reported.fieldId
      fromFocus = false
    } else if let suggestion = suggestions[tabID], !suggestion.visible || !suggestion.isCode {
      target = (suggestion.token, suggestion.frameOrigin)
      fromFocus = true
    } else {
      throw FillError.noLoginField
    }
    guard let pageURL = mainFrameURL(tabID), let pageOrigin = Self.originString(pageURL), let pageHost = SiteMatching.host(of: pageURL),
          let frameHost = SiteMatching.host(of: URL(string: target.frameOrigin)),
          expected == nil || pageOrigin == expected?.pageOrigin,
          SiteMatching.samePasswordSite(pageHost, frameHost),
          SiteMatching.samePasswordSite(credential.host, frameHost) else { throw FillError.notSameSite }
    guard let password = try? store.password(host: credential.host, username: credential.username) else { throw FillError.missingPassword }
    return .fill(origin: target.frameOrigin, pageOrigin: pageOrigin, token: target.token,
                 username: credential.username, password: password, expectedFieldId: expectedFieldId, fromFocus: fromFocus)
  }

  private func prepareFillCodePayload(tabID: UUID, credential: SavedCredential,
                                      target expected: FillTarget? = nil) throws -> PasswordsPageScript.DispatchPayload {
    guard isActive else { throw FillError.noLoginField }
    if let expected, let gen = expected.activeGeneration, gen != manualActiveGeneration {
      throw FillError.noLoginField
    }
    guard let suggestion = suggestions[tabID], suggestion.isCode else { throw FillError.noLoginField }
    if let focused = lastFocusedField[tabID],
       !focused.isCode || focused.token != suggestion.token || focused.frameOrigin != suggestion.frameOrigin {
      throw FillError.noLoginField
    }
    if let expected {
      if let expectedGen = expected.focusGeneration, (focusGeneration[tabID] ?? 0) != expectedGen {
        throw FillError.noLoginField
      }
      guard expected.isCode, suggestion.token == expected.token, suggestion.frameOrigin == expected.frameOrigin,
            expected.fieldId == nil || lastFocusedField[tabID]?.fieldId == expected.fieldId else {
        throw FillError.noLoginField
      }
      if evaluateInFrame != nil, (expected.fieldId ?? lastFocusedField[tabID]?.fieldId) == nil {
        throw FillError.noLoginField
      }
    }
    guard let pageURL = mainFrameURL(tabID), let pageOrigin = Self.originString(pageURL), let pageHost = SiteMatching.host(of: pageURL),
          let frameHost = SiteMatching.host(of: URL(string: suggestion.frameOrigin)),
          expected == nil || pageOrigin == expected?.pageOrigin,
          SiteMatching.samePasswordSite(pageHost, frameHost),
          SiteMatching.samePasswordSite(credential.host, frameHost) else { throw FillError.notSameSite }
    guard let seed = try? store.oneTimeCode(host: credential.host, username: credential.username) else { throw FillError.missingCode }
    return .fillCode(origin: suggestion.frameOrigin, pageOrigin: pageOrigin, token: suggestion.token,
                     code: seed.code(at: now()), expectedFieldId: expected?.fieldId ?? lastFocusedField[tabID]?.fieldId,
                     fromFocus: true)
  }

  nonisolated static func didFillLogin(_ answer: String) -> Bool {
    guard let data = answer.data(using: .utf8),
          let dict = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
      return false
    }
    if dict["incomplete"] as? Bool == true { return false }
    return (dict["user"] as? Bool == true) || (dict["pass"] as? Bool == true)
  }

  nonisolated static func didFillCode(_ answer: String) -> Bool {
    guard let data = answer.data(using: .utf8),
          let dict = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] else {
      return false
    }
    return dict["code"] as? Bool == true
  }

  /// Fills `credential` into the field the tab last reported (after the app authenticated the user), or, with no field
  /// focused yet (a pick from the title-bar key button's list), into the login form the page reported. When `target` is
  /// supplied (captured before Touch ID), refuses the fill unless the exact same page origin, frame origin, stream
  /// token, and non-code field kind are still the live target.
  public func fill(tabID: UUID, credential: SavedCredential, target expected: FillTarget? = nil) throws {
    let payload = try prepareFillPayload(tabID: tabID, credential: credential, target: expected)
    dispatch(tabID, payload)
  }

  /// Same as `fill`, awaiting the renderer's confirmation when direct-frame IPC (`evaluateInFrame`) is wired so a
  /// rejected fill (vanished frame, rewritten document, or repurposed field) throws `.noLoginField`.
  public func fillAndConfirm(tabID: UUID, credential: SavedCredential, target expected: FillTarget? = nil) async throws {
    let payload = try prepareFillPayload(tabID: tabID, credential: credential, target: expected)
    if let evaluateInFrame {
      guard let answer = await evaluateInFrame(tabID, payload), Self.didFillLogin(answer) else {
        throw FillError.noLoginField
      }
    } else {
      dispatch(tabID, payload)
    }
  }

  /// Fills the login's current one-time code (worked out now from its seed) into the code field the person picked it on
  /// (a `.fillCode` row, after the app authenticated the user), by the same frame, token and site checks as `fill`.
  public func fillCode(tabID: UUID, credential: SavedCredential, target expected: FillTarget? = nil) throws {
    let payload = try prepareFillCodePayload(tabID: tabID, credential: credential, target: expected)
    dispatch(tabID, payload)
  }

  /// Same as `fillCode`, awaiting renderer write confirmation when `evaluateInFrame` is wired.
  public func fillCodeAndConfirm(tabID: UUID, credential: SavedCredential, target expected: FillTarget? = nil) async throws {
    let payload = try prepareFillCodePayload(tabID: tabID, credential: credential, target: expected)
    if let evaluateInFrame {
      guard let answer = await evaluateInFrame(tabID, payload), Self.didFillCode(answer) else {
        throw FillError.noLoginField
      }
    } else {
      dispatch(tabID, payload)
    }
  }

  /// What Dew Agent's sign-in came to (`agentFill`).
  public enum AgentFillOutcome: Equatable, Sendable {
    /// Filled: the password too, or only a first step's username; and sent, or not (no form, or its button does more
    /// than sign in: `AgentFill.button`). A code box in the form itself took the login's code too (`AgentFill.codeFilled`),
    /// or was left for the person (`AgentFill.codeKind`, and the form wasn't sent).
    case filled(password: Bool, submitted: Bool)
    /// A code step: Dew filled the login's current one-time code, and sent it or not.
    case code(submitted: Bool)
    /// A code step Dew can't fill: the page wants a texted or emailed code, or the login has no one-time code.
    case codeWanted(OneTimeCodeKind)
    /// A sign-in's code step Dew can't send itself (no form, no button, or one it doesn't take for a sign-in's: boxes
    /// that send themselves, a script's own button): nothing filled, so no code is left on the page.
    case codeCantSend
    /// A username or password form while the Allow covers only the code step: another sign-in, which asks again.
    case needsAllow
    /// A sign-in form inside a frame of the page took it; what it did there can't come back (the page after shows it).
    case sentToFrame
    case noLoginField
    /// The form changed mid-fill (for example, a planned password field disappeared, hid, or could not be written
    /// after the username was written): Dew stopped without submitting.
    case formChanged
    /// The form does more than sign in (a sign-up, an email change, a new password): nothing filled.
    case notLogin
    /// Not a secure page, or the form, the page and the login aren't one site.
    case otherSite
    /// The store wouldn't give the password (a locked Keychain, a refused prompt).
    case unavailable
  }

  public struct AgentFill: Equatable, Sendable {
    public var outcome: AgentFillOutcome
    /// The password read for it, to take out of what Dew Agent reads afterwards; nil when none was read.
    public var password: String?
    /// The form's submit button, as it reads, when Dew left it unpressed because it does more than sign in.
    public var button: String?
    /// The one-time code worked out for it, to take out of what Dew Agent reads too; nil when the login has none.
    public var code: String?
    /// A code box in the sign-in form took the code (`.filled`).
    public var codeFilled = false
    /// What the page's code box wants, when Dew left it (`.filled`) or couldn't fill it (`.codeWanted` carries it too).
    public var codeKind: OneTimeCodeKind?
    /// The code may be on the page: filled, given to a frame (whose answer can't come back), or sent to a page that
    /// didn't answer. What Dew Agent reads is scrubbed of it then.
    public var codeReachedPage = false
    /// A password dispatch received no reply (timed out or navigated before answering), so the password may have
    /// reached the page and the approval must not remain active for another sign-in.
    public var passwordReachedPage = false
    /// What to take out of what Dew Agent reads from now on: the password read for it, and the code when it may be on the page
    /// (a code the page script was sent but didn't fill isn't).
    public var secrets: [String] { (password.map { [$0] } ?? []) + (codeReachedPage ? code.map { [$0] } ?? [] : []) }
    /// A code box in the sign-in form that Dew left (`.filled`): what it wants.
    public var codeLeft: OneTimeCodeKind? { if case .filled = outcome, !codeFilled { codeKind } else { nil } }
    public init(_ outcome: AgentFillOutcome, password: String? = nil, button: String? = nil, code: String? = nil, codeFilled: Bool = false,
                codeKind: OneTimeCodeKind? = nil) {
      self.outcome = outcome; self.password = password; self.button = button
      self.code = code; self.codeFilled = codeFilled; self.codeKind = codeKind
    }
  }

  /// Genuine loopback host check: `localhost`, `*.localhost`, IPv6 `::1`, or a valid 4-octet IPv4 address in
  /// `127.0.0.0/8` (rejecting public DNS names like `127.evil.com`).
  nonisolated public static func isLoopbackHost(_ rawHost: String) -> Bool {
    var host = rawHost.lowercased()
    if host.hasSuffix(".") { host.removeLast() }
    if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]" {
      return true
    }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    var octets: [UInt8] = []
    octets.reserveCapacity(4)
    for part in parts {
      guard !part.isEmpty, part.count <= 3, !(part.count > 1 && part.first == "0"),
            part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
            let value = UInt8(part) else {
        return false
      }
      octets.append(value)
    }
    return octets[0] == 127
  }

  /// A page Dew Agent may sign in on: https, or a page on this Mac (localhost, 127.0.0.0/8, ::1), which browsers count as secure.
  nonisolated public static func isSecureForAgent(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased() else { return false }
    if scheme == "https" { return true }
    guard scheme == "http", let host = url.host else { return false }
    return isLoopbackHost(host)
  }

  /// Dew Agent's sign-in (`DewAgentSignIn.swift`; the person allowed it in the chat and proved it's them first): the person's
  /// fill's rules (the page, the form's frame and the login one site by the Public Suffix List, the exact frame and
  /// token that reported the form) plus a secure page and frame; then the form is sent. With no form reported yet (a
  /// first step with only a username), the top frame's own form, found by the page script. Works while Dew is the
  /// default password manager only.
  ///
  /// The login's one-time code, when it has one, goes along for a code step (or a code box in the form): worked out now,
  /// a code with under 3 seconds left waited out first. `password` false: the Allow covers only the code step (the
  /// password went in), so no username or password is sent, and a sign-in form comes back `needsAllow`.
  public func agentFill(tabID: UUID, credential: SavedCredential, password includePassword: Bool = true) async -> AgentFill {
    guard isActive || agentTabs.contains(tabID) else { return AgentFill(.unavailable) }
    guard let pageURL = mainFrameURL(tabID), Self.isSecureForAgent(pageURL), let pageOrigin = Self.originString(pageURL),
          let pageHost = SiteMatching.host(of: pageURL), SiteMatching.samePasswordSite(credential.host, pageHost) else { return AgentFill(.otherSite) }
    func probeStream() async -> String? {
      if let probeAgentStream {
        guard let raw = await probeAgentStream(tabID), !raw.isEmpty else { return nil }
        return raw
      }
      guard let raw = await evaluate(tabID, PasswordsPageScript.agentStreamScript) else { return nil }
      return Self.decodeStreamToken(raw)
    }
    var target: (token: String, frameOrigin: String, streamToken: String?) = ("", pageOrigin, nil)
    if let reported = fillTarget(tabID) {
      guard let frameURL = URL(string: reported.frameOrigin), Self.isSecureForAgent(frameURL), let frameHost = SiteMatching.host(of: frameURL),
            SiteMatching.samePasswordSite(pageHost, frameHost) else { return AgentFill(.otherSite) }
      target = (reported.token, reported.frameOrigin, nil)
    } else {
      guard let stream = await probeStream() else { return AgentFill(.noLoginField) }
      guard isActive || agentTabs.contains(tabID) else { return AgentFill(.unavailable) }
      guard let currentURL = mainFrameURL(tabID), Self.isSecureForAgent(currentURL),
            Self.originString(currentURL) == pageOrigin else { return AgentFill(.otherSite) }
      target = ("", pageOrigin, stream)
    }
    var code: String?
    if let seed = try? store.oneTimeCode(host: credential.host, username: credential.username) {
      let left = seed.secondsLeft(at: now())
      if left < 3 {
        await sleep(.seconds(left))
        guard isActive || agentTabs.contains(tabID) else { return AgentFill(.unavailable) }
        guard let currentURL = mainFrameURL(tabID), Self.isSecureForAgent(currentURL),
              Self.originString(currentURL) == pageOrigin else { return AgentFill(.otherSite) }
        if target.token.isEmpty {
          guard await probeStream() == target.streamToken else {
            return AgentFill(.noLoginField)
          }
          // Re-verify active manager/watch and page origin after the final suspension (probeStream) before reading secrets.
          guard isActive || agentTabs.contains(tabID) else { return AgentFill(.unavailable) }
          guard let afterURL = mainFrameURL(tabID), Self.isSecureForAgent(afterURL),
                Self.originString(afterURL) == pageOrigin else { return AgentFill(.otherSite) }
        } else {
          let focusedMatches = lastFocusedField[tabID]?.token == target.token && lastFocusedField[tabID]?.frameOrigin == target.frameOrigin
          let suggestionMatches = suggestions[tabID]?.token == target.token && suggestions[tabID]?.frameOrigin == target.frameOrigin
          let reportMatches = reportedFrameTokens[tabID]?[target.token]?.frameOrigin == target.frameOrigin
          guard focusedMatches || suggestionMatches || reportMatches else {
            return AgentFill(.noLoginField)
          }
        }
      }
      code = seed.code(at: now())
    }
    var password: String?
    if includePassword {
      guard let read = try? store.password(host: credential.host, username: credential.username) else { return AgentFill(.unavailable) }
      password = read
    }
    let payload = PasswordsPageScript.DispatchPayload.agentFill(origin: target.frameOrigin, pageOrigin: pageOrigin, token: target.token,
                                                                streamToken: target.streamToken,
                                                                username: includePassword ? credential.username : nil, password: password, code: code)
    let answer: String?
    if let evaluateInFrame {
      answer = await evaluateInFrame(tabID, payload)
    } else {
      answer = await evaluate(tabID, PasswordsPageScript.dispatchScript(payload))
    }
    guard let answer else {
      var unanswered = AgentFill(.noLoginField, password: password, code: code)
      unanswered.codeReachedPage = code != nil
      unanswered.passwordReachedPage = includePassword
      return unanswered
    }
    var filled = Self.agentFillOutcome(answer)
    filled.password = password
    filled.code = code
    filled.codeReachedPage = code != nil && (filled.codeFilled || filled.codeReachedPage || filled.outcome == .sentToFrame)
    return filled
  }

  nonisolated static func decodeStreamToken(_ answer: String) -> String? {
    guard let data = answer.data(using: .utf8),
          let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String,
          PasswordsPageMessage.isToken(value) else { return nil }
    return value
  }

  /// The page script's answer to an agent fill (JSON): what it filled and sent, the button it left unpressed, and a code
  /// box it filled or left; "relayed" when a sub-frame took it, whose answer can't come back. No secrets in it.
  nonisolated static func agentFillOutcome(_ answer: String) -> AgentFill {
    guard let data = answer.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
      return AgentFill(.noLoginField)
    }
    if value as? String == "relayed" { return AgentFill(.sentToFrame) }
    guard let filled = value as? [String: Any] else { return AgentFill(.noLoginField) }
    if filled["notDispatched"] as? Bool == true { return AgentFill(.noLoginField) }
    if filled["notLogin"] as? Bool == true { return AgentFill(.notLogin) }
    if filled["needsAllow"] as? Bool == true { return AgentFill(.needsAllow) }
    if filled["cantSend"] as? Bool == true { return AgentFill(.codeCantSend) }
    let submitted = filled["submitted"] as? Bool ?? false
    let partialCode = filled["partialCode"] as? Bool == true
    let incomplete = filled["incomplete"] as? Bool == true
    let button = (filled["button"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
    let kind = (filled["codeKind"] as? String).map { OneTimeCodeKind(page: $0) }
    let user = filled["user"] as? Bool ?? false, pass = filled["pass"] as? Bool ?? false
    let codeFilled = filled["code"] as? Bool == true
    if incomplete || (partialCode && (user || pass)) {
      var changed = AgentFill(.formChanged, codeFilled: codeFilled, codeKind: kind)
      if pass { changed.passwordReachedPage = true }
      if partialCode || codeFilled { changed.codeReachedPage = true }
      return changed
    }
    if codeFilled, filled["user"] == nil, filled["pass"] == nil {
      return AgentFill(.code(submitted: submitted), button: submitted ? nil : button, codeFilled: true, codeKind: kind)
    }
    guard user || pass else {
      if partialCode {
        var partial = AgentFill(.noLoginField, codeKind: kind)
        partial.codeReachedPage = true
        return partial
      }
      if let kind { return AgentFill(.codeWanted(kind), codeKind: kind) }
      return AgentFill(.noLoginField)
    }
    var result = AgentFill(.filled(password: pass, submitted: submitted), button: submitted ? nil : button,
                           codeFilled: filled["code"] as? Bool == true, codeKind: kind)
    if partialCode { result.codeReachedPage = true }
    return result
  }

  /// Another password manager is the default: the tab takes the login script's messages Dew Agent needs (`agentTabs`). The
  /// app evaluates the script there first.
  public func watchForAgent(_ tabID: UUID) {
    guard let host = SiteMatching.host(of: mainFrameURL(tabID)) else { return }
    agentSites[tabID] = (host, now())
  }

  /// The watch is done: Dew Agent's offer was answered, or its sign-in on the tab finished. What it noticed goes too.
  public func endAgentWatch(_ tabID: UUID) {
    agentSites[tabID] = nil
    noticedLogins[tabID] = nil
  }

  /// The login the person signed in with on an agent tab since it was watched, when it isn't the one saved already:
  /// once, and only while the watch lasts.
  public func takeNoticedLogin(tabID: UUID) -> PendingSave? {
    guard let noticed = noticedLogins.removeValue(forKey: tabID), agentTabs.contains(tabID) else { return nil }
    let saved = try? store.password(host: noticed.host, username: noticed.username)
    return saved == noticed.password ? nil : noticed
  }

  // MARK: Save prompt

  /// "Save" / "Update" in the prompt (username / password may have been edited there).
  public func confirmSave(tabID: UUID, username: String, password: String) throws {
    guard let pending = pendingSaves[tabID] else { return }
    try savePrompted(host: pending.host, username: username, password: password)
    pendingSaves[tabID] = nil
    storeDidChange()
  }

  /// Saves a login from a save prompt: a login already saved for (host, username) keeps its label, and no other login
  /// is touched (a username edited in the prompt is a new login; the one the page submitted under may be saved too).
  /// Call `storeDidChange()` after.
  public func savePrompted(host: String, username: String, password: String) throws {
    let label = allCredentials().first { $0.host == host && $0.username == username }?.label ?? ""
    try store.upsert(host: host, username: username, password: password, label: label)
  }

  /// "Not now" / Cancel: forget the prompt and don't offer this login again in the tab.
  public func dismissSave(tabID: UUID) {
    if let pending = pendingSaves[tabID] {
      declined[tabID, default: []].insert(SavedCredential(host: pending.host, username: pending.username).id)
    }
    pendingSaves[tabID] = nil
  }

  // MARK: Tab lifecycle

  /// Main-frame navigation committed: fields and suggestions belong to the old document (pending saves stay). A watch for
  /// Dew Agent ends when the page goes to another site, the login it noticed with it.
  public func tabDidNavigate(_ tabID: UUID) {
    if let watched = agentSites[tabID] {
      // The same site as passwords count it (the iOS app's site matching has the same rule).
      let sameSite = SiteMatching.host(of: mainFrameURL(tabID)).map { SiteMatching.samePasswordSite($0, watched.host) } ?? false
      if !sameSite {
        agentSites[tabID] = nil
        noticedLogins[tabID] = nil
      }
    }
    cancelHide(tabID)
    suggestions[tabID] = nil
    touchArms[tabID] = nil
    personFields[tabID] = nil
    lastFocusedField[tabID] = nil
    focusGeneration[tabID] = nil
    passkeyRequests[tabID] = nil
    reportedForms[tabID] = nil
    reportedFrameTokens[tabID] = nil
    overflowFrameOrigins[tabID] = nil
    overflowSaturated.remove(tabID)
    offsets[tabID] = nil
    tabsWithLoginFields.remove(tabID)
  }

  /// The save prompt now shows `tabID`'s pending login (`PasswordsSystem.presentSaveModal`).
  public func promptDidShow(for tabID: UUID) {
    promptedSave = pendingSaves[tabID].map { (tabID, $0.host, $0.username) }
  }

  /// Whether closing `tabID` leaves the save prompt for `host` + `username` without a page: `tabID` has that login
  /// pending, or the prompt was shown for it there (`promptDidShow`), and no other tab has it pending. The prompt then
  /// goes with the page rather than staying over the next one (`PasswordsSystem.tabDidClose`). Ask before
  /// `tabDidClose(tabID)`, which forgets the pending save.
  public func isPromptOrphaned(byClosing tabID: UUID, host: String, username: String) -> Bool {
    let pending = pendingSaves[tabID].map { $0.host == host && $0.username == username } ?? false
    let shownFor = promptedSave.map { $0.tabID == tabID && $0.host == host && $0.username == username } ?? false
    guard pending || shownFor else { return false }
    return !pendingSaves.contains { $0.key != tabID && $0.value.host == host && $0.value.username == username }
  }

  public func tabDidClose(_ tabID: UUID) {
    agentSites[tabID] = nil
    noticedLogins[tabID] = nil
    if promptedSave?.tabID == tabID { promptedSave = nil }
    tabDidNavigate(tabID)
    pendingSaves[tabID] = nil
    recentUsernames[tabID] = nil
    declined[tabID] = nil
  }

  /// A page that goes with its save unanswered, handing it to `successor`: a site's sign-in pop-up that closes once its
  /// login is submitted, whose save the page that opened it asks about. Logins declined in it stay declined there; a
  /// save `successor` has pending already is kept. Returns the save `successor` now has from it.
  @discardableResult
  public func tabDidClose(_ tabID: UUID, handingSaveTo successor: UUID) -> PendingSave? {
    let pending = pendingSaves[tabID]
    let wasPrompted = promptedSave?.tabID == tabID
    if let declinedHere = declined[tabID] { declined[successor, default: []].formUnion(declinedHere) }
    tabDidClose(tabID)
    guard let pending, pendingSaves[successor] == nil else { return nil }
    pendingSaves[successor] = pending
    if wasPrompted { promptedSave = (successor, pending.host, pending.username) }
    return pending
  }

  /// A username as the "already saved?" check compares it: sites take an email in any case, and an imported login can
  /// keep spaces the page's field trims.
  nonisolated static func usernameKey(_ username: String) -> String {
    username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  static func originString(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", let rawHost = url.host?.lowercased() else { return nil }
    let host = (rawHost.contains(":") && !rawHost.hasPrefix("[")) ? "[\(rawHost)]" : rawHost
    let defaultPort = scheme == "https" ? 443 : 80
    if let port = url.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
    return "\(scheme)://\(host)"
  }
}

// MARK: Touch ID in the list

extension PasswordsController: ListTouchPicking {
  /// A login, a one-time code, or a passkey of Dew's: rows a touch fills or signs in with. Not "Use a phone or security
  /// key", More Passwords, the import row, or Apple Passwords' passkeys (macOS asks for those itself). Only in a list
  /// the person opened (`Suggestion.byPerson`).
  public func touchRow(tabID: UUID) -> ListTouchRow? {
    guard isActive, let suggestion = suggestions[tabID], suggestion.visible, suggestion.byPerson,
          suggestion.selectedIndex >= 0 else { return nil }
    let index = suggestion.selectedIndex
    if let passkey = suggestion.passkeys[safe: index] { return passkey.inDew ? .passkey(passkey.credentialID) : nil }
    let login = index - suggestion.firstCredentialRow
    guard login >= 0, let credential = suggestion.credentials[safe: login] else { return nil }
    return suggestion.isCode ? .code(credential.id) : .login(credential.id)
  }

  public func touchArmableAt(tabID: UUID) -> Date? {
    suggestions[tabID].map { $0.shownAt.addingTimeInterval(touchDelay) }
  }

  public func touchFocus(tabID: UUID) -> Int { focusGeneration[tabID] ?? 0 }

  public func armTouch(tabID: UUID) -> ListTouchArm? {
    guard let row = touchRow(tabID: tabID), let suggestion = suggestions[tabID],
          now() >= suggestion.shownAt.addingTimeInterval(touchDelay) else { return nil }
    touchArmCount += 1
    let arm = ListTouchArm(tabID: tabID, token: suggestion.token, frameOrigin: suggestion.frameOrigin,
                           focus: focusGeneration[tabID] ?? 0, row: row, id: touchArmCount)
    touchArms[tabID] = arm
    return arm
  }

  public func touched(_ arm: ListTouchArm) -> Bool {
    // One check, on the main actor, before anything is read: the arm is the tab's own still, and its list, field, focus
    // and highlighted row are as they were when it armed.
    guard touchArms[arm.tabID] == arm else { return false }
    touchArms[arm.tabID] = nil
    guard let suggestion = suggestions[arm.tabID], suggestion.visible, suggestion.token == arm.token,
          suggestion.frameOrigin == arm.frameOrigin, (focusGeneration[arm.tabID] ?? 0) == arm.focus,
          touchRow(tabID: arm.tabID) == arm.row else { return false }
    return pick(tabID: arm.tabID, index: suggestion.selectedIndex, proof: TouchProof())
  }

  public func disarmTouch(tabID: UUID) { touchArms[tabID] = nil }

  /// The person focused this field (`Suggestion.byPerson`): their click or Tab just now, or the field they focused that
  /// way, again, with no click or Tab since.
  private func personFocused(tabID: UUID, token: String, frameOrigin: String, field: PasswordsPageMessage.Field, fieldId: Int?) -> Bool {
    let now = now(), last = lastPersonFocusInput(tabID)
    if let last, now.timeIntervalSince(last) <= focusInputWindow {
      personFields[tabID] = (token, frameOrigin, field, fieldId, now)
      return true
    }
    guard let person = personFields[tabID], person.token == token, person.frameOrigin == frameOrigin, person.field == field,
          person.fieldId == fieldId else { return false }
    // Any click or Tab since: the person moved on.
    return last.map { $0 <= person.at } ?? true
  }
}
