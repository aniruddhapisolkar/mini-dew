import AppKit
import DewCore

/// `.autoSyncPreferences` (Modals/Views/AutoSyncPreferencesModalView.swift's `AutoSyncPreferencesModalView`, in AppKit): the
/// wide dialog "Auto-sync preferences" with the auto-sync tiles (20 pt out past its sides), preselected with Workspaces &
/// Pages and Cookies while auto-sync is off; the main button says what it will do ("Turn on auto-sync", "Save
/// preferences", "Turn off auto-sync", or "Click an option to edit preferences" while nothing changed, then in the cancel
/// look) and saves with the toast; turning it on while signed out asks to sign in.
@MainActor
final class AutoSyncModal: NSView {
  private let app: AppState
  private let env: CommandEnvironment
  private var selection: AutoSyncOptions?
  private var dialog: WideDialog?

  init(app: AppState, env: CommandEnvironment) {
    self.app = app
    self.env = env
    super.init(frame: .zero)
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { dialog?.fittingSize ?? .zero }

  /// `AutoSyncPreferencesModalView.mainButtonTitle`.
  static func mainButtonTitle(_ value: AutoSyncOptions, current: AutoSyncOptions) -> String {
    guard value != current else { return "Click an option to edit preferences" }
    if value.isEmpty { return "Turn off auto-sync" }
    return current.isEmpty ? "Turn on auto-sync" : "Save preferences"
  }

  /// The dialog for the current choice (its main button's words and look follow it).
  private func rebuild() {
    let sync = env.backend?.sync
    let current = sync?.autoSync ?? []
    let value = selection ?? (current.isEmpty ? [.session, .cookies] : current)
    let env = self.env
    let tiles = AutoSyncGrid(app: app, selection: value, idPrefix: "autoSync.tile") { [weak self] picked in
      self?.selection = picked
      self?.rebuild()
    }
    // `AutoSyncGrid` as this card lays it out: no row padding, columns 8 pt apart (the 10 pt spacing is the rows'):
    // with the grid's own, the tiles were 166 pt, not 177, and the card 20 pt taller.
    tiles.padding = .zero
    tiles.columnSpacing = 8
    let grid = GridContent(grid: tiles)
    // Nothing changed: the main answer wears Cancel's gray, but stays the main (rightmost) and Esc stays Cancel's.
    let buttons = [
      PromptCard.Button(title: Self.mainButtonTitle(value, current: current), role: value == current ? .cancelAction : .mainAction,
                        shortcutEnabled: value != current) {
        sync?.setAutoSync(value, showNotification: true, chosen: true)
        if !value.isEmpty, env.backend?.account.isSignedIn == false {
          env.backend?.askToSignIn(for: .sync)
        } else {
          env.modals.dismiss()
        }
      },
      PromptCard.Button(title: "Cancel", role: .cancelAction) { env.modals.dismiss() },
    ]
    let new = WideDialog(app: app, title: "Auto-sync preferences", iconSpec: .symbol("arrow.clockwise.icloud.fill"),
                             text: "Dew keeps these in sync on every Mac:", buttons: buttons, content: grid, identifier: "modal.autoSync")
    dialog?.removeFromSuperview()
    addSubview(new)
    dialog = new
    needsLayout = true
    superview?.needsLayout = true
  }

  override func layout() {
    super.layout()
    dialog?.frame = bounds
  }

  /// `AutoSyncGrid(…).padding(.horizontal, -20)`: the tiles 20 pt past the dialog's text on each side.
  final class GridContent: NSView, DialogContent {
    private let grid: AutoSyncGrid

    init(grid: AutoSyncGrid) {
      self.grid = grid
      super.init(frame: .zero)
      addSubview(grid)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat { min(grid.height(width: width + 40), available) }

    override func layout() {
      super.layout()
      grid.frame = CGRect(x: -20, y: 0, width: bounds.width + 40, height: bounds.height)
    }
  }
}
