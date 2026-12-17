import Darwin
import Foundation

/// Which Dew owns a profile: an exclusive non-blocking `flock` on `Dew.lock` in the profile folder, taken at launch
/// before anything touches the profile and held until the process exits (the system drops it then, crash or not). The
/// owner writes its pid in the file. A second copy that finds it held starts nothing: it shows the owner and quits
/// (main.swift). A lock that can't be taken at all (a read-only folder, a filesystem without flock) isn't another copy:
/// the app runs without it. A Dew opened from its installer takes it before its question (`InstallerHandoff`), and lets
/// go of it before it opens another copy.
public final class ProfileLock: @unchecked Sendable {
  public static let fileName = DewWire.lockFileName

  public enum Outcome {
    /// This process owns the profile.
    case owned(ProfileLock)
    /// Another process holds the lock (its pid, as it wrote it, if readable).
    case heldElsewhere(pid: Int32?)
    /// The lock couldn't be taken (`errno`): not another copy.
    case unavailable(errno: Int32)
  }

  private var fd: Int32
  /// The lock file's path, as `holdForLifetime` and `release` compare it.
  private let path: String
  private init(fd: Int32, path: String) {
    self.fd = fd
    self.path = path
  }
  deinit { if fd >= 0 { close(fd) } }

  private static func lockPath(in directory: URL) -> String {
    directory.standardizedFileURL.appendingPathComponent(fileName).path
  }

  /// Tries the profile's lock once, without waiting.
  public static func take(in directory: URL) -> Outcome {
    let path = lockPath(in: directory)
    let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
    guard fd >= 0 else { return .unavailable(errno: errno) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      defer { close(fd) }
      guard code == EWOULDBLOCK || code == EAGAIN else { return .unavailable(errno: code) }
      return .heldElsewhere(pid: ownerPID(fd))
    }
    // The owner's pid, for a second copy to show it.
    let pid = Array("\(getpid())\n".utf8)
    if ftruncate(fd, 0) == 0 { _ = pid.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } }
    return .owned(ProfileLock(fd: fd, path: path))
  }

  private static func ownerPID(_ fd: Int32) -> Int32? {
    var buffer = [UInt8](repeating: 0, count: 32)
    let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
    guard count > 0 else { return nil }
    return Int32(String(decoding: buffer.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
  }

  nonisolated(unsafe) private static var held: [ProfileLock] = []

  /// Takes the profile's lock for the rest of the process's life. One this process already holds for the folder is
  /// returned as it is: flock goes by the open file, so taking it again here would find it "held elsewhere".
  @MainActor
  public static func holdForLifetime(in directory: URL) -> Outcome {
    let path = lockPath(in: directory)
    if let lock = held.first(where: { $0.path == path }) { return .owned(lock) }
    let outcome = take(in: directory)
    if case .owned(let lock) = outcome { held.append(lock) }
    return outcome
  }

  /// Lets go of the folder's lock this process holds (`holdForLifetime`), so another process can take it. Nothing when
  /// it holds none.
  @MainActor
  public static func release(in directory: URL) {
    let path = lockPath(in: directory)
    held.removeAll { lock in
      guard lock.path == path else { return false }
      if lock.fd >= 0 { close(lock.fd) }
      lock.fd = -1
      return true
    }
  }
}
