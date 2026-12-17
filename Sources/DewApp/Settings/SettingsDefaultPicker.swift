import DewCore

/// `SettingsDefaultPicker`: Settings' row for a default extension, Websites' ad blocker and Passwords & AutoFill's password
/// manager. The pop-up shows the pick at once, as Setup's rows do (`shownDefault`): one still installing says
/// "Installing <name>…" under it, and one that didn't install says so in orange, with what works meanwhile and Try
/// again. The pop-up stays usable while it installs: another pick moves on from it.
///
/// Its page builds it inside a `StateObservation` (`SettingsPage`, `PasswordsPage`): the install starting, failing or
/// landing changes what it reads, and the row follows without the page being left.
extension Settings {
  @MainActor
  static func defaultPicker(_ kind: ExtensionDefaultKind, provider: any ExtensionDefaultsProviding) -> Row {
    let manager = kind == .passwordManager
    // The password manager's row has no "No password manager" (`ExtensionDefaults.off`): that's the chooser's.
    let all = manager ? provider.passwordManagerChoices : provider.adBlockerChoices
    let choices = manager ? all.filter { $0.id != ExtensionDefaults.off } : all
    // Read here too, not only in the pop-up's `selected` (read later, outside the page's observation): a pick or a
    // landing changes the row.
    _ = provider.shownDefault(kind)
    let install = provider.defaultInstall(kind)
    let failed = install?.hasFailed == true
    let subtitle = install.map { $0.hasFailed ? "\($0.name) didn't install" : $0.isInstalling ? "Installing \($0.name)…" : nil } ?? nil
    var row = Row(title: manager ? "Password manager" : "Ad blocker",
                  subtitle: subtitle ?? (manager ? nil : "Turn it off for one site from its popup."),
                  control: .picker(id: nil, titles: choices.map(\.title),
                                   selected: { choices.firstIndex { $0.id == provider.shownDefault(kind) } ?? 0 },
                                   pick: { k in
                                     if manager { provider.setDefaultPasswordManager(choices[k].id) } else { provider.setDefaultAdBlocker(choices[k].id) }
                                   }))
    if manager {
      // "On this Mac" under the managers whose Mac app is here, looked up as the menu opens (Dew Keychain keeps its
      // place, first, and its own words).
      let ids = choices.map(\.id)
      row.pickerSubtitles = { [weak provider] in
        guard let now = provider?.passwordManagerChoices else { return [:] }
        return Dictionary(uniqueKeysWithValues: ids.enumerated().compactMap { index, id in
          now.first { $0.id == id && $0.isExtension }?.subtitle.map { (index, $0) }
        })
      }
    }
    row.frameID = manager ? "preferences.passwords.manager" : "preferences.websites.adBlocker"
    row.warning = failed
    if let install, failed {
      // What works until it's in: the default as it is (the pick waits).
      let current = manager ? provider.currentPasswordManager : provider.currentAdBlocker
      let working = manager ? (current == ExtensionDefaults.off ? nil : all.first { $0.id == current }?.title)
                            : all.first { $0.id == current && $0.isExtension }?.title
      let meanwhile = manager ? working.map { "\($0) fills in your logins until it's in." } ?? "Nothing fills in your logins until it's in."
                              : working.map { "\($0) blocks ads until it's in." } ?? "Ads show until it's in."
      row.installProblem = .init(meanwhile: meanwhile, isRetrying: install.isInstalling,
                                 id: manager ? "passwords.manager" : "websites.adBlocker") { provider.retryDefaultInstall(kind) }
    }
    return row
  }
}
