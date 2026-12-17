import AppKit
import CoreText

/// SwiftUI's tail cut of a one-line `Text` (`.lineLimit(1).truncationMode(.tail)`), for a label that shows the cut
/// words as they are. An NSTextField's own `.byTruncatingTail` keeps about 4 pt more of the words at the same
/// width (test harness, 26.6.2: "Pixel Home with a much l…" against "Pixel Home with a much…").
///
/// SwiftUI shows the longest start of the words, its trailing spaces dropped, whose width with "…" fits. The "…" is its
/// own piece there: the font's kerning pair between the last letter and it isn't applied (the letter keeps its own
/// kern). A test harness, 3 names at 707 cut widths from 120 to 250 pt: this matched SwiftUI's pixels at 689. The 18
/// others are one cut ("…the w…"), whose letter lost its 0.1 kern too.
enum TailCut {
  /// `string` as SwiftUI shows it in `width` points with `attributes` (font, kern, and any others): whole, or cut with "…".
  static func cut(_ string: String, attributes: [NSAttributedString.Key: Any], width: CGFloat) -> NSAttributedString {
    func fits(_ s: String) -> Bool { NSAttributedString(string: s, attributes: attributes).size().width <= width }
    if fits(string) { return NSAttributedString(string: string, attributes: attributes) }
    let chars = Array(string)
    // The widths grow with the prefix, so the longest that fits is found by halving.
    var lo = 0, hi = chars.count - 1
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if fits(trimmed(chars, mid) + "…") { lo = mid } else { hi = mid - 1 }
    }
    let prefix = trimmed(chars, lo)
    let out = NSMutableAttributedString(string: prefix + "…", attributes: attributes)
    // The last letter's kern less the font's pair with "…", which the label would apply and SwiftUI doesn't.
    if let last = prefix.last, let font = attributes[.font] as? NSFont {
      let kern = (attributes[.kern] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
      let length = (String(last) as NSString).length
      out.addAttribute(.kern, value: kern - pair(last, font: font), range: NSRange(location: (prefix as NSString).length - length, length: length))
    }
    return out
  }

  /// The font's kerning between `letter` and "…": their width together less their widths apart.
  private static func pair(_ letter: Character, font: NSFont) -> CGFloat {
    func width(_ s: String) -> CGFloat {
      CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font])), nil, nil, nil))
    }
    return width(String(letter) + "…") - width(String(letter)) - width("…")
  }

  private static func trimmed(_ chars: [Character], _ count: Int) -> String {
    var end = count
    while end > 0, chars[end - 1].isWhitespace { end -= 1 }
    return String(chars[0..<end])
  }
}
