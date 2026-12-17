import Foundation

/// The version people see. Published builds carry an update feed and show the publisher's version, with the release
/// process's label for the build when it wrote one (`DewReleaseLabel`, "0.0.158 (0.0.158.3)": the third build allocated
/// for 0.0.158), else the version alone ("0.0.158"). The build number (`build`, what the updater compares and reports send)
/// drifts from the version with every abandoned attempt, so people don't see it. Local builds have no feed and show
/// "Development", with the commit when the build was given one (`DewBuildCommit`, from `DEW_BUILD_COMMIT`).
public enum AppVersion {
  public static func display(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
    let short = value("CFBundleShortVersionString", in: info)
    guard isPublished(info: info) else {
      return value("DewBuildCommit", in: info).map { "Development (\($0))" } ?? "Development"
    }
    guard let short else { return "unknown" }
    return label(info: info).map { "\(short) (\($0))" } ?? short
  }

  /// The version for engineers (the flight recorder, HAR exports, the command catalog): a published build keeps its
  /// build number too, "0.0.158 (0.0.158.3, build 198)" or "0.0.158 (198)" without a label, so two builds of one version
  /// stay apart. Local builds as `display`.
  public static func diagnostic(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
    guard isPublished(info: info), let short = value("CFBundleShortVersionString", in: info),
          let build = build(info: info) else { return display(info: info) }
    return label(info: info).map { "\(short) (\($0), build \(build))" } ?? "\(short) (\(build))"
  }

  /// A published build's label (`DewReleaseLabel`): the version, a dot and the attempt ("0.0.158.3"). Anything else
  /// (missing, another version's, not a whole number after it) is no label.
  public static func label(info: [String: Any]? = Bundle.main.infoDictionary) -> String? {
    guard let short = value("CFBundleShortVersionString", in: info), let label = value("DewReleaseLabel", in: info),
          label.hasPrefix(short + "."), let attempt = Int(label.dropFirst(short.count + 1)), attempt > 0,
          label.dropFirst(short.count + 1).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return label
  }

  /// `CFBundleVersion` as a number (what the updater compares).
  public static func build(info: [String: Any]? = Bundle.main.infoDictionary) -> Int? {
    value("CFBundleVersion", in: info).flatMap(Int.init)
  }

  /// Built by the update publisher: it has an update feed.
  public static func isPublished(info: [String: Any]? = Bundle.main.infoDictionary) -> Bool {
    value("SUFeedURL", in: info) != nil
  }

  /// A non-empty, substituted Info.plist string.
  public static func value(_ key: String, in info: [String: Any]?) -> String? {
    guard let string = (info?[key] as? String)?.trimmingCharacters(in: .whitespaces), !string.isEmpty,
          !string.hasPrefix("$(") else { return nil }
    return string
  }
}
