import CoreGraphics
import Foundation
import Observation

/// Engine-agnostic core of address and card autofill, built like `PasswordsController`: turns the script's messages
/// into per-tab state (the suggestions list under a focused address or card field, a pending "Save address?" or
/// "Save card?") and fills through `AutofillPageScript.dispatchScript`. A card row only asks the app to fill: it
/// authenticates (Touch ID / password) every time, then calls `fill(tabID:card:)`.
///
/// Rules (bodies are untrusted, `origin` / `isMainFrame` come from the engine), the passwords' own:
/// - nothing happens while `isActive` is off (cards and addresses stay Dew's whichever password manager fills logins);
/// - address suggestions / fills only for http(s) frames of the same site as the tab's main frame; a fill targets the
///   exact frame origin and token that reported the field and needs the person's own action: a click on a row, or ↓ then
///   ⏎ from their keyboard (`handleKey`, called by the app for real key presses only; the page's messages can't pick a
///   row). Nothing is highlighted when the list shows, and a row isn't taken in its first half second (`acceptDelay`,
///   Chromium's `kIgnoreEarlyClicksOnSuggestionsDuration`). The list opens only for a field the person just clicked or
///   tabbed to (`lastPersonFocusInput`, the app's own events), or again for the field they opened it for until they click
///   or tab elsewhere: a page focusing a field itself, or posting a focus, opens nothing;
/// - a fill is sent only the values the focused form section has fields for, to that frame's origin alone (`deliver`:
///   the engine runs it in those frames, never through another frame);
/// - cards only on a secure page (https), and a card fill follows Chromium's cross-frame rule (`isSafeToFill`): it
///   starts from a card field the user focused and reaches the card fields of other frames of the page only where
///   Chromium would fill them — each frame by its exact origin and token, with only the values it may have;
/// - a save is asked only while the store can save (an account owns the open data), for a postal address that isn't
///   saved already, and "Not now" isn't asked again in that tab.
@MainActor
@Observable
public final class AutofillController {
  public struct Suggestion: Equatable, Sendable {
    public var token: String
    public var frameOrigin: String
    public var isMainFrame: Bool
    public var pageHost: String
    public var kind: AutofillKind
    /// The focused field's type (`autocomplete` name).
    public var field: String
    /// Field rect in CSS px of its frame's viewport.
    public var rect: CGRect
    public var devicePixelRatio: Double
    /// Sub-frame position in the page (CSS px), from the top frame; `.zero` for the main frame.
    public var frameOffset: CGPoint?
    public var addresses: [SavedAddress]
    public var cards: [SavedCard] = []
    /// Highlighted row (entries, then "Manage addresses" / "Manage cards"); -1 none.
    public var selectedIndex: Int
    public var visible: Bool
    /// The field types of the focused field's form section (a fill is sent values for these only).
    public var formTypes: [String] = []
    /// When the list last appeared (rows aren't taken for `acceptDelay` after).
    public var shownAt: Date = .distantPast
    /// Last page-script list request sequence accepted for this suggestion (echoed in `list` replies).
    public var seq: Int? = nil
    /// Private page-script input identifier captured on focus (carried into fill payloads to bind the exact form/field).
    public var fieldId: Int? = nil

    public var entryCount: Int { kind == .card ? cards.count : addresses.count }
    public var rowCount: Int { entryCount + 1 }

    /// Field rect in the page's CSS px (frame offset applied); nil while a sub-frame's offset is unknown.
    public var pageRect: CGRect? {
      if isMainFrame { return rect }
      guard let frameOffset else { return nil }
      return rect.offsetBy(dx: frameOffset.x, dy: frameOffset.y)
    }
  }

  /// "Save address?" (new) or "Update address?" (`original` is the saved entry `address` replaces).
  public struct PendingSave: Equatable, Sendable {
    public var address: SavedAddress
    public var original: SavedAddress?
    /// What the page sent ("Not now" remembers it).
    public var submitted: SavedAddress
    public var isUpdate: Bool { original != nil }
  }

  /// "Save card?" (new) or "Update card?" (`original`: the saved card with that number; its id and nickname stay).
  public struct PendingCardSave: Equatable, Sendable {
    public var card: SavedCard
    public var secret: CardSecret
    public var original: SavedCard?
    public var isUpdate: Bool { original != nil }
  }

  /// The card field a card fill starts from, fixed when the card is picked (before Touch ID), together with the
  /// permitted primary types and eligible companion frames at selection.
  public struct FillTarget: Equatable, Sendable {
    public struct Companion: Equatable, Sendable {
      public var token: String
      public var origin: String
      public var types: [String]

      public init(token: String, origin: String, types: [String]) {
        self.token = token
        self.origin = origin
        self.types = types
      }
    }

    public var token: String
    public var frameOrigin: String
    public var pageOrigin: String
    /// Private page-script input identifier captured at selection (nil when the page omitted it).
    public var fieldId: Int?
    /// Primary frame's permitted destination types captured at selection (before Touch ID).
    public var primaryTypes: [String]?
    /// Eligible companion frames and their advertised types captured at selection (before Touch ID).
    public var companions: [Companion]?
    /// Controller active-state generation at selection; bumped whenever Dew is disabled.
    public var activeGeneration: Int?
    /// Per-tab focus generation at selection; bumped whenever focus moves to another field/frame or detaches.
    public var focusGeneration: Int?

    public init(token: String, frameOrigin: String, pageOrigin: String, fieldId: Int? = nil,
                primaryTypes: [String]? = nil, companions: [Companion]? = nil, activeGeneration: Int? = nil,
                focusGeneration: Int? = nil) {
      self.token = token
      self.frameOrigin = frameOrigin
      self.pageOrigin = pageOrigin
      self.fieldId = fieldId
      self.primaryTypes = primaryTypes
      self.companions = companions
      self.activeGeneration = activeGeneration
      self.focusGeneration = focusGeneration
    }
  }

  public enum RowAction: Equatable, Sendable {
    case fill(SavedAddress)
    /// The app authenticates, then calls `fill(tabID:card:target:)` with this target.
    case fillCard(SavedCard, FillTarget)
    case manage(AutofillKind)
  }

  /// The list keys, from the person's own key presses (the app calls `handleKey`).
  public enum Key: Sendable { case up, down, enter, escape }

  // MARK: State

  public private(set) var suggestions: [UUID: Suggestion] = [:]
  public private(set) var pendingSaves: [UUID: PendingSave] = [:]
  public private(set) var pendingCardSaves: [UUID: PendingCardSave] = [:]
  /// Monotonically incremented whenever Dew is disabled, invalidating any pending manual Touch ID card targets.
  @ObservationIgnored private var activeGeneration = 0
  /// Monotonically incremented per-tab focus generation, bumped whenever focus moves to another field/frame or detaches.
  @ObservationIgnored private var nextFocusGeneration = 0
  @ObservationIgnored private var focusGeneration: [UUID: Int] = [:]
  /// Bumped whenever saved entries change (views reload lists).
  public private(set) var revision = 0
  public var isActive: Bool {
    didSet {
      if !isActive {
        deactivateManualFills()
        dropPendingSaves()
      }
    }
  }

  @ObservationIgnored public let store: any AutofillStore
  @ObservationIgnored private var offsets: [UUID: [String: CGPoint]] = [:]
  @ObservationIgnored private var hideTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var cachedAddresses: [SavedAddress]?
  @ObservationIgnored private var cachedCards: [SavedCard]?
  /// Card numbers declined in a tab ("Not now").
  @ObservationIgnored private var declinedCards: [UUID: Set<String>] = [:]
  @ObservationIgnored private var failedReadAt: Date?
  /// Addresses the user declined to save in a tab ("Not now"), by contents: not offered again until the tab closes.
  @ObservationIgnored private var declined: [UUID: Set<[String]>] = [:]

  // MARK: Hooks (app)

  /// Run JS in the frames of a tab whose origin is the given one, and in no other frame (`BrowserHandle.runScript(_:inFramesWhere:)`).
  @ObservationIgnored public var deliver: (_ tabID: UUID, _ origin: String, _ script: String) -> Void = { _, _, _ in }
  /// Deliver an autofill payload privately to its exact registered frame via renderer IPC (never via URL-matched JS).
  @ObservationIgnored public var deliverToFrame: ((UUID, AutofillPageScript.DispatchPayload) -> Void)?
  /// Deliver an autofill payload privately to its exact registered frame and await renderer confirmation
  /// (`accepted`: target validity, `wrote`: at least one field matched and was written).
  @ObservationIgnored public var deliverToFrameConfirming: ((UUID, AutofillPageScript.DispatchPayload) async -> AutofillPageScript.DispatchResult)?
  /// Current main-frame URL of a tab.
  @ObservationIgnored public var mainFrameURL: (UUID) -> URL? = { _ in nil }
  /// A row was chosen (click / ⏎): the app fills (`fill(tabID:address:)`) or opens Settings.
  @ObservationIgnored public var onRowAction: (UUID, RowAction) -> Void = { _, _ in }
  /// A card a touch picked in the list (`touched`): the app fills with the touch's proof instead of asking again.
  @ObservationIgnored public var onTouchedRowAction: (UUID, RowAction, TouchProof) -> Void = { _, _, _ in }
  /// Each tab's armed Touch ID row (`armTouch`), and the last arm's number.
  @ObservationIgnored private var touchArms: [UUID: ListTouchArm] = [:]
  @ObservationIgnored private var touchArmCount = 0
  /// A save / update prompt is pending for a tab.
  @ObservationIgnored public var onPendingSave: (UUID, PendingSave) -> Void = { _, _ in }
  @ObservationIgnored public var onPendingCardSave: (UUID, PendingCardSave) -> Void = { _, _ in }
  /// Whether the password manager's list shows in the tab (an email field can be both): it goes first.
  @ObservationIgnored public var otherListVisible: (UUID) -> Bool = { _ in false }
  @ObservationIgnored public var blurDelay: Duration = .milliseconds(250)
  @ObservationIgnored public var now: () -> Date = Date.init
  @ObservationIgnored public var retryAfterFailedRead: TimeInterval = 60
  /// A row isn't taken until the list has shown this long (Chromium: 500 ms, `kIgnoreEarlyClicksOnSuggestionsDuration`).
  @ObservationIgnored public var acceptDelay: TimeInterval = 0.5
  /// Whether a list may open on the tab now: false while one of its page's cards is up (Dew's fill card, a passkey card,
  /// a site's question), which the person answers first; its field focused again under it (Dew back in front) opens
  /// nothing.
  @ObservationIgnored public var opensLists: (UUID) -> Bool = { _ in true }
  /// When the person last clicked the tab's page or pressed Tab in it: the app's own events (a page, `dew key` or `dew ui`
  /// can't make one); nil when they haven't.
  @ObservationIgnored public var lastPersonFocusInput: (UUID) -> Date? = { _ in nil }
  /// How soon after that click or Tab a field's focus may open the list (the input that focused it).
  @ObservationIgnored public var focusInputWindow: TimeInterval = 1
  /// Per tab, the field whose list the person opened, and when: it may show again (after typing, a scroll) until the
  /// person clicks or tabs anywhere again. Bound to `frameOrigin` so a spoofed reset from another frame cannot clear it.
  @ObservationIgnored private var opened: [UUID: (token: String, frameOrigin: String, field: String, at: Date)] = [:]
  /// Last field focus reported by the page script per tab (including non-empty or non-opening focuses), so moving focus
  /// to another payment form or field during Touch ID invalidates an in-flight card fill target.
  @ObservationIgnored private var lastFocusedField: [UUID: (token: String, frameOrigin: String, kind: AutofillKind, fieldId: Int?, seq: Int?)] = [:]
  /// E2E runs and dev copies, whose fixture pages are http on a loopback address: those count as secure for cards.
  @ObservationIgnored public var treatsLoopbackAsSecure = false

  /// A frame of a tab's page with card fields (from its `cardFrame` message).
  public struct CardFrame: Equatable, Sendable {
    public var token: String
    public var origin: String
    public var isMainFrame: Bool
    public var types: [String]
  }

  /// Per tab, the frames with card fields, by token.
  public private(set) var cardFrames: [UUID: [String: CardFrame]] = [:]

  public init(store: any AutofillStore, isActive: Bool = true) {
    self.store = store
    self.isActive = isActive
  }

  // MARK: Saved entries

  /// Every saved address, cached until `storeDidChange()`; a refused read lists nothing for `retryAfterFailedRead`.
  public func allAddresses() -> [SavedAddress] {
    if let cachedAddresses { return cachedAddresses }
    if let failedReadAt, now().timeIntervalSince(failedReadAt) < retryAfterFailedRead { return [] }
    do {
      let all = try store.addresses()
      cachedAddresses = all
      failedReadAt = nil
      return all
    } catch {
      failedReadAt = now()
      return []
    }
  }

  /// Every saved card (no numbers), cached until `storeDidChange()`.
  public func allCards() -> [SavedCard] {
    if let cachedCards { return cachedCards }
    if let failedReadAt, now().timeIntervalSince(failedReadAt) < retryAfterFailedRead { return [] }
    do {
      let all = try store.cards()
      cachedCards = all
      return all
    } catch {
      failedReadAt = now()
      return []
    }
  }

  public func storeDidChange() {
    cachedCards = nil
    cachedAddresses = nil
    failedReadAt = nil
    revision += 1
  }

  /// What the list shows for an entry in a field of `type`: its value there ("Jane Appleseed", "12 Main St"), or "".
  public static func value(of address: SavedAddress, for type: String) -> String {
    let a = address.trimmed
    let names = a.fullName.split(whereSeparator: \.isWhitespace).map(String.init)
    switch type {
    case "name": return a.fullName
    case "given-name": return names.count > 1 ? names.dropLast().joined(separator: " ") : a.fullName
    case "additional-name": return names.count > 2 ? names.dropFirst().dropLast().joined(separator: " ") : ""
    case "family-name": return names.count > 1 ? names.last ?? "" : ""
    case "organization": return a.company
    case "street-address", "address-line1", "street-name", "house-number": return a.streetLines.first ?? ""
    case "address-line2", "apartment": return a.streetLines.dropFirst().first ?? ""
    case "address-line3": return a.streetLines.dropFirst(2).joined(separator: " ")
    case "address-level1": return a.region
    case "address-level2": return a.city
    case "postal-code": return a.postcode
    case "country": return a.country
    case "tel", "tel-national", "tel-country-code", "tel-area-code", "tel-local", "tel-local-prefix", "tel-local-suffix": return a.phone
    case "email": return a.email
    default: return ""
    }
  }

  // MARK: Messages

  /// Handles a `didReceiveScriptMessage`; returns false for other message names.
  @discardableResult
  public func handle(name: String, body: String, origin: URL?, isMainFrame: Bool, tabID: UUID) -> Bool {
    guard name == AutofillPageScript.messageName else { return false }
    guard let message = AutofillPageMessage.decode(body), let origin, let frameHost = SiteMatching.host(of: origin),
          let frameOrigin = PasswordsController.originString(origin) else { return true }
    // Frame retirements (`reset`) always run, even while Dew's card and address fill is off (`isActive`), so departed
    // iframes do not leave stale card-frame or picker registrations behind when it's turned back on.
    if case let .reset(token) = message {
      handleReset(token: token, frameOrigin: frameOrigin, tabID: tabID)
      return true
    }
    guard isActive else { return true }
    switch message {
    case let .focus(token, kind, field, types, rect, dpr, empty, seq, fieldId):
      if let prev = suggestions[tabID], prev.token == token, let prevSeq = prev.seq, let seq, seq < prevSeq { return true }
      if let prevFocus = lastFocusedField[tabID], prevFocus.token == token, let prevSeq = prevFocus.seq, let seq, seq < prevSeq { return true }
      let sameFocused = lastFocusedField[tabID].map {
        $0.token == token && $0.frameOrigin == frameOrigin && $0.kind == kind && $0.fieldId == fieldId
      } ?? false
      if !sameFocused {
        bumpFocusGeneration(tabID)
      }
      lastFocusedField[tabID] = (token: token, frameOrigin: frameOrigin, kind: kind, fieldId: fieldId, seq: seq)
      let dismissPriorPicker = {
        if let prev = self.suggestions[tabID] {
          if prev.token == token && prev.frameOrigin == frameOrigin {
            self.hide(tabID: tabID, token: token, seq: seq)
          } else {
            self.hide(tabID: tabID)
          }
        }
      }
      guard empty, !otherListVisible(tabID) else {
        dismissPriorPicker()
        return true
      }
      guard let pageHost = SiteMatching.host(of: mainFrameURL(tabID)) else { return true }
      switch kind {
      case .address:
        guard SiteMatching.sameSite(pageHost, frameHost) else { return true }
      case .card:
        // Chromium offers cards only on a secure page; the card field may be in a payment provider's frame.
        guard isSecure(mainFrameURL(tabID)), isSecure(origin) else { return true }
      }
      // A list only for a field the person just clicked or tabbed to (Chrome: a click or typing in it), or the field they
      // opened it for, again. A page focusing a field by itself, or posting a focus, opens nothing.
      guard personOpens(tabID: tabID, token: token, frameOrigin: frameOrigin, field: field) else { return true }
      let addresses = kind == .address ? allAddresses().filter { !Self.value(of: $0, for: field).isEmpty } : []
      let cards = kind == .card ? allCards() : []
      guard !addresses.isEmpty || !cards.isEmpty, opensLists(tabID) else {
        dismissPriorPicker()
        return true
      }
      cancelHide(tabID)
      let previous = suggestions[tabID]
      let same = previous?.token == token && previous?.visible == true
      // Nothing highlighted at first (⏎ alone takes no row); the same field again keeps the person's highlight.
      suggestions[tabID] = Suggestion(
        token: token, frameOrigin: frameOrigin, isMainFrame: isMainFrame, pageHost: pageHost, kind: kind, field: field, rect: rect,
        devicePixelRatio: dpr, frameOffset: isMainFrame ? .zero : offsets[tabID]?[token], addresses: addresses, cards: cards,
        selectedIndex: same ? previous!.selectedIndex : -1, visible: true, formTypes: types,
        shownAt: same ? previous!.shownAt : now(), seq: seq, fieldId: fieldId)
      sendListState(tabID)

    case let .hide(token, seq):
      // Only the frame the list is for (a parent page learns a sub-frame's token from its offset messages).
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
        bumpFocusGeneration(tabID)
        if suggestionMatches {
          cancelHide(tabID)
          if suggestions[tabID]?.visible == true {
            suggestions[tabID]?.visible = false
            sendListState(tabID)
          }
          suggestions[tabID] = nil
        }
        if opened[tabID]?.token == token, opened[tabID]?.frameOrigin == frameOrigin {
          opened[tabID] = nil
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

    case .reset:
      break

    case let .cardFrame(token, types):
      var frames = cardFrames[tabID] ?? [:]
      if types.isEmpty {
        if frames[token]?.origin == frameOrigin { frames[token] = nil }
      } else if frames[token]?.origin == frameOrigin || (frames[token] == nil && frames.count < 16) {
        frames[token] = CardFrame(token: token, origin: frameOrigin, isMainFrame: isMainFrame, types: types)
      }
      cardFrames[tabID] = frames.isEmpty ? nil : frames

    case let .offset(token, x, y):
      guard isMainFrame else { return true }
      var tabOffsets = offsets[tabID] ?? [:]
      tabOffsets[token] = CGPoint(x: x, y: y)
      if tabOffsets.count > 32 { tabOffsets = [token: CGPoint(x: x, y: y)] }
      offsets[tabID] = tabOffsets
      if var suggestion = suggestions[tabID], suggestion.token == token, !suggestion.isMainFrame {
        suggestion.frameOffset = CGPoint(x: x, y: y)
        suggestions[tabID] = suggestion
      }

    case let .submitAddress(_, submitted):
      guard store.canSave, submitted.isPostalAddress else { return true }
      let key = SavedAddress.contentKey(submitted)
      guard declined[tabID]?.contains(key) != true else { return true }
      let saved = allAddresses()
      if saved.contains(where: { $0.sameContents(as: submitted) }) { return true }
      let pending: PendingSave
      if let original = saved.first(where: { $0.isSamePlace(as: submitted) }) {
        let merged = original.merging(submitted)
        if merged.sameContents(as: original) { return true }
        pending = PendingSave(address: merged, original: original, submitted: submitted)
      } else {
        pending = PendingSave(address: submitted, original: nil, submitted: submitted)
      }
      if pendingSaves[tabID] == pending { return true }
      pendingSaves[tabID] = pending
      onPendingSave(tabID, pending)

    case let .submitCard(_, submitted, secret):
      guard store.canSave, declinedCards[tabID]?.contains(secret.number) != true else { return true }
      // The saved card with this number, if any (its number is compared here, never shown).
      let original = allCards().first { card in
        card.lastFour == submitted.lastFour && card.brand == submitted.brand && (try? store.cardSecret(id: card.id))?.number == secret.number
      }
      var card = submitted
      if let original {
        let savedName = (try? store.cardSecret(id: original.id))?.nameOnCard ?? ""
        let sameExpiry = submitted.expMonth == 0 || (submitted.expMonth == original.expMonth && submitted.expYear == original.expYear)
        if sameExpiry && (secret.nameOnCard.isEmpty || secret.nameOnCard == savedName) { return true }
        card.id = original.id
        card.nickname = original.nickname
        if submitted.expMonth == 0 { card.expMonth = original.expMonth; card.expYear = original.expYear }
      }
      var keptSecret = secret
      if let original, secret.nameOnCard.isEmpty { keptSecret.nameOnCard = (try? store.cardSecret(id: original.id))?.nameOnCard ?? "" }
      let pending = PendingCardSave(card: card, secret: keptSecret, original: original)
      if pendingCardSaves[tabID] == pending { return true }
      pendingCardSaves[tabID] = pending
      onPendingCardSave(tabID, pending)
    }
    return true
  }

  // MARK: Suggestions

  private func handleReset(token: String, frameOrigin: String, tabID: UUID) {
    var matchedOwner = false
    var retiredSelected = false
    if suggestions[tabID]?.token == token, suggestions[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      retiredSelected = true
      cancelHide(tabID)
      suggestions[tabID] = nil
    }
    if var frames = cardFrames[tabID], frames[token]?.origin == frameOrigin {
      matchedOwner = true
      frames[token] = nil
      cardFrames[tabID] = frames.isEmpty ? nil : frames
    }
    if opened[tabID]?.token == token, opened[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      opened[tabID] = nil
    }
    if lastFocusedField[tabID]?.token == token, lastFocusedField[tabID]?.frameOrigin == frameOrigin {
      matchedOwner = true
      retiredSelected = true
      lastFocusedField[tabID] = nil
    }
    if retiredSelected {
      bumpFocusGeneration(tabID)
    }
    if matchedOwner, var tabOffsets = offsets[tabID] {
      tabOffsets[token] = nil
      offsets[tabID] = tabOffsets.isEmpty ? nil : tabOffsets
    }
  }

  private func personOpens(tabID: UUID, token: String, frameOrigin: String, field: String) -> Bool {
    let now = now(), last = lastPersonFocusInput(tabID)
    if let last, now.timeIntervalSince(last) <= focusInputWindow {
      opened[tabID] = (token, frameOrigin, field, now)
      return true
    }
    guard let open = opened[tabID], open.token == token, open.frameOrigin == frameOrigin, open.field == field else { return false }
    // Any click or Tab since: the person moved on.
    return last.map { $0 <= open.at } ?? true
  }

  /// A key the person pressed while the tab's page has the keyboard; true when the list took it (the page doesn't get
  /// it). The app calls this for real key presses only: never for keys a page script or an agent sends.
  @discardableResult
  public func handleKey(tabID: UUID, key: Key) -> Bool {
    guard var suggestion = suggestions[tabID], suggestion.visible else { return false }
    switch key {
    case .up: suggestion.selectedIndex = max(-1, suggestion.selectedIndex - 1)
    case .down: suggestion.selectedIndex = (suggestion.selectedIndex + 1) % suggestion.rowCount
    case .escape:
      hide(tabID: tabID)
      opened[tabID] = nil
      return true
    case .enter:
      // Nothing highlighted: the page's own Enter (a form submit).
      guard suggestion.selectedIndex >= 0 else { return false }
      selectRow(tabID: tabID, index: suggestion.selectedIndex)
      return true
    }
    suggestions[tabID] = suggestion
    sendListState(tabID)
    return true
  }

  /// Click on a row, or ⏎ on the highlighted one (the person's own: `handleKey`). Ignored in the list's first
  /// `acceptDelay`.
  public func selectRow(tabID: UUID, index: Int) { _ = pick(tabID: tabID, index: index, proof: nil) }

  /// A pick: the person's click or ⏎ (`proof` nil: the app asks before it fills a card), or a touch on the armed card
  /// (`touched`).
  /// True when a row was taken.
  private func pick(tabID: UUID, index: Int, proof: TouchProof?) -> Bool {
    guard let suggestion = suggestions[tabID], suggestion.visible, now().timeIntervalSince(suggestion.shownAt) >= acceptDelay else { return false }
    let action: RowAction
    if let card = suggestion.cards[safe: index] {
      guard isActive, let pageURL = mainFrameURL(tabID), let pageOrigin = PasswordsController.originString(pageURL), isSecure(pageURL) else {
        hide(tabID: tabID, token: suggestion.token)
        return false
      }
      action = .fillCard(card, makeCardFillTarget(tabID: tabID, suggestion: suggestion, pageOrigin: pageOrigin))
    } else if let address = suggestion.addresses[safe: index] {
      action = .fill(address)
    } else if index == suggestion.entryCount {
      action = .manage(suggestion.kind)
    } else {
      return false
    }
    hide(tabID: tabID, token: suggestion.token)
    if let proof { onTouchedRowAction(tabID, action, proof) } else { onRowAction(tabID, action) }
    return true
  }

  public func highlight(tabID: UUID, index: Int) {
    guard var suggestion = suggestions[tabID], suggestion.selectedIndex != index else { return }
    suggestion.selectedIndex = index
    suggestions[tabID] = suggestion
    sendListState(tabID)
  }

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

  private func dispatchPayload(_ tabID: UUID, _ payload: AutofillPageScript.DispatchPayload) {
    if let deliverToFrame {
      deliverToFrame(tabID, payload)
    } else {
      deliver(tabID, payload.targetOrigin, AutofillPageScript.dispatchScript(payload))
    }
  }

  private func sendListState(_ tabID: UUID) {
    guard let suggestion = suggestions[tabID] else { return }
    let payload = AutofillPageScript.DispatchPayload.list(origin: suggestion.frameOrigin, token: suggestion.token,
                                                          showing: suggestion.visible, seq: suggestion.seq)
    dispatchPayload(tabID, payload)
  }

  // MARK: Fill

  public enum FillError: Error, Equatable, Sendable { case noField, notSameSite, missingCard, noMatchingValues, partialFill }

  private func bumpFocusGeneration(_ tabID: UUID) {
    nextFocusGeneration += 1
    focusGeneration[tabID] = nextFocusGeneration
  }

  private func deactivateManualFills() {
    activeGeneration += 1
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
    focusGeneration.removeAll()
    opened.removeAll()
  }

  private func makeCardFillTarget(tabID: UUID, suggestion: Suggestion, pageOrigin: String) -> FillTarget {
    let companions = (cardFrames[tabID] ?? [:]).values
      .sorted(by: { $0.token < $1.token })
      .filter { $0.token != suggestion.token && isSecure(URL(string: $0.origin)) }
      .map { FillTarget.Companion(token: $0.token, origin: $0.origin, types: $0.types) }
    return FillTarget(token: suggestion.token, frameOrigin: suggestion.frameOrigin, pageOrigin: pageOrigin,
                      fieldId: suggestion.fieldId, primaryTypes: suggestion.formTypes, companions: companions,
                      activeGeneration: activeGeneration, focusGeneration: focusGeneration[tabID] ?? 0)
  }

  /// Fills `address` into the form of the field the tab last reported: only the values its form section has fields for.
  public func fill(tabID: UUID, address: SavedAddress) throws {
    guard isActive else { throw FillError.noField }
    guard let suggestion = suggestions[tabID], suggestion.kind == .address else { throw FillError.noField }
    try dispatchFill(tabID: tabID, kind: .address, values: Self.values(AutofillValues.values(for: address), for: suggestion.formTypes),
                     allowedTypes: suggestion.formTypes)
  }

  /// The card field a card fill would start from now (the cards modal's "Fill"), to fix before authenticating.
  public func cardFillTarget(tabID: UUID) -> FillTarget? {
    guard isActive else { return nil }
    guard let suggestion = suggestions[tabID], suggestion.kind == .card,
          let pageURL = mainFrameURL(tabID), let pageOrigin = PasswordsController.originString(pageURL), isSecure(pageURL) else { return nil }
    if let focused = lastFocusedField[tabID],
       focused.token != suggestion.token || focused.frameOrigin != suggestion.frameOrigin || focused.kind != .card ||
       (suggestion.fieldId != nil && focused.fieldId != suggestion.fieldId) {
      return nil
    }
    return makeCardFillTarget(tabID: tabID, suggestion: suggestion, pageOrigin: pageOrigin)
  }

  private func validatedCardTarget(tabID: UUID, target: FillTarget) throws -> (suggestion: Suggestion, mainOrigin: String) {
    guard isActive else { throw FillError.noField }
    if let gen = target.activeGeneration, gen != activeGeneration { throw FillError.noField }
    if let expectedFocusGen = target.focusGeneration, (focusGeneration[tabID] ?? 0) != expectedFocusGen {
      throw FillError.noField
    }
    guard let suggestion = suggestions[tabID], suggestion.kind == .card, suggestion.token == target.token,
          suggestion.frameOrigin == target.frameOrigin,
          target.fieldId == nil || suggestion.fieldId == target.fieldId else { throw FillError.noField }
    if let focused = lastFocusedField[tabID],
       focused.token != target.token || focused.frameOrigin != target.frameOrigin || focused.kind != .card ||
       (target.fieldId != nil && focused.fieldId != target.fieldId) {
      throw FillError.noField
    }
    guard let pageURL = mainFrameURL(tabID), let mainOrigin = PasswordsController.originString(pageURL), isSecure(pageURL),
          mainOrigin == target.pageOrigin,
          isSecure(URL(string: suggestion.frameOrigin)) else { throw FillError.notSameSite }
    return (suggestion, mainOrigin)
  }

  private func permittedPrimaryTypes(suggestion: Suggestion, target: FillTarget, mainOrigin: String) -> [String] {
    let intersected: [String]
    if let snap = target.primaryTypes {
      let allowedSet = Set(snap)
      intersected = suggestion.formTypes.filter { allowedSet.contains($0) }
    } else {
      intersected = suggestion.formTypes
    }
    return intersected.filter {
      Self.isSafeToFill(type: $0, fieldOrigin: suggestion.frameOrigin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
    }
  }

  private func preWaitCompanions(tabID: UUID, suggestion: Suggestion, target: FillTarget) -> [String: (origin: String, types: Set<String>)] {
    let live = (cardFrames[tabID] ?? [:]).values
      .sorted(by: { $0.token < $1.token })
      .filter { $0.token != suggestion.token && isSecure(URL(string: $0.origin)) }
    if let preAuth = target.companions {
      let preAuthByToken = Dictionary(uniqueKeysWithValues: preAuth.map { ($0.token, ($0.origin, Set($0.types))) })
      var out: [String: (origin: String, types: Set<String>)] = [:]
      for frame in live {
        guard let snap = preAuthByToken[frame.token], snap.0 == frame.origin else { continue }
        let shared = Set(frame.types).intersection(snap.1)
        if !shared.isEmpty { out[frame.token] = (frame.origin, shared) }
      }
      return out
    }
    return Dictionary(uniqueKeysWithValues: live.map { ($0.token, ($0.origin, Set($0.types))) })
  }

  /// Fills `card` (its number read from the store now), starting from `target` — the card field the person picked it
  /// in, before Touch ID — into every frame of the page Chromium's cross-frame rule allows (`isSafeToFill`): each frame
  /// by its exact origin and token, sent only the values it may have and has fields for. Refused when the tab's card
  /// field is no longer `target` (another form or frame took the focus meanwhile, or the page changed). Call only after
  /// the app authenticated the user.
  public func fill(tabID: UUID, card: SavedCard, target: FillTarget) throws {
    let (suggestion, mainOrigin) = try validatedCardTarget(tabID: tabID, target: target)
    guard let secret = try? store.cardSecret(id: card.id) else { throw FillError.missingCard }
    let values = AutofillValues.values(for: card, secret: secret)
    let primaryTypes = permittedPrimaryTypes(suggestion: suggestion, target: target, mainOrigin: mainOrigin)
    let primaryAllowed = Self.values(values, for: primaryTypes).filter {
      Self.isSafeToFill(type: $0.key, fieldOrigin: suggestion.frameOrigin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
    }
    var dispatchedAny = false
    if !primaryAllowed.isEmpty {
      dispatchedAny = true
      dispatchPayload(tabID, .fill(origin: suggestion.frameOrigin, pageOrigin: mainOrigin, token: suggestion.token,
                                   kind: .card, values: primaryAllowed, expectedFieldId: target.fieldId ?? suggestion.fieldId,
                                   companion: false, allowedTypes: primaryTypes))
    }
    let snapshotCompanions = preWaitCompanions(tabID: tabID, suggestion: suggestion, target: target)
    for frame in (cardFrames[tabID] ?? [:]).values.sorted(by: { $0.token < $1.token })
    where frame.token != suggestion.token && isSecure(URL(string: frame.origin)) {
      guard let snap = snapshotCompanions[frame.token], snap.origin == frame.origin else { continue }
      let sharedTypes = frame.types.filter {
        snap.types.contains($0) && Self.isSafeToFill(type: $0, fieldOrigin: frame.origin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
      }
      guard !sharedTypes.isEmpty else { continue }
      let allowed = Self.values(values, for: sharedTypes).filter {
        Self.isSafeToFill(type: $0.key, fieldOrigin: frame.origin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
      }
      guard !allowed.isEmpty else { continue }
      dispatchedAny = true
      dispatchPayload(tabID, .fill(origin: frame.origin, pageOrigin: mainOrigin, token: frame.token,
                                   kind: .card, values: allowed, expectedFieldId: nil, companion: true,
                                   allowedTypes: sharedTypes))
    }
    guard dispatchedAny else { throw FillError.noMatchingValues }
  }

  /// Same as `fill(tabID:card:target:)`, awaiting confirmation from the selected triggering renderer BEFORE dispatching
  /// any companion frames so a vanished, moved, or reclassified triggering field can never release card data to siblings.
  public func fillAndConfirm(tabID: UUID, card: SavedCard, target: FillTarget) async throws {
    guard let deliverToFrameConfirming else {
      try fill(tabID: tabID, card: card, target: target)
      return
    }
    let (suggestion, mainOrigin) = try validatedCardTarget(tabID: tabID, target: target)
    guard let primaryFieldId = target.fieldId ?? suggestion.fieldId, primaryFieldId >= 1 else {
      throw FillError.noField
    }
    guard let secret = try? store.cardSecret(id: card.id) else { throw FillError.missingCard }
    let values = AutofillValues.values(for: card, secret: secret)
    let primaryTypes = permittedPrimaryTypes(suggestion: suggestion, target: target, mainOrigin: mainOrigin)
    let primaryAllowed = Self.values(values, for: primaryTypes).filter {
      Self.isSafeToFill(type: $0.key, fieldOrigin: suggestion.frameOrigin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
    }
    let snapshotCompanions = preWaitCompanions(tabID: tabID, suggestion: suggestion, target: target)
    let hasCompanionData = snapshotCompanions.values.contains { snap in
      let sharedTypes = Array(snap.types).filter {
        Self.isSafeToFill(type: $0, fieldOrigin: snap.origin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
      }
      guard !sharedTypes.isEmpty else { return false }
      let allowed = Self.values(values, for: sharedTypes).filter {
        Self.isSafeToFill(type: $0.key, fieldOrigin: snap.origin, mainOrigin: mainOrigin, triggeredOrigin: suggestion.frameOrigin)
      }
      return !allowed.isEmpty
    }
    guard !primaryAllowed.isEmpty || hasCompanionData else { throw FillError.noMatchingValues }
    // When primaryAllowed is empty but an eligible companion has data, retain a validation-only primary dispatch so
    // the triggering field is verified before releasing card data to companion frames.
    let primaryPayload = AutofillPageScript.DispatchPayload.fill(
      origin: suggestion.frameOrigin, pageOrigin: mainOrigin, token: suggestion.token,
      kind: .card, values: primaryAllowed, expectedFieldId: primaryFieldId, companion: false,
      allowedTypes: primaryTypes
    )
    let primaryResult = await deliverToFrameConfirming(tabID, primaryPayload)
    guard primaryResult.accepted else {
      throw (primaryResult.wrote || (primaryResult.unanswered && !primaryAllowed.isEmpty)) ? FillError.partialFill : FillError.noField
    }
    var wroteAny = primaryResult.wrote
    var partialAbort = false
    if hasCompanionData {
      // Reload each companion frame fresh by token immediately before dispatching it so frames withdrawn or narrowed
      // while awaiting an earlier frame never receive stale payloads.
      let candidateTokens = snapshotCompanions.keys.sorted()
      for compToken in candidateTokens {
        let liveSuggestion: Suggestion
        let liveMainOrigin: String
        do {
          (liveSuggestion, liveMainOrigin) = try validatedCardTarget(tabID: tabID, target: target)
        } catch {
          throw wroteAny ? FillError.partialFill : error
        }
        guard compToken != liveSuggestion.token,
              let frame = cardFrames[tabID]?[compToken],
              isSecure(URL(string: frame.origin)),
              let snap = snapshotCompanions[compToken], snap.origin == frame.origin else { continue }
        let sharedTypes = frame.types.filter {
          snap.types.contains($0) && Self.isSafeToFill(type: $0, fieldOrigin: frame.origin, mainOrigin: liveMainOrigin, triggeredOrigin: liveSuggestion.frameOrigin)
        }
        guard !sharedTypes.isEmpty else { continue }
        let allowed = Self.values(values, for: sharedTypes).filter {
          Self.isSafeToFill(type: $0.key, fieldOrigin: frame.origin, mainOrigin: liveMainOrigin, triggeredOrigin: liveSuggestion.frameOrigin)
        }
        guard !allowed.isEmpty else { continue }
        let companionPayload = AutofillPageScript.DispatchPayload.fill(
          origin: frame.origin, pageOrigin: liveMainOrigin, token: frame.token,
          kind: .card, values: allowed, expectedFieldId: nil, companion: true,
          allowedTypes: sharedTypes
        )
        let companionResult = await deliverToFrameConfirming(tabID, companionPayload)
        if companionResult.wrote { wroteAny = true }
        if !companionResult.accepted && (companionResult.wrote || (companionResult.unanswered && !allowed.isEmpty)) {
          partialAbort = true
          break
        }
      }
    }
    if partialAbort { throw FillError.partialFill }
    guard wroteAny else { throw FillError.noMatchingValues }
  }

  /// The values a form with fields of `types` takes: those types', and what the script derives them from (names from
  /// `name` / `cc-name`, street lines from `street-address`, phone parts from `tel-national`, an expiry from its month and
  /// year). Nothing for a type the form doesn't have.
  public static func values(_ values: [String: [String]], for types: [String]) -> [String: [String]] {
    func wordCount(_ key: String) -> Int {
      values[key]?.first?.split(whereSeparator: \.isWhitespace).count ?? 0
    }
    var keys = Set<String>()
    for type in types {
      keys.insert(type)
      switch type {
      case "given-name":
        keys.insert("name")
      case "family-name":
        if wordCount("name") >= 2 { keys.insert("name") }
      case "additional-name":
        if wordCount("name") >= 3 { keys.insert("name") }
      case "address-line1", "address-line2", "address-line3", "apartment", "house-number", "street-name":
        keys.insert("street-address")
      case "tel-area-code", "tel-local", "tel-local-prefix", "tel-local-suffix":
        keys.insert("tel-national")
      case "cc-given-name":
        keys.insert("cc-name")
      case "cc-family-name":
        if wordCount("cc-name") >= 2 { keys.insert("cc-name") }
      case "cc-exp":
        if values["cc-exp"] != nil || (values["cc-exp-month"] != nil && values["cc-exp-year"] != nil) {
          keys.formUnion(["cc-exp-month", "cc-exp-year"])
        }
      default: break
      }
    }
    return values.filter { keys.contains($0.key) }
  }

  /// Card values Chromium lets a fill reach a frame that isn't the triggering one: the card's type, name and expiry
  /// (`AutofillDriverRouter::IsSafeToFill`'s non-sensitive types); never its number (and the security code, which Dew
  /// doesn't keep).
  public static let nonSensitiveCardTypes: Set<String> = ["cc-type", "cc-name", "cc-given-name", "cc-family-name", "cc-exp", "cc-exp-month",
                                                          "cc-exp-year"]

  /// Chromium 154's iframe rule for a fill (`AutofillDriverRouter::IsSafeToFill`, autofill_driver_router.cc), for a value
  /// of `type` into a frame of `fieldOrigin`, in a fill started in a field of `triggeredOrigin`, on a page of
  /// `mainOrigin`: the triggered origin gets every value, the main origin the non-sensitive ones (name, expiry, brand).
  /// Its "autofill" policy clauses reduce to that: the feature is on exactly in main-origin frames in 154 (a test-only
  /// runtime flag, so `allow="autofill"` gives an iframe nothing).
  public static func isSafeToFill(type: String, fieldOrigin: String, mainOrigin: String, triggeredOrigin: String) -> Bool {
    fieldOrigin == triggeredOrigin || (fieldOrigin == mainOrigin && nonSensitiveCardTypes.contains(type))
  }

  /// Chromium's test for cards (`ChromeAutofillClient::IsContextSecure`: the page's URL is cryptographic, https), plus
  /// genuine loopback http while `treatsLoopbackAsSecure` (E2E fixtures, dev copies).
  func isSecure(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased() else { return false }
    if scheme == "https" { return true }
    guard treatsLoopbackAsSecure, scheme == "http", let host = url.host else { return false }
    return PasswordsController.isLoopbackHost(host)
  }

  /// Whether a frame URL is of `origin` (the frames `deliver` runs a script in).
  public static func frame(_ url: URL, isOf origin: String) -> Bool { PasswordsController.originString(url) == origin }

  private func dispatchFill(tabID: UUID, kind: AutofillKind, values: [String: [String]], allowedTypes: [String]? = nil) throws {
    guard isActive else { throw FillError.noField }
    guard let suggestion = suggestions[tabID], suggestion.kind == kind else { throw FillError.noField }
    guard let pageURL = mainFrameURL(tabID), let pageOrigin = PasswordsController.originString(pageURL), let pageHost = SiteMatching.host(of: pageURL),
          let frameHost = SiteMatching.host(of: URL(string: suggestion.frameOrigin)), SiteMatching.sameSite(pageHost, frameHost) else {
      throw FillError.notSameSite
    }
    guard !values.isEmpty else { throw FillError.noField }
    dispatchPayload(tabID, .fill(origin: suggestion.frameOrigin, pageOrigin: pageOrigin,
                                 token: suggestion.token, kind: kind, values: values,
                                 expectedFieldId: suggestion.fieldId, companion: false,
                                 allowedTypes: allowedTypes))
  }

  // MARK: Save prompt

  /// "Save" / "Update" in the prompt.
  public func confirmSave(tabID: UUID) throws {
    guard let pending = pendingSaves[tabID] else { return }
    // Answered even when the store refuses (a toast says so): the prompt closing then isn't taken for Esc, which would
    // drop the tab's card prompt too. Not declined: sent again, it asks again.
    pendingSaves[tabID] = nil
    try store.saveAddress(pending.address)
    storeDidChange()
  }

  /// "Not now": forget the prompt and don't offer this address again in the tab.
  public func dismissSave(tabID: UUID) {
    if let pending = pendingSaves[tabID] {
      declined[tabID, default: []].insert(SavedAddress.contentKey(pending.submitted))
    }
    pendingSaves[tabID] = nil
  }

  /// "Save card" / "Update card" in the prompt (the nickname may have been typed there).
  public func confirmCardSave(tabID: UUID, nickname: String? = nil) throws {
    guard var pending = pendingCardSaves[tabID] else { return }
    // Answered even when the Keychain refuses (a toast says so), as for addresses.
    pendingCardSaves[tabID] = nil
    if let nickname { pending.card.nickname = nickname }
    try store.saveCard(pending.card, secret: pending.secret)
    storeDidChange()
  }

  public func dismissCardSave(tabID: UUID) {
    if let pending = pendingCardSaves[tabID] { declinedCards[tabID, default: []].insert(pending.secret.number) }
    pendingCardSaves[tabID] = nil
  }

  /// Turned off (`isActive`): the saves waiting for an answer go unanswered, not declined (on again, the next submit
  /// asks).
  public func dropPendingSaves() {
    pendingSaves.removeAll()
    pendingCardSaves.removeAll()
  }

  /// "Save card?" or "Save address?" closed without an answer (Esc, a click outside): "Not now" for both the tab's card
  /// and its address, so answering a later prompt in the tab doesn't bring back one the
  /// person closed. False when that prompt's save was already answered (its buttons clear it before the prompt closes).
  @discardableResult
  public func savePromptClosed(tabID: UUID, card: Bool) -> Bool {
    guard card ? pendingCardSaves[tabID] != nil : pendingSaves[tabID] != nil else { return false }
    dismissCardSave(tabID: tabID)
    dismissSave(tabID: tabID)
    return true
  }

  // MARK: Tab lifecycle

  /// Main-frame navigation committed: fields and suggestions belong to the old document (pending saves stay).
  public func tabDidNavigate(_ tabID: UUID) {
    cancelHide(tabID)
    suggestions[tabID] = nil
    touchArms[tabID] = nil
    cardFrames[tabID] = nil
    opened[tabID] = nil
    lastFocusedField[tabID] = nil
    bumpFocusGeneration(tabID)
    offsets[tabID] = nil
  }

  public func tabDidClose(_ tabID: UUID) {
    tabDidNavigate(tabID)
    focusGeneration[tabID] = nil
    pendingSaves[tabID] = nil
    declined[tabID] = nil
    pendingCardSaves[tabID] = nil
    declinedCards[tabID] = nil
  }
}

// MARK: Touch ID in the list

extension AutofillController: ListTouchPicking {
  /// A card: a touch fills it. Addresses ask nothing, and Manage opens Settings, so a touch picks neither.
  public func touchRow(tabID: UUID) -> ListTouchRow? {
    guard isActive, let suggestion = suggestions[tabID], suggestion.visible, suggestion.kind == .card,
          let card = suggestion.cards[safe: suggestion.selectedIndex] else { return nil }
    return .card(card.id)
  }

  public func touchArmableAt(tabID: UUID) -> Date? {
    suggestions[tabID].map { $0.shownAt.addingTimeInterval(acceptDelay) }
  }

  public func touchFocus(tabID: UUID) -> Int { focusGeneration[tabID] ?? 0 }

  public func armTouch(tabID: UUID) -> ListTouchArm? {
    guard let row = touchRow(tabID: tabID), let suggestion = suggestions[tabID],
          now().timeIntervalSince(suggestion.shownAt) >= acceptDelay else { return nil }
    touchArmCount += 1
    let arm = ListTouchArm(tabID: tabID, token: suggestion.token, frameOrigin: suggestion.frameOrigin,
                           focus: focusGeneration[tabID] ?? 0, row: row, id: touchArmCount)
    touchArms[tabID] = arm
    return arm
  }

  public func touched(_ arm: ListTouchArm) -> Bool {
    // One check, on the main actor, before the card is read: the arm is the tab's own still, and its list, field, focus
    // and highlighted card are as they were when it armed.
    guard touchArms[arm.tabID] == arm else { return false }
    touchArms[arm.tabID] = nil
    guard let suggestion = suggestions[arm.tabID], suggestion.visible, suggestion.token == arm.token,
          suggestion.frameOrigin == arm.frameOrigin, (focusGeneration[arm.tabID] ?? 0) == arm.focus,
          touchRow(tabID: arm.tabID) == arm.row else { return false }
    return pick(tabID: arm.tabID, index: suggestion.selectedIndex, proof: TouchProof())
  }

  public func disarmTouch(tabID: UUID) { touchArms[tabID] = nil }
}
