import AppKit
import Darwin
import Foundation
import Security

/// The Mac's running processes, for `AgentIdentity.resolve`: libproc for the parent, path and start time, the kernel's
/// argument list (`KERN_PROCARGS2`, readable for the user's own processes), the app bundle from the path (LaunchServices'
/// when the kernel gives no path), and the running code's signature.
public struct LiveProcessTable: ProcessTable {
  public init() {}

  public func process(_ pid: Int32) -> ProcessRecord? {
    guard let info = Self.bsdInfo(pid) else { return nil }
    let started = Self.started(info)
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    var identified = Self.identify(path: length > 0 ? String(cString: buffer) : "") { Self.runningApp(pid) }
    if identified.app == nil, let identifier = Self.shortcutsRunner(at: identified.path),
       Self.isApplesOwn(pid, identifier: identifier) {
      identified.app = Self.shortcutsApp
    }
    return ProcessRecord(pid: pid, parent: Int32(info.pbi_ppid), path: identified.path, arguments: Self.arguments(of: pid),
                         started: started, app: identified.app, kernelName: Self.kernelName(info))
  }

  /// The kernel's name for a process (`p_name`, else the shorter `p_comm`): its executable file's name when it started.
  static func kernelName(_ info: proc_bsdinfo) -> String {
    func text<T>(_ field: T) -> String {
      withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    let name = text(info.pbi_name)
    return name.isEmpty ? text(info.pbi_comm) : name
  }

  // MARK: Shortcuts' runners

  /// Shortcuts runs a shortcut's scripts (Run AppleScript, Run Shell Script) in services of its own, which launchd starts:
  /// no app is above them, so they'd be "an unknown program". These are Shortcuts', by
  /// their place on the sealed system volume and Apple's signature with their own identifier, and only these: a service
  /// shared by other apps' work (WebKit's web content, say) is never taken for one app. Each starts for one run and ends
  /// with it, which is what "this session" means for them (`AgentIdentity.sessionIsShortcutRun`). Not
  /// `ShortcutsViewService`: one long-lived copy per user, so a session there would span every later run.
  /// Executable name → signing identifier.
  static let shortcutsRunners: [String: String] = [
    "BackgroundShortcutRunner": "com.apple.WorkflowKit.BackgroundShortcutRunner",
    "ShortcutsMacHelper": "com.apple.WorkflowKit.MacHelper",
  ]
  static let shortcutsServices = "/System/Library/PrivateFrameworks/WorkflowKit.framework/XPCServices/"

  /// The signing identifier the process at `path` must have to be one of Shortcuts' runners: only for exactly a
  /// runner's own executable in WorkflowKit (a copy elsewhere, or anything else in that folder, is none).
  static func shortcutsRunner(at path: String) -> String? {
    guard path.hasPrefix(shortcutsServices) else { return nil }
    let rest = path.dropFirst(shortcutsServices.count)
    return shortcutsRunners.first { rest == "\($0.key).xpc/Contents/MacOS/\($0.key)" }?.value
  }

  /// The Shortcuts app, as its runners are named and granted (`app:com.apple.shortcuts`, the same as the app's own process):
  /// fixed, not read from the app's Info.plist, so the key never falls back to the path.
  static let shortcutsApp = ProcessRecord.AppBundle(path: "/System/Applications/Shortcuts.app", identifier: "com.apple.shortcuts",
                                                    name: "Shortcuts", isRunner: true)

  /// Whether the running process is Apple's own code with that signing identifier, valid now (`anchor apple`: signed by
  /// Apple for macOS itself, not a developer's certificate).
  static func isApplesOwn(_ pid: Int32, identifier: String) -> Bool {
    guard let code = guest(pid) else { return false }
    return satisfies(code, "anchor apple and identifier \"\(identifier)\"")
  }

  /// What LaunchServices knows of a running app (`NSRunningApplication`), never what the process says of itself.
  struct RunningApp: Equatable {
    var bundleURL: URL
    var bundleIdentifier: String?
    var name: String?
    var executableURL: URL?
  }

  static func runningApp(_ pid: Int32) -> RunningApp? {
    guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL else { return nil }
    return RunningApp(bundleURL: bundle, bundleIdentifier: app.bundleIdentifier, name: app.localizedName, executableURL: app.executableURL)
  }

  /// A process's executable and app: from the kernel's path; when that's empty or doesn't lead to an app (on the Mac
  /// host the Dew app itself has now and then come out with no app from it), from LaunchServices' record of the app,
  /// which a tool or a shell doesn't have; with neither path nor record, none, and the process can't be told
  /// (`ProcessRecord.path`). A record whose bundle is no `.app` is none: macOS records a tool that sends Apple events
  /// or uses AppKit too, with its executable as its "bundle" (`/usr/bin/osascript`, Raycast's Node at
  /// `…/NodeJS/…/bin/node` named "Raycast Helper (Extensions)"), and taking it would name that tool, not the app that
  /// ran it.
  static func identify(path: String, running: () -> RunningApp?) -> (path: String, app: ProcessRecord.AppBundle?) {
    if let app = app(containing: path) { return (path, app) }
    guard let running = running(), running.bundleURL.pathExtension.lowercased() == "app" else { return (path, nil) }
    let executable = path.isEmpty ? running.executableURL?.path ?? "" : path
    let bundle = running.bundleURL.path
    let name = running.name ?? ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
    // The bundle on disk when it can be read. When it can't (moved or deleted under the running app), LaunchServices'
    // identifier and name still say which app it is, but only when that's the same bundle: the outermost .app of a
    // helper's executable (Cursor's inside Cursor.app) is another app, whose identity LaunchServices' isn't.
    if let fromPath = app(containing: executable),
       fromPath.identifier != nil || fromPath.path != (bundle as NSString).standardizingPath { return (executable, fromPath) }
    return (executable, ProcessRecord.AppBundle(path: bundle, identifier: running.bundleIdentifier, name: name))
  }

  // MARK: Who signed it

  /// Who signed the process's running code, checked on the process, not its file:
  /// an app replaced on disk after it started (an update) no longer matches what runs, and comes out changed. A process
  /// that isn't the one the walk saw start at `started` (it ended, and another has its pid), before or after the check,
  /// is unverified.
  public func signer(ofProcess pid: Int32, started: TimeInterval) -> CodeSigner {
    let isSame = { Self.bsdInfo(pid).map { abs(Self.started($0) - started) < 0.001 } ?? false }
    guard isSame() else { return .unverified }
    let signer = Self.signer(of: pid)
    return isSame() ? signer : .unverified
  }

  static func signer(of pid: Int32) -> CodeSigner {
    var found: SecCode?
    let lookup = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &found)
    // macOS 26 reads the file at the process's path to find its code, and fails there when the file was replaced (what's
    // there now isn't the running program: errSecCSBadObjectFormat) or deleted (ENOENT); macOS 27 finds the code and
    // its check says changed. Either way it's an app updated on disk under it.
    guard lookup == errSecSuccess, let code = found else { return Self.fileChanged(lookup) ? .changed : .unverified }
    switch SecCodeCheckValidity(code, [], nil) {
    case errSecSuccess: break
    case let status where fileChanged(status): return .changed
    default: return .unverified
    }
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let info = info as? [String: Any], let identifier = info[kSecCodeInfoIdentifier as String] as? String,
          isSigningIdentifier(identifier) else { return .unverified }
    // What the signature says, then checked on the code that runs: its identifier, and macOS's anchor or a certificate
    // Apple issued to the team it names.
    if satisfies(code, "anchor apple and identifier \"\(identifier)\"") { return .apple(identifier: identifier) }
    guard let team = info[kSecCodeInfoTeamIdentifier as String] as? String, isTeamIdentifier(team),
          satisfies(code, "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\"")
    else { return .unverified }
    let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
    return .developer(team: team, identifier: identifier, name: developerName(leaf.flatMap { SecCertificateCopySubjectSummary($0) as String? }))
  }

  /// A team identifier as Apple issues them (ten capitals and digits): anything else never goes into a requirement.
  static func isTeamIdentifier(_ team: String) -> Bool {
    team.count == 10 && team.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
  }

  /// A signing identifier that can go into a requirement as it is: letters, digits, `.`, `-` and `_` ("com.apple.Terminal",
  /// "codex-code-mode-host").
  static func isSigningIdentifier(_ identifier: String) -> Bool {
    !identifier.isEmpty && identifier.count <= 255
      && identifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
  }

  /// The developer a signing certificate names: "Developer ID Application: JANE APPLESEED (ABCDE12345)" is "Jane
  /// Appleseed" (a name in capitals is set in words' case; an email is left alone). An App Store certificate ("Apple
  /// Mac OS Application Signing") names none.
  static func developerName(_ summary: String?) -> String? {
    guard let summary, let colon = summary.range(of: ": ") else { return nil }
    var name = summary[colon.upperBound...]
    if let team = name.range(of: " (", options: .backwards) { name = name[..<team.lowerBound] }
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return nil }
    return trimmed == trimmed.uppercased() && !trimmed.contains("@") ? trimmed.capitalized : trimmed
  }

  /// The running code of a process.
  static func guest(_ pid: Int32) -> SecCode? {
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess else { return nil }
    return code
  }

  /// Whether a code signing status says the process's file isn't what runs any more: changed, gone, or something else
  /// in its place. `ENOENT` comes as Security's POSIX range (100000 + errno).
  static func fileChanged(_ status: OSStatus) -> Bool {
    [OSStatus(errSecCSStaticCodeChanged), OSStatus(errSecCSStaticCodeNotFound), OSStatus(errSecCSBadObjectFormat),
     OSStatus(100_000 + ENOENT)].contains(status)
  }

  /// Whether running code is valid now and meets a code requirement (`csreq` syntax).
  static func satisfies(_ code: SecCode, _ requirement: String) -> Bool {
    var compiled: SecRequirement?
    guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled else { return false }
    return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
  }

  static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
  }

  static func started(_ info: proc_bsdinfo) -> TimeInterval {
    TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
  }

  /// `argv` from the kernel: argc, the executable's path, padding, then the arguments, each ending in a NUL.
  static func arguments(of pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return [] }
    let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    var index = MemoryLayout<Int32>.size
    while index < size, bytes[index] != 0 { index += 1 }  // the executable's path
    while index < size, bytes[index] == 0 { index += 1 }  // padding
    var arguments: [String] = []
    while index < size, arguments.count < argc {
      let start = index
      while index < size, bytes[index] != 0 { index += 1 }
      arguments.append(String(decoding: bytes[start..<index], as: UTF8.self))
      index += 1
    }
    return arguments
  }

  /// The app an executable runs as: the outermost `.app` in its path, when the executable is an app's own (in an
  /// `.app/Contents/MacOS/`, which takes in helper apps such as `Cursor Helper (Plugin).app` inside Cursor's). A tool
  /// that an app carries elsewhere (`Dew.app/Contents/Helpers/dew`, a CLI in `Contents/Resources`) isn't the app
  /// running: what ran it is.
  static func app(containing path: String) -> ProcessRecord.AppBundle? {
    let path = (path as NSString).standardizingPath
    guard let executable = path.range(of: ".app/Contents/MacOS/", options: .backwards),
          !path[executable.upperBound...].contains("/"), let range = path.range(of: ".app/") else { return nil }
    let appPath = String(path[..<range.lowerBound]) + ".app"
    let bundle = Bundle(path: appPath)
    let info = bundle?.infoDictionary
    let name = info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String
      ?? ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
    return ProcessRecord.AppBundle(path: appPath, identifier: bundle?.bundleIdentifier, name: name)
  }
}
