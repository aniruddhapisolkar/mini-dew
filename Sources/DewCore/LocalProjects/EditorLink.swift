import Foundation

/// Opening a file at a line in the person's editor: the editors that take a line in an address, by bundle id. Others
/// open the file (`nil` here), JetBrains' among them: its address needs the IDE's own project name.
public enum EditorLink {
  public static func url(bundleID: String, file: URL, line: Int, column: Int?) -> URL? {
    let path = file.standardizedFileURL.path
    let at = ":\(line)" + (column.map { ":\($0)" } ?? "")
    let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    switch bundleID {
    case "com.microsoft.VSCode": return URL(string: "vscode://file\(encoded)\(at)")
    case "com.microsoft.VSCodeInsiders": return URL(string: "vscode-insiders://file\(encoded)\(at)")
    case "com.todesktop.230313mzl4w4u92": return URL(string: "cursor://file\(encoded)\(at)")
    case "com.exafunction.windsurf": return URL(string: "windsurf://file\(encoded)\(at)")
    case "dev.zed.Zed": return URL(string: "zed://file\(encoded)\(at)")
    case "com.sublimetext.4":
      var parts = URLComponents(string: "subl://open")
      parts?.queryItems = [URLQueryItem(name: "url", value: URL(fileURLWithPath: path).absoluteString),
                           URLQueryItem(name: "line", value: String(line))] + (column.map { [URLQueryItem(name: "column", value: String($0))] } ?? [])
      return parts?.url
    default: return nil
    }
  }
}
