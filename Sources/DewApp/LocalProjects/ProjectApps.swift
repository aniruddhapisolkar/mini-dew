import AppKit
import CoreImage
import DewCore

/// The editors and terminals a project's card opens its folder in: the ones installed, found by bundle id, the person's
/// last pick first. Opened with `NSWorkspace` (no Automation permission: Dew types nothing into them).
@MainActor
enum ProjectApps {
  struct App: Hashable, Identifiable {
    var bundleID: String
    var name: String
    var url: URL
    var id: String { bundleID }
  }

  static let editorIDs: [(String, String)] = [
    ("com.todesktop.230313mzl4w4u92", "Cursor"), ("com.microsoft.VSCode", "VS Code"), ("com.exafunction.windsurf", "Windsurf"),
    ("dev.zed.Zed", "Zed"), ("com.microsoft.VSCodeInsiders", "VS Code Insiders"), ("com.apple.dt.Xcode", "Xcode"),
    ("com.jetbrains.WebStorm", "WebStorm"), ("com.jetbrains.intellij", "IntelliJ IDEA"), ("com.sublimetext.4", "Sublime Text"),
    ("com.panic.Nova", "Nova"), ("com.barebones.bbedit", "BBEdit"),
  ]
  static let terminalIDs: [(String, String)] = [
    ("com.mitchellh.ghostty", "Ghostty"), ("com.googlecode.iterm2", "iTerm"), ("dev.warp.Warp-Stable", "Warp"),
    ("com.apple.Terminal", "Terminal"),
  ]
  static let editorKey = "localProjects.editor"
  static let terminalKey = "localProjects.terminal"

  private static var cache: [String: [App]] = [:]

  static func installed(_ ids: [(String, String)], kind: String) -> [App] {
    if let hit = cache[kind] { return hit }
    let apps = ids.compactMap { id, name in
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { App(bundleID: id, name: name, url: $0) }
    }
    cache[kind] = apps
    return apps
  }

  /// Look again for installed apps (the card opened).
  static func refresh() { cache = [:] }

  static var editors: [App] { installed(editorIDs, kind: "editors") }
  static var terminals: [App] { installed(terminalIDs, kind: "terminals") }

  /// The person's last pick among `apps`, else the first.
  static func preferred(_ apps: [App], key: String, defaults: UserDefaults) -> App? {
    let last = defaults.string(forKey: key)
    return apps.first { $0.bundleID == last } ?? apps.first
  }

  static func open(_ folder: URL, with app: App, key: String, defaults: UserDefaults) {
    defaults.set(app.bundleID, forKey: key)
    NSWorkspace.shared.open([folder], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
  }

  /// The Mac's address on the local network (Wi-Fi or Ethernet), for "Open on your phone".
  static func networkAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    var found: String?
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let entry = pointer.pointee
      guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            String(cString: entry.ifa_name).hasPrefix("en"), entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
      let text = String(cString: host)
      if text.hasPrefix("169.254.") { continue }
      found = text
      break
    }
    return found
  }

  /// A QR code of `text`, drawn sharp at `size` points.
  static func qrCode(_ text: String, size: CGFloat) -> NSImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scale = (size * 2) / output.extent.width
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let rep = NSCIImageRep(ciImage: scaled)
    let image = NSImage(size: NSSize(width: size, height: size))
    image.addRepresentation(rep)
    return image
  }
}
