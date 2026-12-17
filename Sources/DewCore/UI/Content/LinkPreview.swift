import Foundation

/// Preferences › Advanced "Preview URL": while a
/// link is hovered, a pill at the page's bottom-left shows where it goes. It moves to the right while the pointer is in
/// the bottom-left corner it would cover.
public enum LinkPreview {
  public struct Segment: Equatable, Sendable {
    public enum Style: Sendable { case secondary, emphasis, strong }
    /// Where a shrinking segment loses its letters.
    public enum Truncation: Sendable { case middle, tail }
    public var text: String
    public var style: Style
    /// Shrinks first, with a minimum width of 20 pt when longer than 4
    /// characters.
    public var truncation: Truncation?
    public var shrinkPriority: Double = 0

    public init(_ text: String, _ style: Style, truncation: Truncation? = nil, shrinkPriority: Double = 0) {
      self.text = text
      self.style = style
      self.truncation = truncation
      self.shrinkPriority = shrinkPriority
    }
  }

  /// ⌘ opens the link as a subpage, ⇧ in the split screen.
  public static func suffix(_ modifiers: ShortcutModifiers) -> String {
    if modifiers.contains(.command) { return " as a subpage" }
    if modifiers.contains(.shift) { return " as a side page" }
    return ""
  }

  /// The pill's text for `link` hovered on `page`.
  public static func segments(link: URL, page: URL?, modifiers: ShortcutModifiers = []) -> [Segment] {
    let suffix = suffix(modifiers)
    if link.scheme == "mailto", let address = link.absoluteString.split(separator: ":", maxSplits: 1).dropFirst().first {
      return [Segment("Send email to ", .secondary), Segment(String(address), .strong)]
    }
    // Same page: the two URLs match once their fragments (from the first "#") are dropped.
    if let page, let fragment = link.fragment?.removingPercentEncoding,
       link.absoluteString.prefix(while: { $0 != "#" }) == page.absoluteString.prefix(while: { $0 != "#" }) {
      return [Segment("Go to ", .secondary), Segment("#\(fragment)", .emphasis), Segment(" on this page", .secondary)]
        + (suffix.isEmpty ? [] : [Segment(suffix, .emphasis)])
    }
    guard var components = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return [] }
    let query = components.query
    let fragment = components.fragment
    components.path = ""
    components.query = nil
    components.fragment = nil
    guard let origin = components.url?.absoluteString else { return [] }
    var result = [Segment(origin, .emphasis)]
    let path = link.path.isEmpty ? "/" : link.path
    if path != "/" {
      let directory = (path as NSString).deletingLastPathComponent
      if directory != "/" && !directory.isEmpty {
        result.append(Segment(directory, .secondary, truncation: .middle, shrinkPriority: 1))
      }
      result.append(Segment("/\((path as NSString).lastPathComponent)", .secondary))
    }
    if let query {
      result.append(Segment("?\(query)", .secondary, truncation: .tail, shrinkPriority: 2))
    }
    if let fragment {
      result.append(Segment("#\(fragment)", .secondary))
    }
    if !suffix.isEmpty { result.append(Segment(suffix, .emphasis)) }
    return result
  }

  /// The pill moves right while the pointer is in the bottom 40 pt of the left half of the page.
  public static func movesRight(pointer: CGPoint?, in size: CGSize) -> Bool {
    guard let pointer else { return false }
    return pointer.x >= 0 && pointer.x < size.width / 2 && pointer.y <= size.height && pointer.y > size.height - 40
  }
}
