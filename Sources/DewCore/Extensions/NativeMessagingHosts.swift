import Foundation

/// Makes desktop apps' native messaging hosts (1Password, Bitwarden, Proton Pass, KeePassXC, …) visible to Dew's
/// Chromium. Chromium looks for `<host>.json` only in `<user-data-dir>/NativeMessagingHosts` and its system folder
/// (`/Library/Application Support/Chromium/NativeMessagingHosts`), while desktop apps register only with the browsers
/// they know (Chrome, Edge, Brave, …). `sync()` copies those registrations into Dew's folder, marked as managed,
/// keeps the copies current and removes them once their source goes away. Files it didn't write are never touched.
/// Chromium itself still enforces each manifest's `allowed_origins` and launches the host; whether the desktop app
/// then trusts Dew is up to it (1Password: Settings → Browser → Add Browser).
public struct NativeMessagingHostRegistry: Sendable {
  /// A browser's host folder to import from. Earlier sources win when several register the same host.
  public struct Source: Sendable, Equatable {
    public var name: String
    public var directory: URL

    public init(name: String, directory: URL) {
      self.name = name
      self.directory = directory
    }
  }

  /// A host Dew can register itself when no browser has (its app writes manifests only for browsers it knows,
  /// and only if that browser's data folder exists).
  public struct KnownHost: Sendable, Equatable {
    public var name: String
    public var description: String
    /// Candidate executables, first existing one wins.
    public var executables: [String]
    public var allowedOrigins: [String]

    public init(name: String, description: String, executables: [String], allowedOrigins: [String]) {
      self.name = name
      self.description = description
      self.executables = executables
      self.allowedOrigins = allowedOrigins
    }
  }

  public struct Report: Sendable, Equatable {
    /// Host name → source name, for every managed host now registered (written or already current).
    public var registered: [String: String] = [:]
    public var written: [String] = []
    public var removed: [String] = []
    /// Hosts left alone because Dew's folder has a file Dew didn't write.
    public var userOwned: [String] = []
    /// Host name → why no source could be used (only for hosts not registered at all).
    public var skipped: [String: String] = [:]
    public var errors: [String] = []

    public init() {}
  }

  /// Key added to every manifest Dew writes (Chromium ignores unknown keys); its value names the source file.
  public static let managedKey = "dew_imported_from"
  /// Whether `key` marks a copy as Dew's: `managedKey`, or the key earlier builds marked copies with (by digest,
  /// `EarlierNames.nativeHostImportedFromKey`), rewritten with `managedKey` at the next sync.
  static func isMarkerKey(_ key: String) -> Bool {
    key == managedKey || EarlierNames.matches(key, EarlierNames.nativeHostImportedFromKey)
  }

  /// `<user-data-dir>/NativeMessagingHosts` of Dew's Chromium.
  public var destination: URL
  public var sources: [Source]
  /// Chromium's own system-level folder: hosts registered there already work, so they are not copied.
  public var systemDirectory: URL?
  public var knownHosts: [KnownHost]

  public init(destination: URL, sources: [Source], systemDirectory: URL?, knownHosts: [KnownHost]) {
    self.destination = destination
    self.sources = sources
    self.systemDirectory = systemDirectory
    self.knownHosts = knownHosts
  }

  /// Registry for Dew's Chromium user-data directory with every Chromium-family browser on this Mac as a source.
  public static func standard(chromiumUserDataDirectory: URL, homeDirectory: URL) -> NativeMessagingHostRegistry {
    NativeMessagingHostRegistry(
      destination: chromiumUserDataDirectory.appendingPathComponent("NativeMessagingHosts", isDirectory: true),
      sources: defaultSources(homeDirectory: homeDirectory),
      systemDirectory: URL(fileURLWithPath: "/Library/Application Support/Chromium/NativeMessagingHosts", isDirectory: true),
      knownHosts: [bitwarden(homeDirectory: homeDirectory), protonPass(homeDirectory: homeDirectory)])
  }

  /// Browsers' host folders, Chrome first: desktop apps register there first and keep it current.
  public static func defaultSources(homeDirectory: URL) -> [Source] {
    let user: [(String, String)] = [
      ("Chrome", "Google/Chrome"), ("Chrome Beta", "Google/Chrome Beta"), ("Chrome Dev", "Google/Chrome Dev"),
      ("Chrome Canary", "Google/Chrome Canary"), ("Chromium", "Chromium"), ("Edge", "Microsoft Edge"),
      ("Edge Beta", "Microsoft Edge Beta"), ("Edge Dev", "Microsoft Edge Dev"), ("Edge Canary", "Microsoft Edge Canary"),
      ("Brave", "BraveSoftware/Brave-Browser"), ("Vivaldi", "Vivaldi"), ("Arc", "Arc/User Data"), ("Helium", "net.imput.helium"),
    ]
    let support = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
    let system: [(String, String)] = [
      ("Chrome (all users)", "/Library/Google/Chrome/NativeMessagingHosts"),
      ("Edge (all users)", "/Library/Microsoft/Edge/NativeMessagingHosts"),
    ]
    return user.map { Source(name: $0.0, directory: support.appendingPathComponent($0.1, isDirectory: true).appendingPathComponent("NativeMessagingHosts", isDirectory: true)) }
      + system.map { Source(name: $0.0, directory: URL(fileURLWithPath: $0.1, isDirectory: true)) }
  }

  /// Bitwarden desktop's bridge (bitwarden/clients `apps/desktop/src/main/native-messaging.main.ts`:
  /// `generateChromeJson`, `loadChromeIds`). Bitwarden checks the extension, not the browser, so this is all it needs.
  public static func bitwarden(homeDirectory: URL) -> KnownHost {
    let proxy = "Bitwarden.app/Contents/MacOS/desktop_proxy"
    return KnownHost(
      name: "com.8bit.bitwarden",
      description: "Bitwarden desktop <-> browser bridge",
      executables: ["/Applications/" + proxy, homeDirectory.appendingPathComponent("Applications/" + proxy).path],
      allowedOrigins: ["chrome-extension://nngceckbapebfimnlniiiahkandclblb/", "chrome-extension://hccnnhgbibccigepcmlgppchkpfdophk/",
                       "chrome-extension://jbkfoedolllekgbhcbcoahefnbanhhlh/", "chrome-extension://ccnckbpmaceehanjmeomladnmlffdjgn/"])
  }

  /// Proton Pass desktop's host, used to unlock the extension with the desktop app (ProtonMail/WebClients
  /// `applications/pass-desktop`: `native/shared/src/nm_install.rs`, `src/lib/native-messaging/config.ts`). The app
  /// registers it only with browsers whose data folder exists; the host doesn't check which browser called it. Builds
  /// before 2026-10-16 kept it in the app's Resources/assets: tried after the current place.
  public static func protonPass(homeDirectory: URL) -> KnownHost {
    let hosts = ["Proton Pass.app/Contents/Helpers/proton_pass_nm_host.app/Contents/MacOS/proton_pass_nm_host",
                 "Proton Pass.app/Contents/Resources/assets/proton_pass_nm_host"]
    return KnownHost(
      name: "me.proton.pass.nm",
      description: "Proton Pass host for native messaging with the desktop app",
      executables: hosts.flatMap { ["/Applications/" + $0, homeDirectory.appendingPathComponent("Applications/" + $0).path] },
      allowedOrigins: ["chrome-extension://ghmbeldphafepmbegfdlkpapadhbakde/", "chrome-extension://hlaiofkbmjenhgeinjlmkafaipackfjh/",
                       "chrome-extension://gcllgfdnfnllodcaambdaknbipemelie/"])
  }

  // MARK: Sync

  public func sync() -> Report {
    var report = Report()
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      report.errors.append("create \(destination.path): \(error.localizedDescription)")
      return report
    }

    // What Dew's folder holds now: managed copies (current bytes) vs anything else, which is never touched. macOS
    // volumes are usually case-insensitive and Chromium's lookup of `<host>.json` then also opens `<Host>.JSON`, so any
    // spelling of a host's file, or a symlink, makes that host the user's.
    var managed: [String: Data] = [:]
    var userOwned: Set<String> = []
    for (name, file) in Self.hostFiles(in: destination) {
      let url = destination.appendingPathComponent(file)
      if file == name + ".json", Self.isPlainFile(url), let data = try? Data(contentsOf: url), Self.isManaged(data) {
        managed[name] = data
      } else {
        userOwned.insert(name)
      }
    }

    // What should be there: the first usable registration per host, then Dew's own for known apps.
    var desired: [String: (manifest: [String: Any], from: String)] = [:]
    var rejected: [String: String] = [:]
    for source in sources {
      for (name, file) in Self.hostFiles(in: source.directory) where desired[name] == nil {
        let url = source.directory.appendingPathComponent(file)
        switch Self.validManifest(at: url, name: name) {
        case .success(let manifest): desired[name] = (manifest, url.path); rejected[name] = nil
        case .failure(let reason): if rejected[name] == nil { rejected[name] = "\(source.name): \(reason.message)" }
        }
      }
    }
    for host in knownHosts where desired[host.name] == nil {
      guard let executable = host.executables.first(where: { fm.isExecutableFile(atPath: $0) }) else { continue }
      let manifest: [String: Any] = ["name": host.name, "description": host.description, "path": executable, "type": "stdio",
                                     "allowed_origins": host.allowedOrigins]
      desired[host.name] = (manifest, "Dew built-in")
      rejected[host.name] = nil
    }

    for (name, entry) in desired.sorted(by: { $0.key < $1.key }) {
      if userOwned.contains(name) { report.userOwned.append(name); continue }
      if let system = systemDirectory,
         case .success = Self.validManifest(at: system.appendingPathComponent(name + ".json"), name: name, syntax: .chromium) {
        continue  // Chromium finds a working registration there itself; a managed copy (if any) is removed below.
      }
      var manifest = entry.manifest
      manifest[Self.managedKey] = entry.from
      guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        report.errors.append("\(name): could not encode manifest")
        continue
      }
      if managed[name] == data { report.registered[name] = entry.from; continue }
      switch write(data, name: name, replacing: managed[name]) {
      case .written: report.registered[name] = entry.from; report.written.append(name)
      case .changedMeanwhile: managed[name] = nil; report.userOwned.append(name)
      case .failed(let message):
        report.registered[name] = managed[name].flatMap(Self.importedFrom)  // the previous copy stays in place
        report.errors.append("write \(name): \(message)")
      }
    }

    for (name, data) in managed.sorted(by: { $0.key < $1.key }) where report.registered[name] == nil {
      // Only the exact bytes Dew wrote: a file the user replaced since the scan above stays.
      let url = destination.appendingPathComponent(name + ".json")
      guard Self.isPlainFile(url), (try? Data(contentsOf: url)) == data else { continue }
      do {
        try fm.removeItem(at: url)
        report.removed.append(name)
      } catch {
        report.errors.append("remove \(name): \(error.localizedDescription)")
      }
    }
    for (name, reason) in rejected where report.registered[name] == nil && !userOwned.contains(name) {
      report.skipped[name] = reason
    }
    return report
  }

  private enum WriteResult {
    case written, changedMeanwhile, failed(String)
  }

  /// Writes `<name>.json` atomically. A new file never replaces one that appeared meanwhile (`RENAME_EXCL`, which also
  /// sees other spellings on case-insensitive volumes); a managed copy is replaced only if it still holds `previous`.
  private func write(_ data: Data, name: String, replacing previous: Data?) -> WriteResult {
    let target = destination.appendingPathComponent(name + ".json")
    let temporary = destination.appendingPathComponent(".\(name).\(UUID().uuidString).tmp")
    do {
      try data.write(to: temporary)
    } catch {
      return .failed(error.localizedDescription)
    }
    defer { try? FileManager.default.removeItem(at: temporary) }
    if let previous {
      guard Self.isPlainFile(target), (try? Data(contentsOf: target)) == previous else { return .changedMeanwhile }
      guard rename(temporary.path, target.path) == 0 else { return .failed(String(cString: strerror(errno))) }
    } else {
      guard renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
        return errno == EEXIST ? .changedMeanwhile : .failed(String(cString: strerror(errno)))
      }
    }
    return .written
  }

  // MARK: Manifests

  struct Rejection: Error, Equatable {
    let message: String
  }

  /// Host name → file name for every `<host>.json` in `directory`, any letter case (case-insensitive lookups find
  /// them too). The exact spelling wins, which is the one Chromium opens on a case-sensitive volume. Names follow
  /// Chromium's `IsValidName`.
  static func hostFiles(in directory: URL) -> [(name: String, file: String)] {
    hostFiles(from: (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
  }

  static func hostFiles(from files: [String]) -> [(name: String, file: String)] {
    var chosen: [String: String] = [:]
    for file in files.sorted() {
      let lower = file.lowercased()
      guard lower.hasSuffix(".json") else { continue }
      let name = String(lower.dropLast(5))
      guard isValidHostName(name), chosen[name] == nil || file == name + ".json" else { continue }
      chosen[name] = file
    }
    return chosen.map { (name: $0.key, file: $0.value) }.sorted { $0.name < $1.name }
  }

  /// A regular file, not a symlink (`attributesOfItem` doesn't follow the last path component).
  static func isPlainFile(_ url: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeRegular
  }

  /// `[a-z0-9._]+`, dots only between other characters (`NativeMessagingHostManifest::IsValidName`).
  static func isValidHostName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard let first = bytes.first, let last = bytes.last, first != 0x2E, last != 0x2E else { return false }
    for (i, c) in bytes.enumerated() {
      guard (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2E || c == 0x5F else { return false }
      if c == 0x2E, bytes[i - 1] == 0x2E { return false }
    }
    return true
  }

  /// `chrome-extension://<host>/<path>` with a concrete host: Chromium rejects the whole manifest for a pattern it
  /// can't parse or one matching every extension (`*`, `*.x`).
  static func isValidOrigin(_ origin: String) -> Bool {
    let scheme = "chrome-extension://"
    guard origin.hasPrefix(scheme) else { return false }
    let rest = origin.dropFirst(scheme.count)
    guard let slash = rest.firstIndex(of: "/") else { return false }
    let host = rest[..<slash]
    // ASCII letters, digits, `.`, `_`, `-`: no port, IPv6 literal or wildcard.
    guard !host.isEmpty, host.utf8.allSatisfy({ c in
      let lower = c | 0x20
      return (lower >= 0x61 && lower <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x2E || c == 0x5F || c == 0x2D
    }) else { return false }
    // A host whose last label is a number is an IPv4 address to Chromium (URL standard), and must parse as one.
    let last = host.split(separator: ".").last ?? ""
    if last.allSatisfy(\.isNumber) || last.lowercased().hasPrefix("0x") {
      var address = in_addr()
      return inet_aton(String(host), &address) != 0
    }
    return true
  }

  /// A source manifest Chromium would accept and launch on macOS (`NativeMessagingHostManifest::Parse`, `LaunchContext`:
  /// matching name, stdio, a description, an absolute path to an existing executable, concrete extension origins).
  static func validManifest(at url: URL, name: String, syntax: Syntax = .lenient) -> Result<[String: Any], Rejection> {
    let resolved = url.resolvingSymlinksInPath()
    guard let size = (try? FileManager.default.attributesOfItem(atPath: resolved.path))?[.size] as? Int, size <= 256 * 1024 else {
      return .failure(Rejection(message: "unreadable or too large"))
    }
    let object = (try? Data(contentsOf: resolved)).flatMap { syntax == .chromium ? chromiumJSONObject($0) : jsonObject($0) }
    guard var manifest = object else { return .failure(Rejection(message: "not a JSON object")) }
    guard manifest["name"] as? String == name else { return .failure(Rejection(message: "name does not match the file name")) }
    guard manifest["type"] as? String == "stdio" else { return .failure(Rejection(message: "type is not stdio")) }
    guard let description = manifest["description"] as? String, !description.isEmpty else { return .failure(Rejection(message: "no description")) }
    guard let path = manifest["path"] as? String, path.hasPrefix("/") else { return .failure(Rejection(message: "path is not absolute")) }
    guard FileManager.default.isExecutableFile(atPath: path) else { return .failure(Rejection(message: "host executable is missing")) }
    guard let origins = manifest["allowed_origins"] as? [String], !origins.isEmpty, origins.allSatisfy(isValidOrigin) else {
      return .failure(Rejection(message: "allowed_origins must list extension origins"))
    }
    for key in manifest.keys.filter(Self.isMarkerKey) { manifest[key] = nil }  // never carry another copy's marker along
    return .success(manifest)
  }

  static func isManaged(_ data: Data) -> Bool {
    importedFrom(data) != nil
  }

  static func importedFrom(_ data: Data) -> String? {
    guard let manifest = jsonObject(data) else { return nil }
    return manifest[managedKey] as? String ?? manifest.first { Self.isMarkerKey($0.key) }?.value as? String
  }

  enum Syntax {
    /// JSON5: everything Chromium reads (comments, `\x` escapes; `JSON_PARSE_CHROMIUM_EXTENSIONS`) and a little more
    /// (trailing commas, unquoted keys). Fine for sources: the copy is written as strict JSON.
    case lenient
    /// What Chromium itself parses (JSON plus comments), for registrations Chromium reads directly.
    case chromium
  }

  static func jsonObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data, options: .json5Allowed)) as? [String: Any]
  }

  /// Chromium's syntax: JSON plus comments; no trailing commas, which Foundation's strict parser would accept. (`\x`
  /// escapes, which Chromium also reads, fail here: such a file counts as unreadable, the safe side for its callers.)
  static func chromiumJSONObject(_ data: Data) -> [String: Any]? {
    // Chromium reads UTF-8 only; Foundation would also accept UTF-16/32, whose ASCII text is full of NUL bytes.
    guard !data.contains(0), let json = withoutComments(data), !hasTrailingComma(json) else { return nil }
    return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
  }

  /// A `,` followed only by whitespace before `}` or `]`, outside strings.
  static func hasTrailingComma(_ data: Data) -> Bool {
    var inString = false, escaped = false, pendingComma = false
    for c in data {
      if inString {
        if escaped { escaped = false } else if c == 0x5C { escaped = true } else if c == 0x22 { inString = false }
        continue
      }
      switch c {
      case 0x20, 0x09, 0x0A, 0x0D: continue
      case 0x7D, 0x5D: if pendingComma { return true }
      case 0x22: inString = true
      default: break
      }
      pendingComma = c == 0x2C
    }
    return false
  }

  /// `data` with `//` and `/* */` comments outside strings removed (each replaced by a space); nil for a block comment
  /// that never ends, which Chromium rejects.
  static func withoutComments(_ data: Data) -> Data? {
    let bytes = [UInt8](data)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    var inString = false
    while i < bytes.count {
      let c = bytes[i]
      if inString {
        out.append(c)
        if c == 0x5C, i + 1 < bytes.count { out.append(bytes[i + 1]); i += 2; continue }  // backslash escape
        if c == 0x22 { inString = false }
        i += 1
      } else if c == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2F {  // line comment
        while i < bytes.count, bytes[i] != 0x0A { i += 1 }
        out.append(0x20)
      } else if c == 0x2F, i + 1 < bytes.count, bytes[i + 1] == 0x2A {  // block comment
        i += 2
        while i + 1 < bytes.count, !(bytes[i] == 0x2A && bytes[i + 1] == 0x2F) { i += 1 }
        guard i + 1 < bytes.count else { return nil }
        i += 2
        out.append(0x20)
      } else {
        if c == 0x22 { inString = true }
        out.append(c)
        i += 1
      }
    }
    return Data(out)
  }
}
