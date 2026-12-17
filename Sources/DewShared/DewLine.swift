import Foundation

/// A line the app sends before its answer (`DewResponse`): a notice of what it's waiting for (`{"notice": …}`, printed to
/// stderr by the tool), or part of a streamed answer (`{"stream": …}`, `dew console --follow`; printed to stdout).
public enum DewLine: Sendable, Equatable {
  case notice(String)
  case stream(String)

  /// The line as one of those, or nil (the answer itself).
  public init?(_ line: Data) {
    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["exitCode"] == nil else { return nil }
    if let notice = object["notice"] {
      self = .notice(Self.text(notice))
    } else if let stream = object["stream"] {
      self = .stream(Self.text(stream))
    } else {
      return nil
    }
  }

  static func text(_ value: Any) -> String {
    if let text = value as? String { return text }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
    return String(decoding: data, as: UTF8.self)
  }
}

/// A failure the tool reports with its exit status (connecting, starting Dew).
public struct DewToolFailure: Error, Sendable {
  public var message: String
  public var code: Int32
  public init(_ message: String, code: Int32 = 1) { self.message = message; self.code = code }
}
