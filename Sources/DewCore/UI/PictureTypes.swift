import Foundation
import UniformTypeIdentifiers

/// Which pasteboard data and files are pictures: what Dew Agent's field and a report's pictures read from a paste or a
/// drop (`DewAgentPicturePasteboard`).
public enum PictureTypes {
  /// The image types read from a paste or a drop, in the order they're tried (a page's picture comes as PNG or TIFF; a
  /// photo app's as JPEG or HEIC).
  public static let pasteboard = ["public.png", "public.jpeg", "public.heic", "org.webmproject.webp", "com.compuserve.gif", "public.tiff"]

  /// Whether a file of this name is a picture (by its type, as Finder sees it).
  public static func isPictureFile(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return type.conforms(to: .image)
  }
}
