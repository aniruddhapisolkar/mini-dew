import DewCore

/// Turning end-to-end encryption on: Settings › Account › Sync's
/// row and the sidebar's card ask in one dialog, and only the person can confirm it.
extension AppState {
  /// The card under the pages (`EncryptionOffer.showsNudge`), never during Set Up or the tour after it.
  var showsEncryptionNudge: Bool {
    _ = encryptionNudgeChanged
    return onboarding == nil && hints?.holdsSidebarNudges != true && EncryptionOffer.showsNudge(live: liveSync, defaults: defaults)
  }

  func encryptionNudgeNotNow() {
    guard EncryptionOffer.nudgeNotNow(live: liveSync, defaults: defaults) else { return }
    Analytics.capture(.suggestionAnswered(kind: "encryption", answer: "not_now"))
    encryptionNudgeChanged += 1
  }

  /// The dialog, from the sidebar's card (`from`: "nudge") or the command bar; Settings shows the same one over itself
  /// (`encryptionOperation`). It asks the server for the account's older Macs first, so its line is current.
  func askTurnOnEncryption(from: String) {
    if AgentInput.refuse(EncryptionOffer.agentRefusal) { return }
    guard let modals = commandSystem?.env.modals else { return }
    let live = liveSync
    Task { @MainActor [weak self] in
      await live?.refreshEncryption()
      guard let self else { return }
      modals.present(.sensitiveOperation(self.encryptionOperation(from: from)))
    }
  }

  /// The dialog's operation (`AlertCatalog.turnOnEncryption`; its buttons close it). Its Turn on is the person's alone.
  func encryptionOperation(from: String) -> SensitiveOperation {
    let older = EncryptionOffer.olderMacsLine(liveSync?.encryption?.olderMacs ?? [])
    return AlertCatalog.turnOnEncryption(olderMacs: older, turnOn: { [weak self] in
      if AgentInput.refuse(EncryptionOffer.agentRefusal) { return }
      self?.turnOnEncryption(from: from)
    }, cancel: {})
  }

  /// Confirmed: the server switches the account on, and this Mac makes the key at its next sync.
  private func turnOnEncryption(from: String) {
    guard let live = liveSync else { return }
    Task { @MainActor [weak self] in
      do {
        try await live.turnOnEncryption()
        Analytics.capture(.encryptionTurnedOn(from: from))
        if from == "nudge" { Analytics.capture(.suggestionAnswered(kind: "encryption", answer: "taken")) }
        self?.showToast(ToastRequest(title: "End-to-end encryption is on", subtitle: "Only your Macs and iPhone can read what Dew syncs.",
                                     icon: "lock.fill", sentiment: .positive))
      } catch {
        self?.showToast(ToastRequest(title: "Couldn't turn on encryption", subtitle: DewAPIError.from(error).errorDescription,
                                     icon: "exclamationmark.triangle.fill", sentiment: .negative))
      }
    }
  }
}
