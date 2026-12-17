import DewCore

/// Which web areas dim while the override key is held (`OverrideDimView` draws it, and the app's `OverrideDimView`): both, while holding it is what gives Dew the keys
/// (`CommandEnvironment.overrideGivesDewTheKeys`) and the sidebar is showing. Where Dew has the keys anyway, nothing dims.
enum OverrideDim {
  enum Area { case main, side }

  @MainActor static func dimmed(_ area: Area, env: CommandEnvironment) -> Bool {
    env.overrideGivesDewTheKeys && env.context.chrome.leftPanelShowing
  }
}
