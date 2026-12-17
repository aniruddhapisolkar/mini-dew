import AppKit
import DewCore
import UserNotifications

// Approving another device for the account's key: what the cards (`KeyRequestCards.swift`) and the recovery code page
// share.

/// Approving another device for the account's key.
extension AppState {
  /// The request the Needs you card shows on this Mac: another device asking, while this Mac has the key.
  /// One that still needs answering first: an "… is showing the numbers" card never hides another device's request.
  var keyRequestShown: LiveKeyRequests.Approval? { services.needsYou.keyRequestShown }

  /// This Mac asking for the key: its Needs you card while it waits (the page says more).
  var keyAskShown: LiveKeyRequests.Ask? {
    guard let live = liveSync, live.isActive, live.needsHistoryKey else { return nil }
    let ask = live.keyRequests.ask
    return ask == .none ? nil : ask
  }

  /// Show numbers: the person's alone, as Allow is (every exchange needs a person: a server can't collect this Mac's keys
  /// to work through the digits).
  func showKeyRequestNumbers(_ id: String) {
    if AgentInput.isActive {
      AgentInput.refused = "Only you can answer another device that wants to sync your encrypted data."
      return
    }
    guard let live = liveSync else { return }
    Task { await live.showKeyRequestNumbers(id) }
  }

  /// Allow: the person's alone. Another agent's click, key or `dew ui` on it is refused, as Set Up's Apply is (and `dew ui`
  /// takes no input at all while the card shows: `DewCommands.requireNoKeyRequest`).
  func allowKeyRequest(_ id: String) {
    if AgentInput.isActive {
      AgentInput.refused = "Only you can let another device sync your encrypted data."
      return
    }
    guard let live = liveSync else { return }
    Task { await live.allowKeyRequest(id) }
  }

  func refuseKeyRequest(_ id: String) {
    guard let live = liveSync else { return }
    Task { await live.refuseKeyRequest(id) }
  }

  func askAgainForKey() {
    guard let live = liveSync else { return }
    Task { await live.askAgainForKey() }
  }
}

/// The words of the Needs you card on a Mac with the key (`NeedsYouKeyAnswers`).
enum KeyRequestCardText {
  static func title(_ approval: LiveKeyRequests.Approval) -> String {
    switch approval.stage {
    case .asking, .elsewhere, .tooMany: "\(approval.name) wants to sync your encrypted data"
    case .checking, .digits: "Let \(approval.name) sync your encrypted data?"
    }
  }

  /// The card's line under the title, by stage (the digits drawn on their own line: `NeedsYouKeyAnswers`).
  static func line(_ approval: LiveKeyRequests.Approval) -> String {
    switch approval.stage {
    case .asking: ""
    case .checking: checking
    case .digits(let digits): "\(shouldShow) \(SyncJoin.display(digits))"
    case .elsewhere(let on): elsewhere(on)
    case .tooMany: tooMany
    }
  }

  static let checking = "Checking…"
  static let shouldShow = "It should show"
  static func elsewhere(_ on: String) -> String { "\(on) is showing the numbers. Finish there." }
  static let tooMany = "Too many requests this hour. Try again later."
  static let dontAllow = "Don't allow"
  static let showNumbers = "Show numbers"
  static let allow = "Allow"
  static let dismiss = "Dismiss"
}

/// The words for this Mac's request, in the card and on the page.
enum KeyAskText {
  static let title = "Sync your encrypted data on this Mac"
  static let otherWays = "Other ways"
  /// The page's line while it waits (with the small spinner).
  static let waitingForMac = "Waiting for your other Mac…"
  /// The digits' place before a Mac answers.
  static let noDigits = "· · ·  · · ·"
  static func line(_ ask: LiveKeyRequests.Ask) -> String {
    switch ask {
    case .none: return ""
    case .waiting(nil): return "On your other Mac, open Dew and press Show numbers."
    case .notAsked: return "Ask one of your other Macs to let this one in."
    case .waiting: return "Press Allow on your other Mac. Check it shows:"
    case .refused: return "Your other Mac didn't allow this one."
    case .unanswered: return "Nobody answered."
    case .limited: return "Too many tries. Try again later, or use your recovery code."
    case .failed: return "That didn't work. Ask again."
    }
  }

  /// The page's line (`RecoveryCodePage`, where it leads while this Mac waits): where to look on the other Mac before it
  /// answers, and what to check once the digits show. Otherwise the card's.
  static func pageLine(_ ask: LiveKeyRequests.Ask) -> String {
    switch ask {
    case .none, .waiting(nil): return "\(line(.waiting(digits: nil))) It's on the card at the top right."
    case .waiting: return "Check your other Mac shows the same numbers, then press Allow there."
    default: return line(ask)
    }
  }

  /// Settings › Account › Sync's status while this Mac waits for the key (no ellipsis: a row's title, design rule W2).
  static let waitingStatus = "Waiting for your other Mac"

  /// Ask (not asked yet) or Ask again.
  static func askTitle(_ ask: LiveKeyRequests.Ask) -> String { ask == .notAsked ? "Ask" : "Ask again" }

  static func canAskAgain(_ ask: LiveKeyRequests.Ask) -> Bool {
    switch ask {
    // Too many tries: no Ask again, which would be refused until the hour is past; Other ways stays.
    case .refused, .unanswered, .failed, .notAsked: return true
    case .none, .waiting, .limited: return false
    }
  }
}

/// "MacBook Air wants to sync your encrypted data", for a Dew in the background: clicking it brings Dew forward, where
/// the card is. Posted only where Dew may already notify (as `AgentPermissionNotification`).
enum KeyRequestNotification {
  static func identifier(_ id: String) -> String { "dew.key-request.\(id)" }

  /// Requests already notified, and when: once a request, at most 3 an hour (a server making up requests can't fill
  /// the notification center). Read by E2E.
  @MainActor private(set) static var posted: [String: Date] = [:]
  static let anHour = 3
  /// Whether macOS may be asked to let Dew notify, when it never was, and the Dock icon bounce when it can't: not on dev
  /// and test launches (`BackendWiring`). Asked, as an agent's question asks: the request is the person's own other
  /// device, and with Dew in the background, while they're at that device, this is all that reaches them.
  @MainActor static var mayAskMacOS = false
  /// The Dock bounce each request drew, by asking device (`LiveKeyRequests.bouncesDock`): canceled when its request
  /// ends or is answered first.
  @MainActor private static var bounces: [String: Int] = [:]

  /// `stillOpen`: asked again when macOS answers about notifications (the request may be settled by then).
  @MainActor static func post(_ approval: LiveKeyRequests.Approval, stillOpen: @escaping @MainActor @Sendable () -> Bool) {
    guard Bundle.main.bundleIdentifier != nil, !NSApp.isActive, approval.answeredOn == nil else { return }
    let now = Date()
    posted = posted.filter { now.timeIntervalSince($0.value) < 3600 }
    guard posted[approval.id] == nil, posted.count < anHour else { return }
    posted[approval.id] = now
    let id = identifier(approval.id)
    let title = "\(approval.name) wants to sync your encrypted data"
    let mayAsk = mayAskMacOS
    Task { @MainActor in
      let center = UNUserNotificationCenter.current()
      let notifies: Bool
      if mayAsk {
        // Asks macOS the first time only; after that it answers with the person's choice, at once.
        notifies = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
      } else {
        let status = await center.notificationSettings().authorizationStatus
        notifies = status == .authorized || status == .provisional
      }
      // No notification can show it: Dew's Dock icon bounces once instead (not on dev and test launches).
      if mayAsk, LiveKeyRequests.bouncesDock(inFront: NSApp.isActive, notifies: notifies, stillOpen: stillOpen(),
                                             alreadyBounced: bounces[approval.id] != nil) {
        bounces[approval.id] = NSApp.requestUserAttention(.informationalRequest)
      }
      // Answered, refused or run out meanwhile: nothing to post.
      guard notifies, stillOpen() else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = "Open Dew to allow it or not."
      try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
  }

  @MainActor static func remove(except shown: [LiveKeyRequests.Approval]) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    // A bounce for a request that ended, or was answered on another Mac, stops.
    let open = Set(shown.filter { $0.answeredOn == nil }.map(\.id))
    for (id, request) in bounces where !open.contains(id) {
      NSApp.cancelUserAttentionRequest(request)
      bounces[id] = nil
    }
    let keep = Set(shown.map { identifier($0.id) })
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { delivered in
      let gone = delivered.map(\.request.identifier).filter { $0.hasPrefix("dew.key-request.") && !keep.contains($0) }
      if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
    }
  }
}
