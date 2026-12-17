import Foundation

/// A problem report's `settings.json`: every setting `dew settings` knows (`DewSettings.all`, so a new one is in it
/// without more work), by its key. What a setting may say goes by its kind alone, never its key, so a setting added
/// later can't send more than its kind allows: a switch and a choice as they are (Dew's own words), text only whether
/// it's set (or a fixed word its setting declares for one of Dew's own values, `DewSetting.reportWords`), a list only how
/// many items it has. Never a site, an address, a folder or the person's own text.
@MainActor
public enum ReportSettings {
  public static let fileName = "settings.json"

  /// Each setting by its `dew settings` key, as a report carries it (`reported`).
  public static func values(env: CommandEnvironment, settings: [DewSetting] = DewSettings.all) -> [String: Value] {
    var out: [String: Value] = [:]
    for setting in settings {
      out[setting.key] = reported(kind: setting.kind, value: { setting.get(env) }, items: { setting.list?.items(env).count ?? 0 },
                                  words: setting.reportWords)
    }
    return out
  }

  /// A setting's value in a report, by its kind: a switch or a choice as it is; text as "set" or "none", or the fixed
  /// word `words` gives an exact value; a list as how many items it has. Only what its kind may send is read.
  nonisolated static func reported(kind: DewSetting.Kind, value: () -> String, items: () -> Int,
                                   words: [String: String] = [:]) -> Value {
    switch kind {
    case .bool: return .bool(value() == "true")
    case .choice: return .text(value())
    case .text:
      let text = value()
      if let word = words[text] { return .text(word) }
      return .text(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "none" : "set")
    case .list: return .count(items())
    }
  }

  public enum Value: Encodable, Equatable, Sendable {
    case bool(Bool)
    case text(String)
    case count(Int)

    public func encode(to encoder: Encoder) throws {
      var container = encoder.singleValueContainer()
      switch self {
      case .bool(let on): try container.encode(on)
      case .text(let text): try container.encode(text)
      case .count(let count): try container.encode(count)
      }
    }
  }

  /// The file a problem report attaches, as a `health` attachment (the server knows that kind).
  public static func attachment(settings: [String: Value]) -> DewReportAttachment? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    guard let data = try? encoder.encode(["settings": settings]) else { return nil }
    return DewReportAttachment(kind: .health, name: fileName, text: String(decoding: data, as: UTF8.self), contentType: "application/json")
  }
}
