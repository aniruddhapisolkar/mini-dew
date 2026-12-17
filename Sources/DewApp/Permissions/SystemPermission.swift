import AVFoundation
import AppKit
import CoreGraphics
import DewCore

/// A macOS privacy switch that lives in System Settings › Privacy & Security, and what the permission guide
/// (`PermissionGuide`) needs to know about it: the pane, whether its list takes Dew dragged in, how a grant shows, and
/// whether it needs Dew reopened.
enum SystemPermission: Hashable {
  case camera
  case microphone
  /// Screen & System Audio Recording (a site sharing the screen).
  case screenRecording
  /// Full Disk Access (Safari's data).
  case fullDiskAccess
  /// Accessibility.
  case accessibility
  /// Files & Folders: another browser's data, the switch named `appName` under Dew.
  case filesAndFolders(appName: String)

  enum Status: Equatable {
    case granted
    /// macOS hasn't asked yet: asking brings its own prompt, no System Settings needed (camera, microphone).
    case notDetermined
    case denied
    /// Turned off by the Mac's administrator (a managed Mac, Screen Time): nothing the user can switch.
    case restricted
    /// Can't be read without asking (Files & Folders: every turned-down read can bring a macOS notice).
    case unknown
  }

  /// The pane's name in System Settings › Privacy & Security.
  var paneName: String {
    switch self {
    case .camera: return "Camera"
    case .microphone: return "Microphone"
    case .screenRecording: return "Screen & System Audio Recording"
    case .fullDiskAccess: return "Full Disk Access"
    case .accessibility: return "Accessibility"
    case .filesAndFolders: return "Files & Folders"
    }
  }

  /// System Settings on this pane (`x-apple.systempreferences:` with the Privacy & Security extension's anchor, the
  /// form macOS 13 and later open directly).
  var settingsURL: URL {
    let anchor: String
    switch self {
    case .camera: anchor = "Privacy_Camera"
    case .microphone: anchor = "Privacy_Microphone"
    case .screenRecording: anchor = "Privacy_ScreenCapture"
    case .fullDiskAccess: anchor = "Privacy_AllFiles"
    case .accessibility: anchor = "Privacy_Accessibility"
    case .filesAndFolders: anchor = "Privacy_FilesAndFolders"
    }
    return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)")!
  }

  /// The pane's list takes an app dragged in (it has a + under it): Dew may not be listed yet (Full Disk Access never
  /// lists an app by itself; Screen Recording and Accessibility only once the app asked). Camera, Microphone and Files & Folders list only
  /// apps that asked, each with its switch.
  var acceptsDrop: Bool {
    switch self {
    case .fullDiskAccess, .screenRecording, .accessibility: return true
    case .camera, .microphone, .filesAndFolders: return false
    }
  }

  /// A grant reaches Dew only once it's reopened: macOS reads Screen Recording once per process (and offers "Quit &
  /// Reopen" itself as the switch goes on).
  var grantNeedsRelaunch: Bool { self == .screenRecording }

  /// macOS may offer its own "Quit & Reopen" as the switch goes on (and quit Dew itself if chosen): what goes on after
  /// is kept from the start.
  var macOSMayRelaunch: Bool { self == .screenRecording || self == .fullDiskAccess }

  /// macOS offers its own "Quit & Reopen" as the switch goes on though Dew already has it (Full Disk Access: Safari's
  /// folder reads at once): the strip says to click Later instead (`PermissionGuide.asksForLater`).
  var macOSOffersNeedlessReopen: Bool { self == .fullDiskAccess }

  /// Whether a grant can be seen without asking or reading something macOS would turn down with a notice. Files &
  /// Folders can't: Dew tries again when it comes back to the front instead.
  var canPoll: Bool {
    if case .filesAndFolders = self { return false }
    return true
  }

  /// Tests: what `status()` says instead of macOS.
  nonisolated(unsafe) static var statusOverride: [SystemPermission: Status] = [:]

  /// Where things stand now. Never prompts.
  func status() -> Status {
    if let status = Self.statusOverride[self] { return status }
    switch self {
    case .camera: return Self.status(AVCaptureDevice.authorizationStatus(for: .video))
    case .microphone: return Self.status(AVCaptureDevice.authorizationStatus(for: .audio))
    case .screenRecording: return CGPreflightScreenCaptureAccess() ? .granted : .denied
    case .accessibility: return AXIsProcessTrusted() ? .granted : .denied
    case .fullDiskAccess:
      // Every Safari folder there can be read: a folder authorized in the import's open panel opens only itself.
      let folders = BrowserImportLocator().safariFolders(for: Set(ImportBrowser.safari.supportedTypes))
      return !folders.isEmpty && folders.allSatisfy(ImportFileAccess.canList) ? .granted : .denied
    case .filesAndFolders: return .unknown
    }
  }

  private static func status(_ status: AVAuthorizationStatus) -> Status {
    switch status {
    case .authorized: return .granted
    case .notDetermined: return .notDetermined
    case .restricted: return .restricted
    default: return .denied
    }
  }
}
