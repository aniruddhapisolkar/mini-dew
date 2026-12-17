import AppKit
import DewCore

/// What an agent thread's icon is drawn from, for a view's observation to compare: its rows' and its
/// tab's. The picture is the private side's (`SidebarExtras.threadIcon`).
struct AgentThreadIconLook: Equatable {
  var outside = false
  var agentName = ""
  var working = false
  var lit = false
  /// The app icon picked (`DewMarkImage.pick`), whose mark Dew Agent's threads show: read here, in the view's
  /// observation, so a new pick draws them again.
  var mark = ""

  init() {}

  @MainActor init(_ thread: AgentThread?, lit: Bool) {
    outside = thread?.kind == .outside
    agentName = thread?.agentName ?? ""
    working = thread?.isWorking == true
    self.lit = lit
    mark = thread?.kind == .outside ? "" : DewMarkImage.pick
  }
}
