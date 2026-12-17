import Foundation

/// What a download is named from, taken when it starts (the page may move on before it finishes): the downloads list
/// keeps it with the file, and Rename downloads names the file from it.
public struct DownloadSource: Equatable, Sendable {
  public var originalName: String
  public var pageTitle: String?
  public var pageURL: URL?
  /// The clicked link's or button's text (`linkText(_:fileName:)`).
  public var linkText: String?
  /// A PDF's Title metadata (`pdfTitle(_:fileName:)`), read once the file is complete.
  public var pdfTitle: String?

  public init(originalName: String, pageTitle: String? = nil, pageURL: URL? = nil, linkText: String? = nil, pdfTitle: String? = nil) {
    self.originalName = originalName
    self.pageTitle = pageTitle
    self.pageURL = pageURL
    self.linkText = linkText
    self.pdfTitle = pdfTitle
  }
}

/// A download Dew gave a clear name, and the name it had: the downloads row's
/// "Renamed from" and its Undo.
public struct DownloadRename: Equatable, Sendable {
  public var original: URL
  public var renamed: URL
  /// The file's number when Dew renamed it: undo moves only that file.
  public var fileNumber: Int?
  public init(original: URL, renamed: URL, fileNumber: Int? = nil) {
    self.original = original
    self.renamed = renamed
    self.fileNumber = fileNumber
  }
}
