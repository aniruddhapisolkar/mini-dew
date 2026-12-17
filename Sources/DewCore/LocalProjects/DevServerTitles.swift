import Foundation

/// The titles dev-server templates ship with ("Vite + React + TS", "React App", "Create Next App"): a page still titled
/// so reads as its project's name in the sidebar and the title bar.
public enum DevServerTitles {
  static let exact: Set<String> = [
    "react app", "create next app", "next.js", "vite app", "vue app", "svelte app", "sveltekit app", "astro",
    "welcome to astro", "nuxt", "welcome to nuxt!", "remix", "new remix app", "welcome to remix", "angular", "document",
    "ember", "solid app", "qwik", "lit app", "preact app", "index", "index.html", "untitled",
    "my app", "localhost",
  ]

  /// A template's title, or none at all.
  public static func isGeneric(_ title: String?) -> Bool {
    guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return true }
    let title = raw.lowercased()
    if exact.contains(title) { return true }
    // "Vite + React", "Vite + Vue + TS", "Vite + Svelte + TS"…
    if title.hasPrefix("vite + ") || title.hasPrefix("vite+") { return true }
    // A static server's folder listing (`python3 -m http.server`).
    if title.hasPrefix("directory listing for ") { return true }
    // The address as its title (a page with no <title>): "localhost:5173", "127.0.0.1:8000/index.html".
    if title.hasPrefix("localhost") || title.hasPrefix("127.0.0.1") || title.hasPrefix("[::1]") { return true }
    return false
  }

  /// A template-titled page's drawn title: the project's name at its root (`storefront`), the name and the page's path
  /// elsewhere (`storefront · /admin`), so two such pages of one project read apart. A long path keeps its start and its
  /// last part (`storefront · /settings/…/billing`).
  public static func drawn(project: String, url: URL?) -> String {
    guard let url, let path = shortPath(url) else { return project }
    return "\(project) · \(path)"
  }

  static let pathLimit = 28

  /// The page's path as drawn, nil at the root (`/`, `/index.html`). Query and fragment left out.
  static func shortPath(_ url: URL) -> String? {
    // Decoded, but no control or format character drawn: a newline would break the row, a right-to-left override would
    // draw `/admin` from `/%E2%80%AEnimda`.
    var path = String(String.UnicodeScalarView(url.path(percentEncoded: false).unicodeScalars.map { scalar in
      [.control, .format].contains(scalar.properties.generalCategory) ? "\u{FFFD}" : scalar
    }))
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    guard !path.isEmpty, path != "/", path != "/index.html" else { return nil }
    guard path.count > pathLimit else { return path }
    let parts = path.split(separator: "/").map(String.init)
    guard parts.count > 1, let first = parts.first, var last = parts.last else { return String(path.prefix(pathLimit - 1)) + "…" }
    if last.count > 16 { last = String(last.prefix(15)) + "…" }
    let head = first.count > 10 ? String(first.prefix(9)) + "…" : first
    return "/\(head)/…/\(last)"
  }
}
