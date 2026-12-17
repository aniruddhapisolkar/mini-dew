import Foundation

/// `DEW_KEY_PATH_FULL=1`: every key takes the whole path as before the per-key trims (the person's commands' ids built
/// on each key, every local key monitor doing its full work before deciding the key isn't one it acts on). Read once,
/// at launch; for comparing the two.
public enum KeyPathSwitch {
  public nonisolated static let full = ProcessInfo.processInfo.environment["DEW_KEY_PATH_FULL"] == "1"
}
