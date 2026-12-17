import Foundation

/// Dew's error card as agents meet it: a page, Peek or pop-up whose load failed shows the card
/// (`ErrorPageContent`: no internet, a host that doesn't resolve, a refused connection…, and the certificate warning)
/// and nothing else, on both engines. A WebKit page's failed load never commits, so the site that was
/// there is still running under the card (`TabRuntime.errorCard(shownBy:)`); a Chromium page's is Chromium's own
/// committed error page, not Dew's card. So every `dew` command that would read the page gets this readout instead
/// (`text`, `html`, `snapshot`, `elements`), every one that would run something in it or send it input is refused
/// (`refusal`), and a page screenshot draws the card. Its buttons are commands: Try Again is `dew reload`, Go Back
/// `dew back`, Edit Link `dew navigate`; a certificate warning is answered with `dew dialog` (accept: Continue anyway;
/// dismiss: Go back).
public struct AgentErrorCard: Equatable, Sendable {
  public let error: LoadError
  /// A navigation away from the card has started and its page hasn't committed yet. On WebKit the site from before the
  /// card is still under it, hidden, until the next page commits; on Chromium the error page is. Neither is for an
  /// agent: it waits for the next page.
  public let leaving: Bool
  /// The card still shows while its page loads again (Continue anyway, Try Again, a reload, the card's own retries): its
  /// answer is under way, so it's waited for, not given again (a second Continue anyway restarts the load).
  public let loading: Bool

  public init(error: LoadError, leaving: Bool = false, loading: Bool = false) {
    self.error = error
    self.leaving = leaving
    self.loading = loading
  }

  /// Dew shows its card for `error`: any load error but ERR_ABORTED (`TabRuntime` keeps that one out of the page's load
  /// state, and `ErrorPageContent.make` has no card for it).
  public static func shows(_ error: LoadError?) -> Bool {
    guard let error else { return false }
    return error.code != ErrorPageContent.NetError.aborted
  }

  /// A certificate warning: its own readout and `dew dialog`'s answers.
  public var isCertificate: Bool { ErrorPageContent.NetError.certErrors.contains(error.code) }
  /// `dew console` and `dew network` are refused under a certificate warning only. Under Dew's other
  /// cards they read Dew's own record of the page's logs (Chromium's: its own error page at the failed address, nothing
  /// hidden), the failed load's included.
  public var refusesLogs: Bool { isCertificate }
  public var url: URL? { error.failedURL }
  public var host: String { url?.host().flatMap { $0.isEmpty ? nil : $0 } ?? "this site" }

  /// What the card is called in `dew`'s words.
  private var name: String { isCertificate ? "a certificate warning" : "Dew's error card" }

  /// Why a command that runs in the page or sends it input did nothing.
  public var refusal: String {
    if leaving {
      return "the page is leaving \(name) for \(host) and its next page hasn't loaded yet, so nothing was done: "
        + "dew wait, then try again"
    }
    if loading {
      return "the page shows \(name) for \(host) and is loading it again "
        + "(\(isCertificate ? "Continue anyway or a reload" : "Try Again, a reload or the card's own retry")), so "
        + "nothing was done: dew wait, then try again"
    }
    if isCertificate {
      return "the page shows a certificate warning for \(host), so nothing was done: answer it with dew dialog "
        + "(dismiss is Go back, accept is Continue anyway)"
    }
    let content = ErrorPageContent.make(code: error.code, url: url, canGoBack: true, seed: Self.seed)
    let title = content.map { " (\($0.title))" } ?? ""
    let way: String
    switch content?.action {
    case .goBack?: way = "dew back goes back (dew navigate <url> with nowhere to go back to)"
    case .editURL?: way = "dew navigate <url> loads another address"
    default: way = "dew reload tries again"
    }
    return "the page shows Dew's error card for \(host)\(title), so nothing was done: \(way)"
  }

  /// The card's random words (an icon, "a myth" or "real") come from a seed of the card's own; a readout always uses this
  /// one, so its title may name another word than the card on screen.
  static let seed: UInt64 = 0

  /// What the card offers besides its own button, as the app draws it.
  public struct Extras: Equatable, Sendable {
    /// A refused local page's card in place of the usual one (`LocalProjectCopy.refused`): its title and text, and, with
    /// a project, its buttons: Start (and Copy), the server Dew started (Show log or Start again), or Open in Terminal (and
    /// Copy).
    public var local: LocalProjectCopy.Refused?
    /// A WebKit page's card offers Open in Chromium (`WebKitRouting.offersChromium`).
    public var offersChromium: Bool
    /// The card retries by itself while it's on screen (`ErrorAutoRetry.retries`).
    public var retriesByItself: Bool
    /// A page's own card (not a Peek's or pop-up's), which offers the game where it does: with no internet, for a page
    /// that comes back by itself (`RaccoonGame.replacesTryAgain`), Catch the Raccoon in Try Again's place and the game's
    /// raccoon in the icon's. A sent form keeps Try Again.
    public var offersGame: Bool
    /// The page's logs can be read (`dew console`, `dew network`: a page with DevTools, Chromium's).
    public var logsReadable: Bool

    public init(local: LocalProjectCopy.Refused? = nil, offersChromium: Bool = false, retriesByItself: Bool = false,
                offersGame: Bool = false, logsReadable: Bool = false) {
      self.local = local
      self.offersGame = offersGame
      self.logsReadable = logsReadable
      self.offersChromium = offersChromium
      self.retriesByItself = retriesByItself
    }
  }

  /// What a read gets: the card as the person sees it, its address and error, and its ways out as `dew` commands.
  /// `canGoBack`: the page has somewhere to go back to (a Peek or pop-up always does: Go back closes it). `noWayPast`:
  /// a certificate warning's host only allows secure connections, so there's no Continue anyway. `personOnly`: the agent
  /// asking can't go past a certificate warning (`dew mcp`'s agent tool), so Continue anyway is the person's, with no
  /// command.
  public func readout(canGoBack: Bool, noWayPast: Bool, personOnly: Bool = false, extras: Extras = Extras()) -> Readout {
    // The card offers the game (its raccoon, and its button): any no-internet page's own card. In Try Again's place only
    // for a page that comes back by itself (`game`); a sent form's card keeps Try Again, the game's button under it.
    let offersGame = extras.offersGame && extras.local == nil && RaccoonGame.offered(code: error.code)
    let game = offersGame && RaccoonGame.replacesTryAgain(error)
    let content = ErrorPageContent.make(code: error.code, url: url, canGoBack: canGoBack, seed: Self.seed, noWayPast: noWayPast,
                                        clock: ServerClock.shared.skew(), reloadsByItself: game)
    if isCertificate { return certificateReadout(content, noWayPast: noWayPast, personOnly: personOnly) }
    let local = extras.local
    let title = local?.title ?? content?.title ?? "Something is going on…"
    let text = local?.text ?? content?.text ?? ""
    let wait = Readout.WayOut(button: "Wait", command: "dew wait", note: "Dew is trying again")
    var ways: [Readout.WayOut] = []
    switch content?.action {
    case .goBack?:
      ways.append(.init(button: ErrorPageContent.Action.goBack.rawValue, command: "dew back", note: nil))
    case .editURL?:
      ways.append(.init(button: ErrorPageContent.Action.editURL.rawValue, command: "dew navigate <url>", note: nil))
    case _ where game:
      // The card's button is the game, which is the person's; it has no Try Again, but ⌘R still tries at once.
      ways.append(.init(button: RaccoonGame.playTitle, command: nil, note: "only the person can, in Dew"))
      if !loading {
        ways.append(.init(button: "⌘R", command: "dew reload",
                          note: "no Try Again on the card: Dew tries again by itself once the Mac is back online",
                          onCard: false))
      }
    default:
      if !loading {
        ways.append(.init(button: ErrorPageContent.Action.reload.rawValue, command: "dew reload",
                          note: extras.retriesByItself ? "Dew also tries again by itself while the card is on screen" : nil))
      }
      if offersGame { ways.append(.init(button: RaccoonGame.playTitle, command: nil, note: "only the person can, in Dew")) }
    }
    if loading { ways.insert(wait, at: 0) }
    // The card's own buttons for its project, as `ErrorPageView` draws them; no `dew` command starts a project.
    let personOnly = "only the person can, in Dew"
    let copy = local?.command.map { Readout.WayOut(button: "Copy “\($0)”", command: nil, note: personOnly) }
    switch local?.server {
    case .running?: ways.append(.init(button: "Show log", command: nil, note: personOnly))
    case .ended?: ways.append(.init(button: "Start again", command: nil, note: personOnly))
    case .start?: ways += [.init(button: "Start", command: nil, note: personOnly)] + [copy].compactMap { $0 }
    case nil where local?.folder != nil: ways += [.init(button: "Open in Terminal", command: nil, note: personOnly)] + [copy].compactMap { $0 }
    case nil: break
    }
    if extras.offersChromium {
      ways.append(.init(button: "Open in Chromium", command: nil, note: "only the person can, in Dew"))
    }
    return Readout(kind: .page, icon: local != nil ? "💤" : content?.icon ?? "🧐", title: title, text: text, host: host, url: url,
                   error: error.description, code: error.code, noWayPast: false, waysOut: ways,
                   logsReadable: extras.logsReadable && !refusesLogs, raccoon: offersGame)
  }

  private func certificateReadout(_ content: ErrorPageContent?, noWayPast: Bool, personOnly: Bool) -> Readout {
    let title = content?.title ?? "This connection isn't private"
    let text = content?.text ?? ErrorPageContent.certificateDescription(host: url?.host(), noWayPast: noWayPast)
    var ways: [Readout.WayOut] = []
    switch content?.action {
    case .editURL?:
      ways.append(.init(button: ErrorPageContent.Action.editURL.rawValue, command: "dew navigate <url>",
                        note: "there's no page to go back to"))
    default:
      ways.append(.init(button: ErrorPageContent.Action.backToSafety.rawValue, command: "dew dialog dismiss", note: nil))
    }
    if loading {
      ways.append(.init(button: "Wait", command: "dew wait", note: "Continue anyway or a reload is loading \(host) again"))
    } else if content?.proceed == .continueAnyway {
      ways.append(personOnly
        ? .init(button: ErrorPageContent.Action.continueAnyway.rawValue, command: nil, note: "only the person can, in Dew")
        : .init(button: ErrorPageContent.Action.continueAnyway.rawValue, command: "dew dialog accept",
                note: "the person is asked for your access to \(host) first"))
    }
    return Readout(kind: .certificate, icon: content?.icon ?? "✋", title: title, text: text, host: host, url: url,
                   error: error.description, code: error.code, noWayPast: noWayPast, waysOut: ways)
  }

  public struct Readout: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
      /// A certificate warning: `--json`'s `certificateWarning`.
      case certificate
      /// Any other error card: `--json`'s `errorPage`.
      case page
    }

    public struct WayOut: Equatable, Sendable {
      public let button: String
      /// Nil for a way out only the person can take.
      public let command: String?
      public let note: String?
      /// A button on the card; false for a way only a key or command has (⌘R on the no-internet card), which its picture
      /// leaves out.
      public var onCard = true
    }

    public let kind: Kind
    /// The card's icon, for its picture (`picture(size:…)`).
    public let icon: String
    public let title: String
    public let text: String
    public let host: String
    public let url: URL?
    public let error: String
    public let code: Int
    public let noWayPast: Bool
    public let waysOut: [WayOut]
    /// `dew console` and `dew network` still read the page's logs under it (`refusesLogs`, a page with DevTools).
    public var logsReadable = false
    /// The card shows the game's raccoon in the icon's place (`Extras.offersGame`): its picture draws it.
    public var raccoon = false

    /// `--json`'s key for it.
    public var dataKey: String { kind == .certificate ? "certificateWarning" : "errorPage" }

    /// The readout as `dew` prints it.
    public var lines: String {
      var out = ["\(kind == .certificate ? "certificate warning" : "error page"): \(title)", text]
      if let url { out.append("address: \(url.absoluteString)") }
      out.append("error: \(error)")
      out.append("ways out:")
      for way in waysOut {
        out.append("- \(way.button): " + (way.command.map { "\($0)\(way.note.map { " (\($0))" } ?? "")" } ?? way.note ?? ""))
      }
      if noWayPast { out.append("- no Continue anyway: \(host) only allows secure connections") }
      out.append(kind == .certificate ? "nothing else on the page can be read or used until the warning is answered"
                                      : "nothing else on the page can be read or used until it loads"
                                          + (logsReadable ? " (dew console and dew network still read its logs)" : ""))
      return out.joined(separator: "\n")
    }

    /// What Dew Agent reads in the page's place: the card's title, text and address as the person sees them, without `dew`'s
    /// commands (Dew Agent talks to the person).
    public var forPerson: String {
      ([title, text] + (url.map { ["address: \($0.absoluteString)"] } ?? [])).joined(separator: "\n")
    }

    /// `--json`'s `certificateWarning` / `errorPage`.
    public var data: [String: Any] {
      [
        "title": title, "text": text, "host": host, "url": url?.absoluteString ?? "", "error": error, "code": code,
        "noWayPast": noWayPast,
        "waysOut": waysOut.map { ["button": $0.button, "command": $0.command ?? "", "note": $0.note ?? ""] as [String: String] },
      ]
    }
  }
}
