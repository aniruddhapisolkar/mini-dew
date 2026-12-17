import Foundation

/// What a restart or a quit does to the agents working now (Dew Agent's chats and coding agents' runs), with "Continue
/// agents after restarts" on, as far as known before it: how many carry on by themselves when Dew opens again, how many
/// stay paused (waiting on the person, a question or a step to check, with their Continue), and how many stop (nothing
/// to carry them on from). The update card's Restart and "Quitting Dew?" say it (`AlertCatalog.agentsAfter`).
public struct AgentsAtRestart: Equatable, Sendable {
  public var carryOn: Int
  public var paused: Int
  public var stop: Int

  public init(carryOn: Int = 0, paused: Int = 0, stop: Int = 0) {
    self.carryOn = carryOn; self.paused = paused; self.stop = stop
  }
}
