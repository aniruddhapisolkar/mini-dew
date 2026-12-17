import AppKit
import DewCore
import UniformTypeIdentifiers

/// The command modals built here (Modals/CommandModalLayer.swift's `CommandModalContent` cases for passwords, cards,
/// addresses and extensions); nil for the others.
@MainActor
enum PasswordCommandModals {
  static func view(for modal: Modal, system: CommandSystem, app: AppState) -> NSView? {
    let env = system.env
    switch modal {
    case .importView(.passwords):
      guard let passwords = system.passwords else { return nil }
      return ImportPasswordsModal(app: app, system: passwords)
    case let .viewCredentials(host, username, action):
      guard let passwords = system.passwords else { return nil }
      return CredentialLists.credentials(env: env, app: app, system: passwords, host: host, username: username, action: action)
    case .viewCardCredentials(let action):
      guard let autofill = system.passwords?.autofill else { return nil }
      return CredentialLists.cards(env: env, app: app, system: autofill, action: action)
    case let .savePassword(host, username, password, editing):
      return SavePasswordModal.card(app: app, system: system.passwords, host: host, username: username, password: password, editing: editing)
    case .saveCardDetails(let tabID):
      return SaveCardModal(app: app, system: system.passwords?.autofill, tabID: tabID)
    case .saveAddress(let tabID):
      return SaveAddressModal(app: app, system: system.passwords?.autofill, tabID: tabID)
    case .addNewCreditCard:
      return AddCardModal(app: app, system: system.passwords?.autofill)
    default:
      return ExtensionCommandModals.view(for: modal, system: system, app: app)
    }
  }
}

// MARK: - Passwords

/// `SavePasswordModalView`: "Save password?" / "Replace password?" with "Save password" / "Not now".
@MainActor
enum SavePasswordModal {
  static func card(app: AppState, system: PasswordsSystem?, host: String, username: String, password: String, editing: Bool) -> NSView {
    let verb = editing ? "Replace" : "Save"
    return PromptCard(app: app, title: "\(verb) password?", iconSpec: .symbol("key.fill"),
                          text: "Would you like to \(editing ? "replace the saved password" : "save this password") for \(host)?",
                          buttons: [
                            PromptCard.Button(title: "\(verb) password", role: .mainAction) { [weak system] in
                              system?.confirmSave(host: host, originalUsername: username, username: username, password: password)
                              system?.env.modals.dismiss()
                            },
                            PromptCard.Button(title: "Not now", role: .cancelAction) { [weak system] in
                              system?.dismissSave(host: host, username: username)
                              system?.env.modals.dismiss()
                            },
                          ], keyRowAlways: false, identifier: "modal.dialog")
  }
}

/// `ViewCredentialsModalView` and `ViewCardsModalView`: "Search credentials" / "Search cards" (`ModalSearchList`).
@MainActor
enum CredentialLists {
  /// Every saved login, "host (label)" / username with the site's icon, typed-username matches first; copies the password
  /// (after authentication) or fills the main / side page. Pre-filtered by the page's host when filling.
  static func credentials(env: CommandEnvironment, app: AppState, system: PasswordsSystem, host: String, username: String?,
                          action: CredentialsAction) -> NSView {
    let list = ModalSearchList(env: env, app: app, placeholder: "Search credentials", initialText: action == .copy || host.isEmpty ? nil : host,
                                   iconName: "magnifyingglass", primary: action != .fillSecondary,
                                   options: credentialOptions(system: system, username: username, action: action),
                                   emptyText: { $0.isEmpty ? "No passwords saved" : "No passwords match" }, emptyIcon: .symbol("key.fill"),
                                   emptyAction: openPasswords(env: env))
    // `options` is worked out again as `controller.revision` moves (a login saved, edited or deleted while it's open):
    // the rows follow, what's typed stays.
    follow(list, revision: { system.controller.revision }) { credentialOptions(system: system, username: username, action: action) }
    return list
  }

  /// Under "No passwords saved" or "No passwords match": Settings › Passwords & AutoFill, where logins are added, imported
  /// and managed.
  private static func openPasswords(env: CommandEnvironment) -> ModalOption {
    ModalOption(title: "Open Passwords", subtitle: "Passwords & AutoFill in Settings", icon: .symbol("gearshape.fill")) {
      Task { @MainActor in
        env.autofillSection = .passwords
        env.modals.present(.accountPreferences(.passwordManager), keyboardShortcut: false)
      }
    }
  }

  private static func credentialOptions(system: PasswordsSystem, username: String?, action: CredentialsAction) -> [ModalOption] {
    let typed = (username ?? "").lowercased()
    return system.controller.allCredentials()
      .sorted { lhs, rhs in
        func key(_ c: SavedCredential) -> (Int, String, String) {
          (!typed.isEmpty && c.username.lowercased().hasPrefix(typed) ? 0 : 1, c.prettyHostWithLabel, c.username)
        }
        return key(lhs) < key(rhs)
      }
      .map { credential in
        ModalOption(title: credential.prettyHostWithLabel, subtitle: credential.username,
                        icon: URL(string: "https://\(credential.host)").map { .favicon(page: $0, fallback: "key.fill") } ?? .symbol("key.fill")) {
          switch action {
          case .copy:
            system.copyPassword(credential)
          case .fillPrimary, .fillSecondary, .fillPopup:
            // `.fillPopup`: the pop-up whose list it came from (`PasswordsSystem.credentialsFillPage`), never the page under it.
            let tabID = action == .fillPopup ? system.credentialsFillPage
              : action == .fillPrimary ? system.context.primaryTabID : system.context.secondaryTabID
            guard let tabID else { return }
            // Asks in Dew's card over that page, as a pick in the list under a field does.
            system.fill(credential, tabID: tabID, inCard: true)
          }
        }
      }
  }

  /// The saved cards (brand •••• last four, nickname, expiry); a choice copies the number or fills the main / side page's
  /// card form, after Touch ID; "Add a card…" last.
  static func cards(env: CommandEnvironment, app: AppState, system: AutofillSystem, action: CredentialsAction) -> NSView {
    let list = ModalSearchList(env: env, app: app, placeholder: "Search cards", initialText: nil, iconName: "magnifyingglass",
                                   primary: action != .fillSecondary, options: cardOptions(system: system, action: action),
                                   emptyText: { _ in "No cards match" }, emptyIcon: .symbol("creditcard.fill"),
                                   emptyAction: addCard(system: system))
    // A card added (Add a card…) or removed while it's open shows: the list follows `controller.revision`.
    follow(list, revision: { system.controller.revision }) { cardOptions(system: system, action: action) }
    return list
  }

  private static func cardOptions(system: AutofillSystem, action: CredentialsAction) -> [ModalOption] {
    var options = system.controller.allCards().map { card in
      ModalOption(title: card.displayName, subtitle: card.summary.isEmpty ? action.rawValue : "\(card.summary) · \(action.rawValue)",
                      icon: .symbol("creditcard.fill")) {
        switch action {
        case .copy:
          system.copyNumber(card)
        case .fillPrimary, .fillSecondary, .fillPopup:
          guard let passwords = system.passwords else { return }
          let tabID = action == .fillPopup ? passwords.credentialsFillPage
            : action == .fillPrimary ? passwords.context.primaryTabID : passwords.context.secondaryTabID
          guard let tabID else { return }
          system.fill(card, tabID: tabID, inCard: true)
        }
      }
    }
    options.append(addCard(system: system))
    return options
  }

  /// Last in the list, and under "No cards match" when what's typed hides it.
  private static func addCard(system: AutofillSystem) -> ModalOption {
    ModalOption(title: "Add a card", subtitle: "Saved on this Mac, filled after Touch ID", icon: .symbol("plus.circle.fill")) {
      Task { @MainActor in system.env?.modals.present(.addNewCreditCard, keyboardShortcut: false) }
    }
  }

  /// The list's options again whenever `revision` moves, for as long as the list lives (value-compared).
  private static func follow(_ list: ModalSearchList, revision: @escaping @MainActor () -> Int,
                             options: @escaping @MainActor () -> [ModalOption]) {
    let observation = StateObservation(value: revision, changed: { [weak list] _ in list?.replaceOptions(options()) })
    objc_setAssociatedObject(list, &observationKey, observation, .OBJC_ASSOCIATION_RETAIN)
  }

  private nonisolated(unsafe) static var observationKey: UInt8 = 0
}

/// The `ImportPasswordsView` static that shared code names (UIScenarios' `importpasswords…`): the tab the dialog opens
/// on (`ImportPasswordsModal`).
enum ImportPasswordsView {
  typealias Source = ImportPasswordsModal.Source
  /// DevTools only (`--ui-scenario=importpasswords…`): the tab the dialog opens on.
  @MainActor static var scenarioSource: Source?
}

/// `ImportPasswordsView`: "Import your passwords into Dew!" with numbered export steps for Chrome (its own icon, as in
/// the import grid), Safari & the Passwords app (the Apple logo) or another file; "Select file" opens a panel, then
/// "Importing N passwords to Dew", then "Passwords imported" and an offer to put the file in the Bin. A file it can't
/// use says so on the button for 2 s.
@MainActor
final class ImportPasswordsModal: SizedModal {
  enum Source: String, CaseIterable { case chrome, safari, sigmaos, other }

  private let app: AppState
  private let system: PasswordsSystem
  private(set) var source: Source = ImportPasswordsView.scenarioSource ?? .safari
  private var errorMessage: String?
  private var host: ModalCardHost!
  private let content: Content
  override var promptCard: PromptCard? { host?.card }

  init(app: AppState, system: PasswordsSystem) {
    self.app = app
    self.system = system
    // Chrome's own icon, as the import grid shows it (`ImportSystem.icon(for:)`: the installed app's, else Dew's copy, else
    // the stand-in symbol).
    let chrome = system.commands.importer?.icon(for: .chrome) ?? .symbol(ImportBrowser.chrome.iconFallback)
    // SigmaOS's own icon the same way.
    let sigmaos = system.commands.importer?.icon(for: .sigmaOS) ?? .symbol(ImportBrowser.sigmaOS.iconFallback)
    content = Content(app: app, chromeIcon: chrome, sigmaosIcon: sigmaos, cache: system.commands.imageCache)
    super.init(frame: .zero)
    content.pick = { [weak self] source in
      guard let self else { return }
      self.source = source
      self.content.show(source)
      // The main action changes with the source (SigmaOS reads from this Mac; the others pick a file), so rebuild it.
      self.host.rebuild()
      self.sizeChanged()
    }
    content.show(source)
    host = ModalCardHost(app: app, identifier: "modal.dialog", content: content) { [weak self] in
      guard let self else {
        return ModalCardHost.Spec(title: "Import your passwords into Dew!", icon: .symbol("key.fill"), buttons: [], keyRowAlways: false)
      }
      // SigmaOS: one tap reads straight from this Mac (Touch ID, then the helper); the others pick an exported file.
      let button: PromptCard.Button = self.source == .sigmaos
        ? PromptCard.Button(title: "Bring passwords from SigmaOS", role: .mainAction) { [weak self] in
            guard let self else { return }
            self.system.env.modals.dismiss()
            Task { @MainActor in await SigmaOSPasswordImportFlow.bringOverFromImportSheet(app: self.app, env: self.system.env) }
          }
        : PromptCard.Button(title: self.errorMessage ?? "Select file", role: .mainAction) { [weak self] in self?.chooseFile() }
      return ModalCardHost.Spec(title: "Import your passwords into Dew!", icon: .symbol("key.fill"), buttons: [button], keyRowAlways: false)
    }
    addSubview(host)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// One numbered step (`ImportPasswordsView.Step`): words and the things to click (tags), in reading order. Two tags in a
  /// row are a menu path, joined by "›"; words that start with punctuation (", then") hug the tag before them.
  struct Step: Equatable {
    enum Piece: Equatable {
      case words(String)
      case tag(String)
    }

    var pieces: [Piece]

    init(_ pieces: Piece...) { self.pieces = pieces }
  }

  /// The export steps for Chrome and the Passwords app; nil for "other", which gets `otherText` instead. Chrome's follow
  /// its help page (support.google.com/chrome/answer/13068232); the Passwords app's are the same on macOS 15 and later.
  static func steps(_ source: Source) -> [Step]? {
    let comeBack = Step(.words("Come back here and select the file"))
    switch source {
    case .chrome:
      return [Step(.words("In Chrome's ⋮ menu, choose"), .tag("Passwords and autofill"), .tag("Google Password Manager")),
              Step(.words("Click"), .tag("Settings"), .words(", then"), .tag("Download file"), .words("under Export passwords")),
              comeBack]
    case .safari:
      return [Step(.words("Open the **Passwords** app")),
              Step(.words("In the menu bar, choose"), .tag("File"), .tag("Export All Passwords to File")),
              comeBack]
    case .sigmaos, .other:
      // SigmaOS reads straight from this Mac (no file); "other" is a plain file pick. Both show a line, not steps.
      return nil
    }
  }

  static let otherText = "Select any .csv file of passwords. For Brave, Arc, Edge, Vivaldi or Opera, follow the Chrome steps."
  /// SigmaOS: no export, no file — the helper reads this Mac's keychain after Touch ID.
  static let sigmaosText = "Dew reads your SigmaOS passwords straight from this Mac. You'll confirm with Touch ID. Nothing is written to a file."
  /// The body line for a source that shows no numbered steps.
  static func bodyText(_ source: Source) -> String { source == .sigmaos ? sigmaosText : otherText }

  /// A piece of a step as laid out (`ImportPasswordsView.StepBit`): a "›" after a tag that another tag follows.
  enum StepBit: Equatable {
    case piece(Step.Piece)
    case chevron

    /// Punctuation that sits right after the tag before it.
    var hugs: Bool {
      if case .piece(.words(let text)) = self, let first = text.first { return first.isPunctuation }
      return false
    }
  }

  /// The step's pieces in the units the flow wraps (`ImportPasswordsView.units`): each piece starts one, except that a "›"
  /// and words starting with punctuation stay on the line of the tag before them (a line never starts with either).
  static func units(_ step: Step) -> [[StepBit]] {
    var units: [[StepBit]] = []
    for (index, piece) in step.pieces.enumerated() {
      let bit = StepBit.piece(piece)
      if bit.hugs, !units.isEmpty { units[units.count - 1].append(bit) } else { units.append([bit]) }
      if case .tag = piece, index + 1 < step.pieces.count, case .tag = step.pieces[index + 1] {
        units[units.count - 1].append(.chevron)
      }
    }
    return units
  }

  /// A step's line height: a menu tag's (text and 2 pt above and below).
  static var stepLineHeight: CGFloat { DewType.height(20) }

  /// What VoiceOver reads for a step: "Step 2: In the menu bar, choose File, then Export All Passwords to File", or
  /// "Step 2: Click Settings, then Download file under Export passwords".
  static func spoken(_ number: Int, _ step: Step) -> String {
    var line = "Step \(number):"
    var previousWasTag = false
    for piece in step.pieces {
      switch piece {
      case .words(let text):
        let plain = (try? AttributedString(markdown: text)).map { String($0.characters) } ?? text
        line += (plain.first?.isPunctuation == true ? "" : " ") + plain
        previousWasTag = false
      case .tag(let text):
        line += (previousWasTag ? ", then " : " ") + text
        previousWasTag = true
      }
    }
    return line
  }

  /// An app icon's artwork fills only about 80% of its canvas (the macOS icon grid's margin), so at the symbols' 23 pt
  /// box a browser's logo (Chrome's, SigmaOS's) looked ~3 pt smaller than the Apple logo and "…": 27 pt brings it to
  /// their optical size.
  static let appIconBox: CGFloat = 27

  static func passwordCount(_ count: Int) -> String { "\(count) password\(count == 1 ? "" : "s")" }
  /// " and 3 one-time codes", or nothing.
  static func codeCount(_ count: Int) -> String { count == 0 ? "" : " and \(count) one-time code\(count == 1 ? "" : "s")" }

  override var fittingSize: NSSize { host.fittingSize }

  override func layout() {
    super.layout()
    host.frame = bounds
  }

  private func flash(_ text: String) {
    errorMessage = text
    host.rebuild()
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard let self else { return }
      self.errorMessage = nil
      self.host.rebuild()
    }
  }

  private func chooseFile() {
    let panel = NSOpenPanel()
    panel.title = "Choose your passwords .csv file"
    panel.message = "Please choose exported passwords file"
    panel.prompt = "Select file"
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    panel.isFloatingPanel = true
    panel.begin { [weak self] response in
      MainActor.assumeIsolated {
        guard response == .OK, let url = panel.url else { return }
        self?.load(url)
      }
    }
  }

  private func load(_ url: URL) {
    guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
      flash("Could not read file. Try again?")
      return
    }
    let parsed: PasswordCSV.Parsed
    do {
      parsed = try PasswordCSV.credentials(fromCSV: text)
    } catch {
      flash("File is invalid. Try again?")
      return
    }
    let rows = parsed.rows
    guard !rows.isEmpty else {
      flash("No passwords found in this file")
      return
    }
    let system = system
    let env = system.env
    env.modals.present(.sensitiveOperation(SensitiveOperation(
      title: nil, message: "Importing \(Self.passwordCount(rows.count)) to Dew", icon: nil,
      buttons: [ModalButton(title: "Continue?", style: .mainAction) {
        system.context.showToast(ToastRequest(title: "Importing credentials…", icon: "seal.fill", importance: .critical))
        Task { @MainActor in
          let result = await system.importLogins(rows)
          guard result.failed == 0 else {
            // Some didn't save: the file may be the only copy of those, so it stays.
            env.modals.present(.sensitiveOperation(SensitiveOperation(
              title: result.saved == 0 ? "Couldn't import passwords" : "Imported \(result.saved) of \(Self.passwordCount(rows.count))",
              message: result.firstFailure ?? "Keychain error",
              icon: .symbol("exclamationmark.triangle.fill"),
              buttons: [ModalButton(title: "OK", style: .mainAction) {}])))
            return
          }
          // What the file had and Dew didn't keep: logins without a usable website, username or password, and one-time
          // codes that aren't a time-based code or that the Keychain refused. The file still has them, so it isn't
          // offered for the Trash.
          let codesMissed = parsed.codesSkipped + rows.filter { $0.oneTimeCode != nil }.count - result.codes
          // Codes first: the logins' own "website, username or password" list ends the sentence.
          let missed = [
            codesMissed == 0 ? nil : "\(codesMissed) one-time code\(codesMissed == 1 ? "" : "s")",
            parsed.skipped == 0 ? nil : "\(parsed.skipped) login\(parsed.skipped == 1 ? "" : "s") without a website, username or password",
          ].compactMap { $0 }
          guard missed.isEmpty else {
            env.modals.present(.sensitiveOperation(SensitiveOperation(
              title: "Passwords imported",
              message: "Imported \(Self.passwordCount(result.saved))\(Self.codeCount(result.codes)). " +
                "\(missed.joined(separator: " and ")) couldn't be imported: keep the file to add \(parsed.skipped + codesMissed == 1 ? "it" : "them") by hand.",
              icon: .symbol("key.icloud"),
              buttons: [ModalButton(title: "OK", style: .mainAction) {}])))
            return
          }
          env.modals.present(.sensitiveOperation(SensitiveOperation(
            title: "Passwords imported",
            message: "Imported \(Self.passwordCount(result.saved))\(Self.codeCount(result.codes)).\n\nWould you like to remove this file [\(url.lastPathComponent)]?",
            icon: .symbol("key.icloud"),
            buttons: [
              ModalButton(title: "Yes, please!", style: .mainAction) { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) },
              ModalButton(title: "Keep it for now", style: .cancelAction) {},
            ])))
        }
      }])))
  }

  /// "Instructions for:" (secondary, 2 pt before) and the three sources (35 pt, r7; chosen: the accent at 30 %, hovered:
  /// at 10 %, easing 0.1 s), 3 pt apart and centered, 8 pt down; then 3 pt under it the numbered steps, 9 pt apart
  /// (`StepRow`), or for "other" its line (primary, wrapping).
  final class Content: NSView {
    private let app: AppState
    var pick: ((Source) -> Void)?
    private let lead = wrappingLabel("Instructions for:", size: 13, color: .secondaryLabelColor, lines: 1)
    private var buttons: [SourceButton] = []
    private var rows: [StepRow] = []
    private let other = wrappingLabel(ImportPasswordsModal.otherText, size: 13)
    /// The theme's colors for the sources' plates and the steps' numbers (their `layout()` reads no palette).
    private var colors: PaletteColors
    private var paletteObservation: StateObservation?

    init(app: AppState, chromeIcon: IconSpec, sigmaosIcon: IconSpec, cache: CommandImageCache?) {
      self.app = app
      colors = PaletteColors(app.palette)
      super.init(frame: .zero)
      addSubview(lead)
      var sources: [(Source, IconSpec, CGFloat)] = [(.chrome, chromeIcon, ImportPasswordsModal.appIconBox), (.safari, .symbol("apple.logo"), 23)]
      // SigmaOS reads this Mac's keychain, so it only shows in a run that may touch SigmaOS data (not dev copies or test
      // runs), the `offersSigmaOSData` gate, AND only when the helper
      // counted at least one SigmaOS login on this Mac (`sigmaOSPasswordCount`, refreshed just before the sheet opens; a
      // scenario sets it in a test run). Its own app icon, in the same 27 pt box as the other sources'.
      if app.backend?.offersSigmaOSData == true, (app.backend?.sigmaOSPasswordCount ?? 0) > 0 {
        sources.append((.sigmaos, sigmaosIcon, ImportPasswordsModal.appIconBox))
      }
      sources.append((.other, .symbol("ellipsis"), 23))
      for (source, icon, box) in sources {
        let button = SourceButton(app: app, source: source, icon: icon, box: box, cache: cache, accent: colors.accent)
        button.tap = { [weak self] in self?.pick?(source) }
        addSubview(button)
        buttons.append(button)
      }
      other.isHidden = true
      addSubview(other)
      paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
        guard let self else { return }
        self.colors = colors
        for button in self.buttons { button.accent = colors.accent }
        for row in self.rows { row.colors = colors }
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ source: Source) {
      for button in buttons { button.chosen = button.source == source }
      for row in rows { row.removeFromSuperview() }
      rows = []
      let steps = ImportPasswordsModal.steps(source)
      for (index, step) in (steps ?? []).enumerated() {
        let row = StepRow(number: index + 1, step: step, colors: colors)
        addSubview(row)
        rows.append(row)
      }
      // No steps (SigmaOS, other): a plain line instead, its wording by source.
      if steps == nil { other.stringValue = ImportPasswordsModal.bodyText(source) }
      other.isHidden = steps != nil
      needsLayout = true
    }

    /// The steps' (or the other line's) height at `width`.
    private func bodyHeight(_ width: CGFloat) -> CGFloat {
      if !other.isHidden { return ceil(other.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height) }
      return rows.reduce(0) { $0 + $1.height(width: width) } + 9 * CGFloat(max(0, rows.count - 1))
    }

    override var fittingSize: NSSize {
      let width = PromptCard.width - 40
      return NSSize(width: width, height: 35 + 8 + 3 + bodyHeight(width))
    }

    override func layout() {
      super.layout()
      let l = lead.intrinsicContentSize
      let rowWidth = l.width - 4 + 2 + 3 + CGFloat(buttons.count) * 35 + CGFloat(buttons.count - 1) * 3
      var x = ((bounds.width - rowWidth) / 2).rounded()
      lead.frame = CGRect(x: x - 2, y: (35 - l.height) / 2, width: l.width, height: l.height)
      x += l.width - 4 + 2 + 3
      for button in buttons {
        button.frame = CGRect(x: x, y: 0, width: 35, height: 35)
        x += 35 + 3
      }
      var y: CGFloat = 35 + 8 + 3
      if !other.isHidden {
        other.textColor = .labelColor
        other.frame = CGRect(x: -2, y: y, width: bounds.width + 4, height: bodyHeight(bounds.width))
      }
      for row in rows {
        let h = row.height(width: bounds.width)
        row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
        y += h + 9
      }
    }
  }

  /// One numbered step (`ImportPasswordsView.stepRow`): its number (11 pt bold, the panel's color) in an 18 pt accent
  /// circle (the Select file button's colors) on the first line, 8 pt before the step's words and tags, which wrap at the
  /// dialog's width as units 4 pt apart (`DewAgentChipFlow(spacing: 4)`, `units`): words (13 pt, primary, **bold** as
  /// markdown), tags (13 pt medium on the primary at 8 %, 5 pt in, 20 pt high, r5 continuous), and "›" (gray) between a
  /// menu path's tags; 4 pt before a piece in a unit, 1 pt before punctuation that hugs its tag. The words and the tags share
  /// a 20 pt line, so their text sits on one baseline. VoiceOver reads it as one line (`spoken`).
  final class StepRow: NSView {
    private enum Kind { case words, tag, chevron }
    private struct Bit {
      let kind: Kind
      let label: NSTextField
      /// The tag's plate (tags only).
      let plate: CALayer?
      /// Space before it in its unit: none for the first, 1 pt for hugging punctuation, else 4.
      let lead: CGFloat
    }

    private let circle = CALayer()
    private let digit: NSTextField
    private var units: [[Bit]] = []
    var colors: PaletteColors { didSet { if colors != oldValue { needsLayout = true } } }

    init(number: Int, step: Step, colors: PaletteColors) {
      self.colors = colors
      digit = wrappingLabel("\(number)", size: 11, weight: .bold, alignment: .center, lines: 1)
      super.init(frame: .zero)
      wantsLayer = true
      circle.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
      circle.cornerRadius = 9
      layer?.addSublayer(circle)
      digit.setAccessibilityElement(false)
      addSubview(digit)
      for unit in ImportPasswordsModal.units(step) {
        var bits: [Bit] = []
        for (index, bit) in unit.enumerated() {
          let lead: CGFloat = index == 0 ? 0 : bit.hugs ? 1 : 4
          switch bit {
          case .piece(.words(let text)):
            let label = wrappingLabel("")
            // 13 pt words, made again at a new Text size (the bold runs are sized with them).
            let fill: @MainActor () -> Void = { [weak label] in
              label?.attributedStringValue = markdownLabel(text, font: DewType.font(13), color: .labelColor)
            }
            fill()
            DewType.observe(label, fill)
            bits.append(Bit(kind: .words, label: label, plate: nil, lead: lead))
          case .piece(.tag(let text)):
            let plate = CALayer()
            plate.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
            plate.cornerRadius = 5
            plate.cornerCurve = .continuous
            layer?.addSublayer(plate)
            bits.append(Bit(kind: .tag, label: wrappingLabel(text, size: 13, weight: .medium, lines: 1), plate: plate,
                            lead: lead))
          case .chevron:
            bits.append(Bit(kind: .chevron, label: wrappingLabel("›", size: 13, color: .secondaryLabelColor, lines: 1), plate: nil, lead: lead))
          }
        }
        for bit in bits {
          bit.label.setAccessibilityElement(false)
          addSubview(bit.label)
        }
        units.append(bits)
      }
      // `.accessibilityElement(children: .ignore)` with the step read as one line.
      setAccessibilityElement(true)
      setAccessibilityRole(.staticText)
      setAccessibilityLabel(ImportPasswordsModal.spoken(number, step))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let line = ImportPasswordsModal.stepLineHeight
    /// The number's column and the 8 pt after it.
    private static let textX: CGFloat = 18 + 8

    /// A bit's size, offered `width`: words at their one-line width, wrapping past it, at least a line high; a tag its text
    /// 5 pt in each side, a line high; "›" its text.
    private func size(_ bit: Bit, width: CGFloat) -> CGSize {
      let natural = bit.label.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
      let textWidth = ceil(natural.width) - 4
      switch bit.kind {
      case .words:
        let w = min(textWidth, max(1, width))
        let h = ceil(bit.label.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: w, height: max(Self.line, h))
      case .tag:
        return CGSize(width: textWidth + 10, height: Self.line)
      case .chevron:
        return CGSize(width: textWidth, height: ceil(natural.height))
      }
    }

    /// A unit's bits' sizes and its own (`HStack(spacing: 0)`, the bits centered on its height), offered `width`: the
    /// words get what the unit's other bits leave.
    private func measure(_ unit: [Bit], width: CGFloat) -> (bits: [CGSize], size: CGSize) {
      // What the tags, "›" and every bit's lead take; the words share the rest (a unit has at most one in these steps).
      var taken: CGFloat = 0
      for bit in unit { taken += bit.lead + (bit.kind == .words ? 0 : size(bit, width: width).width) }
      let wordsWidth = max(1, width - taken)
      var sizes: [CGSize] = []
      var w: CGFloat = 0
      var h: CGFloat = 0
      for bit in unit {
        let s = size(bit, width: bit.kind == .words ? wordsWidth : width)
        sizes.append(s)
        w += bit.lead + s.width
        h = max(h, s.height)
      }
      return (sizes, CGSize(width: w, height: h))
    }

    private func place(width: CGFloat, apply: Bool) -> CGFloat {
      let flowWidth = max(1, width - Self.textX)
      // `DewAgentChipFlow(spacing: 4)`: each unit at its width (the line's at most), a new line before one that won't fit,
      // lines 4 pt apart, each as high as its highest unit.
      var lines: [[(unit: [Bit], bits: [CGSize], size: CGSize)]] = [[]]
      var lineWidth: CGFloat = 0
      for unit in units {
        let m = measure(unit, width: flowWidth)
        let w = min(m.size.width, flowWidth)
        if !lines[lines.count - 1].isEmpty, lineWidth + 4 + w > flowWidth {
          lines.append([])
          lineWidth = 0
        }
        lineWidth += (lines[lines.count - 1].isEmpty ? 0 : 4) + w
        lines[lines.count - 1].append((unit, m.bits, m.size))
      }
      var y: CGFloat = 0
      for (index, line) in lines.enumerated() where !line.isEmpty {
        if index > 0 { y += 4 }
        let lineHeight = line.map(\.size.height).max() ?? 0
        var x = Self.textX
        for placed in line {
          if apply {
            var bx = x
            for (bit, s) in zip(placed.unit, placed.bits) {
              bx += bit.lead
              // Centered on the unit's height; words and tags center their text on their 20 pt line.
              let top = y + ((placed.size.height - s.height) / 2).rounded()
              let textHeight = bit.kind == .chevron ? s.height
                : ceil(bit.label.sizeThatFits(NSSize(width: (bit.kind == .tag ? s.width - 10 : s.width) + 4, height: .greatestFiniteMagnitude)).height)
              let textTop = top + ((s.height - textHeight) / 2).rounded()
              switch bit.kind {
              case .words:
                bit.label.frame = CGRect(x: bx - 2, y: textTop, width: s.width + 4, height: textHeight)
              case .tag:
                bit.plate?.frame = CGRect(x: bx, y: top, width: s.width, height: s.height)
                bit.label.frame = CGRect(x: bx + 5 - 2, y: textTop, width: s.width - 10 + 4, height: textHeight)
              case .chevron:
                bit.label.frame = CGRect(x: bx - 2, y: top, width: s.width + 4, height: s.height)
              }
              bx += s.width
            }
          }
          x += min(placed.size.width, flowWidth) + 4
        }
        y += lineHeight
      }
      return max(Self.line, y)
    }

    func height(width: CGFloat) -> CGFloat { place(width: width, apply: false) }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      // The number in its circle, centered on the first line.
      circle.frame = CGRect(x: 0, y: (Self.line - 18) / 2, width: 18, height: 18)
      circle.backgroundColor = colors.accent.cgColor(in: appearance)
      digit.textColor = colors.background
      let d = digit.intrinsicContentSize
      digit.frame = CGRect(x: (18 - d.width) / 2, y: circle.frame.minY + ((18 - d.height) / 2).rounded(), width: d.width, height: d.height)
      for unit in units {
        for bit in unit { bit.plate?.backgroundColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance) }
      }
      _ = place(width: bounds.width, apply: true)
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }

  /// A source: its icon (20 pt in a 23 pt box; a browser's own icon in a 27 pt box, `appIconBox`) on its plate; its name
  /// in a tooltip and for VoiceOver.
  final class SourceButton: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    let source: Source
    private let app: AppState
    private let icon: IconSpec
    private let box: CGFloat
    private weak var cache: CommandImageCache?
    private let glyph = StillLayer()
    var tap: (() -> Void)?
    var chosen = false { didSet { if chosen != oldValue { needsLayout = true } } }
    /// The theme's accent, set by the row (`layout()` reads no palette).
    var accent: NSColor { didSet { if accent != oldValue { needsLayout = true } } }
    private var hovered = false
    /// Chosen and hovered as last laid out: only a change of them eases the plate (0.1 s ease-in-out).
    private var shownState: (chosen: Bool, hovered: Bool)?
    private var tooltip: ToolTip?
    private var tracking: NSTrackingArea?
    /// An app icon still loading: drawn again once it's there (`IconGlyph` reads the cache as it renders).
    private var imageObservation: StateObservation?

    init(app: AppState, source: Source, icon: IconSpec, box: CGFloat, cache: CommandImageCache?, accent: NSColor) {
      self.source = source
      self.app = app
      self.icon = icon
      self.box = box
      self.cache = cache
      self.accent = accent
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 7
      layer?.cornerCurve = .continuous
      layer?.addSublayer(glyph)
      let name = switch source {
      case .safari: "Safari & Passwords app"
      case .sigmaos: "SigmaOS"
      default: source.rawValue.capitalized
      }
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(name)
      tooltip = ToolTip(on: self, app: app, text: { name })
      if case .image(let url, _) = icon, let cache {
        imageObservation = StateObservation(value: { [weak cache] in cache?.image(for: url) }, changed: { [weak self] _ in self?.needsLayout = true })
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovered = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovered = false; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { tap?() }
    }
    override func accessibilityPerformPress() -> Bool { tap?(); return true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let fill = chosen ? accent.opacity(0.3) : hovered ? accent.opacity(0.1) : NSColor.clear
      // Only when the choice or the hover changed: a theme switch, a new accent or any other layout gives the new color
      // at once, as does the first layout.
      let changed = shownState.map { $0.chosen != chosen || $0.hovered != hovered } ?? false
      shownState = (chosen, hovered)
      LayerMotion.replace(layer!, "backgroundColor", to: fill.cgColor(in: appearance),
                              animation: changed ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil)
      if let drawn = IconGlyph.draw(icon, .init(color: nil, fontSize: 20, size: box, height: box), cache: cache, offline: false,
                                        appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        drawn.apply(to: glyph)
        glyph.contentsScale = window?.backingScaleFactor ?? 2
        glyph.frame = drawn.frame.offsetBy(dx: (bounds.width - box) / 2, dy: (bounds.height - box) / 2)
      }
    }
  }
}

// MARK: - Cards and addresses

/// A card as Dew shows it without its number (`CardFace`): the card symbol (20 pt, accent), 10 pt, its name (semibold) and
/// "name · Expires MM/YY" (caption, secondary) 2 pt under it; 10 pt in, on the panel color a step up at 70 % (r8).
@MainActor
final class CardFace: NSView {
  private let app: AppState
  private let symbol = StillLayer()
  private let name = wrappingLabel("", lines: 1)
  private let details = wrappingLabel("", size: 10, color: .secondaryLabelColor, lines: 1)
  /// The theme's colors, read by `paletteObservation` (not in `layout()`).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState, card: SavedCard, nameOnCard: String) {
    self.app = app
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
    layer?.addSublayer(symbol)
    name.stringValue = card.displayName
    DewType.track(name, 13, weight: .semibold)
    details.stringValue = [nameOnCard, card.expiry.isEmpty ? "" : "Expires \(card.expiry)"].filter { !$0.isEmpty }.joined(separator: " · ")
    details.isHidden = details.stringValue.isEmpty
    addSubview(name)
    addSubview(details)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var textHeight: CGFloat {
    ceil(name.intrinsicContentSize.height) + (details.isHidden ? 0 : 2 + ceil(details.intrinsicContentSize.height))
  }

  override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: 20 + max(textHeight, 24)) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = colors.background.highlighted(.low).opacity(0.7).cgColor(in: appearance)
    var x: CGFloat = 10
    if let image = SymbolImages.image("creditcard.fill", pointSize: 20, color: colors.accent, appearance: appearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: symbol)
      symbol.frame = CGRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
      x += image.size.width + 10
    }
    var y = (bounds.height - textHeight) / 2
    let n = name.intrinsicContentSize
    name.frame = CGRect(x: x - 2, y: y, width: min(n.width, bounds.width - x - 10 + 4), height: ceil(n.height))
    y += ceil(n.height) + 2
    let d = details.intrinsicContentSize
    details.frame = CGRect(x: x - 2, y: y, width: min(d.width, bounds.width - x - 10 + 4), height: ceil(d.height))
  }
}

/// `SaveCardModalView`: "Save card?" / "Update card?" with the card as lists show it and an optional nickname; "Save card" /
/// "Not now". It follows the page's pending card (another submit replaces it while it shows; the nickname keeps what was
/// typed); a prompt whose page is gone shows nothing and closes.
@MainActor
final class SaveCardModal: SizedModal {
  private var host: ModalCardHost?
  override var promptCard: PromptCard? { host?.card }
  private var watch: StateObservation?
  private var nickname: ModalField?
  private var face: SwapSlot?
  /// `@State nickname`: nil until the person types (the pending card's own shows until then).
  private var typed = false

  init(app: AppState, system: AutofillSystem?, tabID: UUID) {
    super.init(frame: .zero)
    guard let system, let pending = system.controller.pendingCardSaves[tabID] else {
      DispatchQueue.main.async {
        if system?.env?.modals.modal == .saveCardDetails(tabID: tabID) { system?.env?.modals.dismiss() }
      }
      return
    }
    let nickname = ModalField(app: app, placeholder: "Nickname (optional)", inset: CGSize(width: 8, height: 6))
    nickname.value = pending.card.nickname
    nickname.onEdit = { [weak self] in self?.typed = true }
    self.nickname = nickname
    let face = SwapSlot(CardFace(app: app, card: pending.card, nameOnCard: pending.secret.nameOnCard))
    self.face = face
    let content = VerticalStack([face, nickname], spacing: 8)
    let host = ModalCardHost(app: app, identifier: "modal.dialog", content: content) {
      let pending = system.controller.pendingCardSaves[tabID]
      let update = pending?.isUpdate ?? false
      let verb = update ? "Update" : "Save"
      return ModalCardHost.Spec(title: "\(verb) card?", icon: .symbol("creditcard.fill"),
                                 text: update ? "Update your saved card with the new details?"
                                   : "Save this card to fill it in at checkout? Dew asks for Touch ID first. The security code is never saved.",
                                 buttons: [
                                   PromptCard.Button(title: "\(verb) card", role: .mainAction) {
                                     // Then "Save address?" when the same checkout brought a new one (`answerCardPrompt`).
                                     system.answerCardPrompt(tabID: tabID, save: true, nickname: nickname.value)
                                   },
                                   PromptCard.Button(title: "Not now", role: .cancelAction) {
                                     system.answerCardPrompt(tabID: tabID, save: false, nickname: nickname.value)
                                   },
                                 ], keyRowAlways: false)
    }
    addSubview(host)
    self.host = host
    watch = StateObservation(read: { _ = system.controller.pendingCardSaves[tabID] }, changed: { [weak self] _ in
      guard let pending = system.controller.pendingCardSaves[tabID] else {
        // The page went away while it asked: nothing to save. Guard on modal identity so answering the card prompt
        // and immediately presenting `.saveAddress(tabID:)` does not get dismissed by this outgoing modal's watch.
        if system.env?.modals.modal == .saveCardDetails(tabID: tabID) { system.env?.modals.dismiss() }
        return
      }
      self?.show(pending, app: app)
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func show(_ pending: AutofillController.PendingCardSave, app: AppState) {
    face?.replace(with: CardFace(app: app, card: pending.card, nameOnCard: pending.secret.nameOnCard))
    if let nickname, !typed { nickname.value = pending.card.nickname }
    sizeChanged()
  }

  override var fittingSize: NSSize { host?.fittingSize ?? NSSize(width: PromptCard.width, height: 1) }

  override func layout() {
    super.layout()
    host?.frame = bounds
  }
}

/// `SaveAddressModalView`: "Save address?" / "Update address?" with the address the page sent (as on an envelope, callout,
/// secondary, centered, 2 pt apart, two lines each at most), and "Save address" / "Not now". It follows the page's pending
/// address; a prompt whose page is gone shows nothing and closes.
@MainActor
final class SaveAddressModal: SizedModal {
  private var host: ModalCardHost?
  override var promptCard: PromptCard? { host?.card }
  private var watch: StateObservation?
  private var lines: SwapSlot?

  init(app: AppState, system: AutofillSystem?, tabID: UUID) {
    super.init(frame: .zero)
    guard let system, let pending = system.controller.pendingSaves[tabID] else {
      DispatchQueue.main.async {
        if system?.env?.modals.modal == .saveAddress(tabID: tabID) { system?.env?.modals.dismiss() }
      }
      return
    }
    let lines = SwapSlot(Self.linesView(pending.address))
    self.lines = lines
    let host = ModalCardHost(app: app, identifier: "modal.dialog", content: lines) {
      let update = system.controller.pendingSaves[tabID]?.isUpdate ?? false
      let verb = update ? "Update" : "Save"
      return ModalCardHost.Spec(title: "\(verb) address?", icon: .symbol("house.fill"),
                                 text: update ? "Update your saved address with what you entered?" : "Save this address to fill it in next time?",
                                 buttons: [
                                   PromptCard.Button(title: "\(verb) address", role: .mainAction) {
                                     system.answerAddressPrompt(tabID: tabID, save: true)
                                   },
                                   PromptCard.Button(title: "Not now", role: .cancelAction) {
                                     system.answerAddressPrompt(tabID: tabID, save: false)
                                   },
                                 ], keyRowAlways: false)
    }
    addSubview(host)
    self.host = host
    watch = StateObservation(read: { _ = system.controller.pendingSaves[tabID] }, changed: { [weak self] _ in
      guard let pending = system.controller.pendingSaves[tabID] else {
        if system.env?.modals.modal == .saveAddress(tabID: tabID) { system.env?.modals.dismiss() }
        return
      }
      self?.lines?.replace(with: Self.linesView(pending.address))
      self?.sizeChanged()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private static func linesView(_ address: SavedAddress) -> NSView {
    // Verbatim: an email isn't turned into a link.
    VerticalStack(lines(address).map { wrappingLabel($0, size: 12, color: .secondaryLabelColor, alignment: .center, lines: 2) },
                spacing: 2)
  }

  /// The address as it's written on an envelope (name, company, street lines, "City, Region Postcode", country), then
  /// phone and email.
  static func lines(_ address: SavedAddress) -> [String] {
    let a = address.trimmed
    let place = [[a.city, a.region].filter { !$0.isEmpty }.joined(separator: ", "), a.postcode].filter { !$0.isEmpty }.joined(separator: " ")
    return ([a.fullName, a.company] + a.streetLines + [place, a.country, a.phone, a.email]).filter { !$0.isEmpty }
  }

  override var fittingSize: NSSize { host?.fittingSize ?? NSSize(width: PromptCard.width, height: 1) }

  override func layout() {
    super.layout()
    host?.frame = bounds
  }
}

/// A slot whose one view can be replaced, sized as that view (a part of a card that follows its state).
@MainActor
final class SwapSlot: NSView {
  private(set) var inner: NSView

  init(_ inner: NSView) {
    self.inner = inner
    super.init(frame: .zero)
    addSubview(inner)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func replace(with view: NSView) {
    inner.removeFromSuperview()
    inner = view
    addSubview(view)
    needsLayout = true
    superview?.needsLayout = true
  }

  override var fittingSize: NSSize { inner.fittingSize }

  override func layout() {
    super.layout()
    inner.frame = bounds
  }
}

/// `AddCardModalView`: number, name on card, expiry and nickname (6 pt apart, the last two side by side); a problem in
/// red (caption) under them. Saved on this Mac; the security code isn't asked.
@MainActor
final class AddCardModal: SizedModal {
  private let system: AutofillSystem?
  private let number: ModalField
  private let name: ModalField
  private let expiry: ModalField
  private let nickname: ModalField
  private let error = wrappingLabel("", size: 10, color: .mildDanger)
  private var card: PromptCard!
  override var promptCard: PromptCard? { card }

  init(app: AppState, system: AutofillSystem?) {
    self.system = system
    let inset = CGSize(width: 8, height: 6)
    number = ModalField(app: app, placeholder: "Card number", inset: inset)
    name = ModalField(app: app, placeholder: "Name on card", inset: inset)
    expiry = ModalField(app: app, placeholder: "MM/YY", inset: inset)
    nickname = ModalField(app: app, placeholder: "Nickname (optional)", inset: inset)
    super.init(frame: .zero)
    error.isHidden = true
    let pair = EqualWidthRow([expiry, nickname], spacing: 6)
    let content = VerticalStack([number, name, pair, error], spacing: 6)
    for field in [number, name, expiry, nickname] { field.onSubmit = { [weak self] in self?.save() } }
    card = PromptCard(app: app, title: "Add a card", iconSpec: .symbol("creditcard.fill"),
                          text: "Dew fills it in at checkout after Touch ID. It stays on this Mac, and the security code is never saved.",
                          buttons: [PromptCard.Button(title: "Save card", role: .mainAction) { [weak self] in self?.save() },
                                    PromptCard.Button(title: "Cancel", role: .cancelAction) { system?.env?.modals.dismiss() }],
                          content: content, keyRowAlways: false, identifier: "modal.dialog")
    addSubview(card)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func fail(_ text: String) {
    error.stringValue = text
    error.isHidden = false
    card.needsLayout = true
    sizeChanged()
  }

  private func save() {
    guard let system else { return }
    let secret = CardSecret(number: number.value, nameOnCard: name.value)
    guard CardNumber.isValid(secret.number) else { fail("Check the card number"); return }
    let parsed = expiry.value.trimmingCharacters(in: .whitespaces).isEmpty ? (month: 0, year: 0) : CardExpiry.parse(expiry.value)
    guard let parsed else { fail("Expiry as MM/YY"); return }
    let card = SavedCard(number: secret.number, nickname: nickname.value, expMonth: parsed.month, expYear: parsed.year)
    if let failure = system.save(card, secret: secret) { fail(failure); return }
    system.passwords?.context.showToast(ToastRequest(title: "Card saved", subtitle: card.displayName, icon: "creditcard.fill", sentiment: .positive))
    system.env?.modals.dismiss()
  }

  override var fittingSize: NSSize { card.fittingSize }

  override func layout() {
    super.layout()
    card.frame = bounds
  }
}

/// Views side by side at equal widths, `spacing` apart, as tall as the tallest.
@MainActor
final class EqualWidthRow: NSView {
  private let items: [NSView]
  private let spacing: CGFloat

  init(_ items: [NSView], spacing: CGFloat) {
    self.items = items
    self.spacing = spacing
    super.init(frame: .zero)
    for item in items { addSubview(item) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var rowHeight: CGFloat {
    items.map { ($0 as? ModalField)?.height ?? $0.fittingSize.height }.max() ?? 0
  }

  override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: rowHeight) }

  override func layout() {
    super.layout()
    let w = (bounds.width - spacing * CGFloat(max(0, items.count - 1))) / CGFloat(max(1, items.count))
    for (index, item) in items.enumerated() {
      item.frame = CGRect(x: CGFloat(index) * (w + spacing), y: 0, width: w, height: bounds.height)
    }
  }
}
