import Foundation

extension Guide {
  /// The guides bundled with the app (`Resources/Help/guide-<id>.json`), by id.
  public static func bundled(_ bundle: Bundle = .main) -> [Guide] {
    let urls = (bundle.urls(forResourcesWithExtension: "json", subdirectory: "Help") ?? [])
      + (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
    return urls.filter { $0.lastPathComponent.hasPrefix("guide-") }.compactMap { url in
      (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Guide.self, from: $0) }
    }.reduce(into: [String: Guide]()) { $0[$1.id] = $1 }.values.sorted { $0.id < $1.id }
  }
}
