import AppKit

/// The open panel that lets Dew read a folder macOS keeps private (Safari's data, and on macOS 27 Chrome's, Brave's,
/// Edge's and Firefox's data folders: `ImportBrowser.dataFolderIsProtected`): it opens on the
/// folder, its button says "Authorize", and only that folder can be chosen.
/// Choosing it lets Dew read the folder from then on, with no trip to System Settings (tried on macOS 26.7: the
/// grant outlasts relaunches and rebuilds; a parent folder such as `~/Library` opens nothing). macOS keeps that grant on
/// the folder itself (its `com.apple.macl` attribute, which SIP protects), for the bundle id and team: it isn't in TCC,
/// never shows in System Settings, no `tccutil reset` clears it, and Dew can't take it back. It outlasts a restart
/// (Chrome's folder, macOS 27.2). The guide under the panel (`ImportFolderGuide`) says what Authorize does.
@MainActor
enum ImportFolderPanel {
  /// The panel up now, if any.
  private static var current: NSOpenPanel?

  /// Closes the panel up now as if the user chose Cancel (the import it was for stopped).
  static func cancel() { current?.cancel(nil) }

  /// What the panel's guide says (`ImportFolderGuide`): what Authorize does, and which folder of how many.
  struct Prompt {
    /// "Click **Authorize** to import your bookmarks and history", "Click **Authorize** to import from Google Chrome".
    let line: String
    let step: (index: Int, count: Int)?
  }

  /// Shows the panel on `folder`, with the guide docked under it; true once the user chose Authorize on it (whether
  /// macOS then lets Dew read it is for the caller to check).
  static func authorize(_ folder: URL, prompt: Prompt) async -> Bool {
    let panel = NSOpenPanel()
    panel.title = "Choose the folder to import from"
    // The guide says it, in a window of its own: VoiceOver gets the same line from the panel itself.
    panel.message = ""
    let spoken = prompt.line.replacingOccurrences(of: "**", with: "")
    panel.setAccessibilityLabel(spoken)
    panel.setAccessibilityHelp(spoken)
    panel.prompt = "Authorize"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.showsHiddenFiles = false
    panel.directoryURL = folder
    panel.isFloatingPanel = true
    let delegate = OnlyFolder(folder)
    panel.delegate = delegate
    AppActivation.activate()
    current = panel
    let guide = ImportFolderGuide(line: prompt.line, step: prompt.step, palette: PermissionGuide.shared.palette?())
    let response = await withCheckedContinuation { continuation in
      panel.begin { continuation.resume(returning: $0) }
      guide.show(on: panel)
    }
    // However the panel closed: Authorize, Cancel, or `cancel()` as the import went.
    guide.remove()
    if current === panel { current = nil }
    withExtendedLifetime(delegate) {}
    return response == .OK && panel.url.map(delegate.isFolder) == true
  }

  /// Grays out everything but the folder and the folders on the way to it, and turns any other choice down.
  @MainActor private final class OnlyFolder: NSObject, NSOpenSavePanelDelegate {
    let path: String

    init(_ folder: URL) { path = folder.standardizedFileURL.path }

    func isFolder(_ url: URL) -> Bool { url.standardizedFileURL.path == path }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
      let candidate = url.standardizedFileURL.path
      return candidate == path || path.hasPrefix(candidate.hasSuffix("/") ? candidate : candidate + "/")
    }

    func panel(_ sender: Any, validate url: URL) throws {
      guard isFolder(url) else { throw CocoaError(.fileReadNoPermission) }
    }
  }
}
