import DewCore

/// While the agents' switch (`AgentSwitchText`) is off, a Dew that asks (`AgentPermissions.asks`)
/// keeps its socket open only to ask the person "Let Claude Code use Dew?" (`AgentSwitchGate`). No outside agent's
/// request runs until they allow it; Dew Agent's own, from inside Dew, aren't held by the switch.
extension DewCommands {
  /// Nil when the request may run: the switch is on, the request is one Dew answers anyway, it's Dew Agent's, or the
  /// person just allowed it. Otherwise its refusal: exit 4 (off, or Not now) or 8 (not answered yet).
  func admitWhileOff(_ request: DewRequest, caller: AgentIdentity, notice: @escaping @Sendable (String) -> Void) async -> DewResponse? {
    let name = request.argv.first?.lowercased() ?? "help"
    func refused(_ message: String, code: Int32 = 4) -> DewResponse { DewResponse(exitCode: code, stderr: "dew \(name): \(message)") }
    var isOn: Bool { delegate?.services?.preferences.allowCommandLineControl ?? false }
    guard let permissions = delegate?.agentPermissions else { return isOn ? nil : refused(Self.switchIsOffMessage) }
    let signedOut = delegate?.appState?.requiresSignIn == true
    // Dew Agent's own requests (`AgentIdentity.dewAgent`, set only in Dew's process) aren't an outside agent's.
    switch permissions.gate.decide(request.argv, isOn: isOn, asks: permissions.asks, signedOut: signedOut,
                                   dewAgent: AgentPermissions.isDewAgent(caller)) {
    case .run: return nil
    case .refuse(.off): return refused(Self.switchIsOffMessage)
    case .refuse(.notNow): return refused(Self.notNowMessage(waiting: permissions.gate.timeLeftText()))
    // The sign-in card draws no questions (`RootView`); the setup after it does, so that asks.
    case .refuse(.signedOut): return refused("Dew is signed out: sign in in the app first", code: 5)
    case .ask: break
    }
    switch await permissions.askToTurnOn(for: caller, notice: { notice($0) }) {
    case .allowed: return isOn ? nil : refused(Self.switchIsOffMessage)
    case .denied: return refused(Self.notNowMessage(waiting: permissions.gate.timeLeftText()))
    case .closed:
      return refused("""
        the person closed Dew's question without answering, so AI agents stay off. Don't retry: ask them in your chat. \
        Dew won't ask them again for \(permissions.gate.timeLeftText()). \(Self.turnOnInSettings)
        """)
    case .unanswered:
      return refused("""
        Dew asked the person to let AI agents use it and they haven't answered yet. The question stays open in Dew for \
        \(Int(AgentPermissions.openWithoutWaiters / 60)) minutes: ask them to answer it, then try again
        """, code: Self.unansweredCode)
    }
  }

  /// Direct callers to the connections on the current Settings page.
  static var switchIsOffMessage: String {
    "AI agents and the dew command are off in Dew. Let agents control Dew by connecting or resuming them in \(AgentSwitchText.place)"
  }

  /// Where the person turns agents on themselves, said while Dew keeps quiet after a Not now.
  static var turnOnInSettings: String { "They can turn agents on in \(AgentSwitchText.place)" }

  static func notNowMessage(waiting: String) -> String {
    """
    the person said Not now to letting AI agents use Dew. Don't retry: ask them in your chat. Dew won't ask them again \
    for \(waiting). \(turnOnInSettings)
    """
  }
}
