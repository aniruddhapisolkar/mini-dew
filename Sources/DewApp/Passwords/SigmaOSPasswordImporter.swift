import Darwin
import DewCore
import Foundation
import Security

/// Dew's side of the SigmaOS password import: find the helper inside Dew, check its signature, launch it, and read the
/// SigmaOS logins it imports over a private unix socket (`SigmaOSPasswordImport` has the parts that
/// don't touch the socket). The helper is the server — it binds the socket and accepts one caller — and Dew is the
/// client, so the helper can read Dew's audit token and check Dew's own signature before it sends anything.
///
/// Nothing secret goes on the command line or in the environment: the helper is launched with only the socket path, and
/// the passwords come back over the socket straight into memory, never a file. The blocking socket work runs off the
/// main actor.
enum SigmaOSPasswordImporter {
  struct Outcome: Sendable {
    /// The logins read, as import rows (empty when there were none on this Mac). Meaningful only when `failed` is false.
    var rows: [PasswordCSV.Row] = []
    /// True when the helper couldn't run or be trusted (not launched, wrong signature, no reply): a failure, distinct
    /// from "it ran and found none" (`failed == false`, `rows` empty).
    var failed = false
  }

  /// Runs the helper and returns what it read. Off the main actor; never throws — a problem comes back as `Outcome.failed`.
  static func bringOver() async -> Outcome {
    await Task.detached(priority: .userInitiated) { run() }.value
  }

  /// Asks the helper how many SigmaOS logins exist, reading no secrets. Off the main actor; nil means the count is
  /// unknown — the helper couldn't run, be trusted or reply, or the keychain query failed. A Mac with none answers 0.
  /// Dew asks for no Touch ID for this: it is metadata only, used to decide whether to offer the import at all. Bounded
  /// tightly (`countWait`) so a stuck helper can't hold the import sheet or the data offer from opening.
  static func count() async -> Int? {
    await Task.detached(priority: .userInitiated) {
      guard let payload = runHelper(subcommand: "count", wait: countWait) else { return nil }
      return try? SigmaOSPasswordImport.count(fromHelperPayload: payload)
    }.value
  }

  // MARK: - Implementation

  /// How long the client waits on the helper's socket, per subcommand. `count` is a quick metadata read that gates UI,
  /// so it must not hold the sheet or offer: ~3 s to connect and 2 s to receive, then the caller gives up and
  /// `runHelper`'s `defer` kills the helper. A healthy cold start connects in ~50 ms (two 20 ms tries), measured on
  /// fresh macOS 15/26 VMs; the ~3 s window is headroom for a real Mac's first exec after an install or update, where
  /// syspolicyd's assessment and a quarantine ticket check can take over a second on a slow or offline Mac — more than
  /// the SIP-off VMs can show. `serve` reads and de-duplicates every login behind a Touch ID the user just granted, so
  /// it is given room: ~5 s to connect and 30 s to receive.
  private struct SocketWait { let connectAttempts: Int; let recvSeconds: Int32 }
  private static let serveWait = SocketWait(connectAttempts: 250, recvSeconds: 30)
  private static let countWait = SocketWait(connectAttempts: 150, recvSeconds: 2)

  private static func run() -> Outcome {
    guard let payload = runHelper(subcommand: "serve", wait: serveWait) else { return Outcome(failed: true) }
    guard let rows = try? SigmaOSPasswordImport.rows(fromHelperPayload: payload) else {
      return Outcome(failed: true)
    }
    return Outcome(rows: rows)
  }

  /// Finds the helper inside Dew, checks its signature, launches it with just the socket path and the given subcommand
  /// (`serve` or `count`), and returns the one length-prefixed JSON blob it sends back over the verified socket. Nil on
  /// any failure (not found, untrusted, couldn't launch, no reply). The blocking socket work runs on the calling thread,
  /// which is always off the main actor (see `bringOver`/`count`).
  private static func runHelper(subcommand: String, wait: SocketWait) -> Data? {
    guard let helper = helperURL() else { return nil }
    guard signatureIsTrusted(helper) else { return nil }
    guard let executable = executableURL(in: helper) else { return nil }

    // A private, user-only directory for the socket (the per-user temp dir is already 0700). Keep the path short — a
    // unix socket path has a hard length limit.
    let token = String(UInt32.random(in: 0..<0xFFFF_FFFF), radix: 16)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dew-sigmaos-pw-\(token)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let socketPath = dir.appendingPathComponent("s.sock").path
    defer { try? FileManager.default.removeItem(at: dir) }
    guard socketPath.utf8.count < 104 else { return nil }

    let process = Process()
    process.executableURL = executable
    process.arguments = [subcommand, socketPath]
    // The helper writes only counts and status to stderr; keep it out of Dew's own output.
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    defer { if process.isRunning { process.terminate() } }

    guard let payload = readPayload(socketPath: socketPath, expectedPID: process.processIdentifier, wait: wait) else {
      return nil
    }
    process.waitUntilExit()
    return payload
  }

  /// `Dew.app/Contents/Library/PasswordsExport.app`.
  private static func helperURL() -> URL? {
    let url = Bundle.main.bundleURL.appendingPathComponent(SigmaOSPasswordImport.helperRelativePath)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  private static func executableURL(in helper: URL) -> URL? {
    let url = helper.appendingPathComponent("Contents/MacOS/PasswordsExport")
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  /// The helper on disk has the signature and bundle id the import expects
  /// (`SigmaOSPasswordImport.helperRequirement`), so a binary swapped in at that path can't stand in for it. AMFI
  /// validates the signature again on launch; this is the pre-flight.
  private static func signatureIsTrusted(_ helper: URL) -> Bool {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(helper as CFURL, [], &code) == errSecSuccess, let code else { return false }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(SigmaOSPasswordImport.helperRequirement as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    // No revocation flag: an offline Mac would fail that network check, and AMFI enforces revocation on the real launch.
    return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
  }

  /// SOL_LOCAL socket options that identify a connected unix-domain peer (`<sys/un.h>`).
  private static let localPeerPID: Int32 = 0x002    // LOCAL_PEERPID
  private static let localPeerToken: Int32 = 0x006  // LOCAL_PEERTOKEN

  /// The process answering on the socket is the helper Dew launched, and its running code satisfies the helper
  /// requirement. Checking the file before launch isn't enough: a same-user process could win the race to bind the
  /// socket path and feed Dew logins. The audit token covers the running process, not a file that may have been swapped.
  private static func peerIsTrustedHelper(_ fd: Int32, expectedPID: pid_t) -> Bool {
    var peerPID: pid_t = -1
    var pidLen = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, localPeerPID, &peerPID, &pidLen) == 0, peerPID == expectedPID else { return false }

    var token = audit_token_t()
    var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
    guard withUnsafeMutablePointer(to: &token, { getsockopt(fd, SOL_LOCAL, localPeerToken, $0, &tokenLen) }) == 0
    else { return false }
    let tokenData = withUnsafeBytes(of: token) { Data($0) }
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code)
            == errSecSuccess, let code else { return false }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(SigmaOSPasswordImport.helperRequirement as CFString, [], &requirement)
            == errSecSuccess, let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
  }

  /// Connects to the helper's socket (it may still be binding, so retry briefly), verifies the peer is the helper we
  /// launched, reads the 8-byte big-endian length and then that many bytes. Nil on any failure.
  private static func readPayload(socketPath: String, expectedPID: pid_t, wait: SocketWait) -> Data? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard socketPath.utf8.count < capacity else { return nil }
    withUnsafeMutablePointer(to: &addr.sun_path) { raw in
      socketPath.withCString { strcpy(UnsafeMutableRawPointer(raw).assumingMemoryBound(to: CChar.self), $0) }
    }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    // 20 ms retries while the helper binds and starts listening, for `wait.connectAttempts` tries (serve ~5 s, count ~3 s).
    var connected = false
    for _ in 0..<wait.connectAttempts {
      let rc = withUnsafePointer(to: &addr) {
        connect(fd, UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr.self), size)
      }
      if rc == 0 { connected = true; break }
      usleep(20_000)
    }
    guard connected else { return nil }

    // A stuck helper must not hang Dew: time out recv (SO_RCVTIMEO works for recv, unlike accept()). Short for the count
    // (`countWait`, 2 s) so it never holds the import sheet or offer; roomier for the full read (`serveWait`, 30 s).
    var rcvTimeout = timeval(tv_sec: __darwin_time_t(wait.recvSeconds), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
    // Trust the peer only once: it is the process we launched and its running code is the pinned helper.
    guard peerIsTrustedHelper(fd, expectedPID: expectedPID) else { return nil }

    guard let header = readExactly(fd, 8) else { return nil }
    let length = header.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
    // The helper always sends at least `{"logins":[]}`; a sane ceiling refuses anything absurd (a keychain of logins is
    // small).
    guard length > 0, length < 64 * 1024 * 1024 else { return nil }
    return readExactly(fd, Int(length))
  }

  private static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
    var data = Data(count: count)
    var read = 0
    let ok = data.withUnsafeMutableBytes { raw -> Bool in
      let base = raw.bindMemory(to: UInt8.self).baseAddress!
      while read < count {
        let n = recv(fd, base + read, count - read, 0)
        if n <= 0 { return false }
        read += n
      }
      return true
    }
    return ok ? data : nil
  }
}
