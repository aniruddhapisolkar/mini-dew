import AppKit
import CoreServices
import DewCore
import WebKit

/// A WebKit page's download as Dew's `DownloadItem`, saved and reported the way `DewEngineCore` saves and reports
/// Chromium's (`BrowserEngineDelegate`): a page that never downloads refuses it first, then "Ask me first" asks for a
/// folder (none cancels), else the delegate's folder or ~/Downloads; the name is made free there (`DownloadNaming`). It
/// is reported once it has a place, then as it goes and once it ends. One the page started itself is held to Chrome's
/// limit on a page's own downloads first (`WebKitBrowserHandle.mayStartDownload`). WebKit writes the final name from
/// the first byte, as CEF writes Dew's Chromium downloads (no "name.crdownload", no rename); a canceled or failed one's
/// file is removed once WebKit had written into it (`ownsItsFile`). The complete file is quarantined as Chromium's are: by Dew, as a web download, with where it came from
/// (the file's and the page's http(s) addresses), never a private page's. Once complete, the Dock's Downloads stack
/// bounces for it, as for a Chromium page's (`finishedNotice`).
///
/// From a `WKDownload` (a navigation or a response that saves, the context menu's Download items), or from data WebKit
/// hands over (the PDF viewer's save: `WebKitDownload(data:)`). There is no Safe Browsing (`danger` is `.none`), and
/// pausing isn't offered (WebKit can only stop a download and start a new one from its resume data).
@MainActor
final class WebKitDownload: NSObject, DownloadItem {
  let id: Int
  private(set) var url: URL?
  private(set) var suggestedFilename = "download"
  private(set) var destination: URL?
  private(set) var receivedBytes: Int64 = 0
  private(set) var totalBytes: Int64 = -1
  private(set) var state: DownloadState = .inProgress
  private(set) var mimeType = ""
  let originatingBrowser: BrowserID?
  var danger: DownloadDanger { .none }

  private let download: WKDownload?
  private let data: Data?
  private weak var engine: WebKitBrowserEngine?
  private weak var page: WebKitBrowserHandle?
  /// Started by the page itself (a link, a response, a script), not the person from Dew's UI: Chrome's limit on a page's
  /// own downloads applies (`WebKitBrowserHandle.mayStartDownload`).
  private let startedByPage: Bool
  /// The page's profile (nil: no page known); its downloads go when its data does (`WebKitBrowserEngine`).
  let profile: ProfileKind?
  private var isPrivate: Bool { profile?.isIncognito ?? false }
  /// The page it came from (`kLSQuarantineOriginURLKey`): its document, not a load under way (the one that became this
  /// download), when that's an http(s) page.
  private let pageURL: URL?
  /// The file at its name is this download's: WebKit has written into it. Not decided when the name is given: a file can
  /// appear there before WebKit creates its own (another engine's download of the same name in the same instant), and
  /// WebKit then fails without writing, which mustn't remove that file. Data saved at once (the PDF viewer's) is written
  /// without overwriting, so it never owns a file that was there.
  private var ownsItsFile: Bool { (download?.progress.completedUnitCount ?? 0) > 0 }
  /// Reported to the engine's delegate (`didStartDownload`): it has a place.
  private var reported = false
  private var progressWatch: [NSKeyValueObservation] = []
  /// Finder's progress bar on the file being written (`FinderDownloadProgress`), taken down at any end.
  private lazy var finder = FinderDownloadProgress { [weak self] in self?.cancel() }
  private var updateScheduled = false

  init(id: Int, download: WKDownload, page: WebKitBrowserHandle?, startedByPage: Bool, engine: WebKitBrowserEngine) {
    self.id = id
    self.download = download
    data = nil
    self.engine = engine
    self.page = page
    self.startedByPage = startedByPage
    originatingBrowser = page?.id
    profile = page?.profile
    pageURL = page?.committedURL ?? page?.state.url
    url = download.originalRequest?.url
    super.init()
    download.delegate = self
  }

  /// Data WebKit hands over to save (the PDF viewer's save button): saved as a download that completes at once.
  init(id: Int, data: Data, suggestedFilename: String, mimeType: String, url: URL?, page: WebKitBrowserHandle?, engine: WebKitBrowserEngine) {
    self.id = id
    download = nil
    self.data = data
    self.engine = engine
    self.page = page
    startedByPage = false
    originatingBrowser = page?.id
    profile = page?.profile
    pageURL = page?.committedURL ?? page?.state.url
    self.url = url
    self.mimeType = mimeType
    super.init()
    if !suggestedFilename.isEmpty { self.suggestedFilename = suggestedFilename }
    totalBytes = Int64(data.count)
    Task { @MainActor in
      guard let file = await self.place() else { return }
      do {
        try data.write(to: file, options: .withoutOverwriting)
        self.receivedBytes = Int64(data.count)
        self.finish()
      } catch {
        self.end(.failed(error.localizedDescription))
      }
    }
  }

  // MARK: DownloadItem

  func cancel() {
    guard state == .inProgress || state == .paused else { return }
    // WebKit may write a last chunk before it stops: once it has, its file goes if WebKit wrote into it (judged then, so
    // a chunk after the cancel counts too).
    download?.cancel { [download, destination] _ in
      if (download?.progress.completedUnitCount ?? 0) > 0, let destination { try? FileManager.default.removeItem(at: destination) }
    }
    end(.cancelled)
  }
  func pause() {}
  func resume() {}
  @discardableResult func keepDangerous() -> Bool { false }

  // MARK: Where it goes

  /// Its place (where WebKit writes), once refused, asked and named as Chromium's; nil: it doesn't download, ended
  /// without a report.
  private func place() async -> URL? {
    guard let engine, let delegate = engine.delegate else {
      end(.cancelled)
      return nil
    }
    if let browser = originatingBrowser, delegate.engine(engine, refusesDownloadFrom: browser) {
      end(.cancelled)
      return nil
    }
    // Before Ask me first, as Chrome asks: a second download nobody clicked for asks "Download multiple files".
    if startedByPage, let page, !(await page.mayStartDownload()) {
      end(.cancelled)
      return nil
    }
    guard state == .inProgress else { return nil }
    let name = suggestedFilename, mime = mimeType
    let asked: URL?? = await withCheckedContinuation { continuation in
      let once = ResumeOnce(continuation)
      let asks = delegate.engine(engine, chooseDestinationFor: name, mimeType: mime) { folder in once.resume(.some(folder)) }
      if !asks { once.resume(nil) }
    }
    guard state == .inProgress else { return nil }
    let final: URL
    switch asked {
    case .some(nil):
      end(.cancelled)   // no folder chosen
      return nil
    case .some(let folder?):
      final = engine.reserveDestination(in: folder, name: name)
    case nil:
      if let chosen = delegate.engine(engine, destinationFor: name, mimeType: mime) {
        final = chosen.hasDirectoryPath ? engine.reserveDestination(in: chosen, name: name) : engine.reserve(chosen)
      } else {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
          ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        final = engine.reserveDestination(in: downloads, name: name)
      }
    }
    destination = final
    reported = true
    delegate.engine(engine, didStartDownload: self)
    return final
  }

  // MARK: The end

  /// Complete: the file (written under its name from the start) is quarantined.
  private func finish() {
    guard state == .inProgress, let target = destination else { return }
    quarantine(target)
    let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
    receivedBytes = size ?? receivedBytes
    if totalBytes < 0 { totalBytes = receivedBytes }
    end(.completed)
    Self.announceFinished(target)
  }

  /// The notice the Dock's Downloads stack bounces for, with the complete file's path: what Chrome's download status
  /// updater posts for a Chromium page's download (only a complete one: canceled or failed ones say nothing).
  static let finishedNotice = Notification.Name("com.apple.DownloadFileFinished")
  private static func announceFinished(_ file: URL) {
    DistributedNotificationCenter.default().postNotificationName(finishedNotice, object: file.path, userInfo: nil, deliverImmediately: true)
  }

  /// Ended: reported (when it was), its file removed unless complete (when it made it), its name freed and let go by the
  /// engine.
  private func end(_ next: DownloadState) {
    guard state == .inProgress || state == .paused else { return }
    state = next
    progressWatch.removeAll()
    finder.end()
    if next != .completed, ownsItsFile, let destination { try? FileManager.default.removeItem(at: destination) }
    if let destination { engine?.release(destination) }
    // Finder hears about the file's place however it ended, as from Chrome's download status updater.
    if reported, let destination { NSWorkspace.shared.noteFileSystemChanged(destination.path) }
    if reported, let engine { engine.delegate?.engine(engine, downloadDidUpdate: self) }
    engine?.downloadEnded(self)
  }

  /// As Chromium's quarantine (`quarantine_mac.mm`): a web download by Dew (the agent LaunchServices fills in), with the
  /// file's and the page's addresses in the quarantine record and Finder's "Where from", for http(s) ones of a page
  /// that isn't private. WebKit's own record (its networking process, no address) is replaced.
  private func quarantine(_ file: URL) {
    func web(_ u: URL?) -> URL? { ["http", "https"].contains(u?.scheme?.lowercased() ?? "") ? u : nil }
    let from = isPrivate ? nil : web(url)
    let page = isPrivate ? nil : web(pageURL)
    var properties: [String: Any] = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
    if let from { properties[kLSQuarantineDataURLKey as String] = from }
    if let page { properties[kLSQuarantineOriginURLKey as String] = page }
    var values = URLResourceValues()
    values.quarantineProperties = properties
    var target = file
    try? target.setResourceValues(values)
    let whereFrom = [from, page].compactMap { $0?.absoluteString }
    guard !whereFrom.isEmpty,
          let plist = try? PropertyListSerialization.data(fromPropertyList: whereFrom, format: .binary, options: 0) else { return }
    _ = plist.withUnsafeBytes { setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, plist.count, 0, 0) }
  }

  // MARK: Progress

  private func watchProgress(_ download: WKDownload) {
    let p = download.progress
    let changed: (Progress, NSKeyValueObservedChange<Int64>) -> Void = { [weak self] _, _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.progressChanged() } }
    }
    progressWatch = [p.observe(\.completedUnitCount, changeHandler: changed), p.observe(\.totalUnitCount, changeHandler: changed)]
  }

  /// Reported at most 10 times a second (WebKit's progress moves with every chunk); the end is reported at once.
  private func progressChanged() {
    guard state == .inProgress, let download else { return }
    receivedBytes = download.progress.completedUnitCount
    let total = download.progress.totalUnitCount
    totalBytes = total > 0 ? total : -1
    if let destination { finder.update(file: destination, received: receivedBytes, total: totalBytes) }
    guard reported, !updateScheduled else { return }
    updateScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.updateScheduled = false
        guard self.state == .inProgress, let engine = self.engine else { return }
        engine.delegate?.engine(engine, downloadDidUpdate: self)
      }
    }
  }
}

extension WebKitDownload: WKDownloadDelegate {
  func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
    if !suggestedFilename.isEmpty { self.suggestedFilename = suggestedFilename }
    mimeType = response.mimeType ?? ""
    url = url ?? response.url
    if response.expectedContentLength > 0 { totalBytes = response.expectedContentLength }
    guard let file = await place() else { return nil }
    watchProgress(download)
    return file
  }

  func downloadDidFinish(_ download: WKDownload) {
    receivedBytes = download.progress.completedUnitCount
    finish()
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    end(.failed(error.localizedDescription))
  }
}

/// A continuation resumed once (the folder ask may answer before it returns, or twice).
@MainActor
private final class ResumeOnce<T: Sendable> {
  private var continuation: CheckedContinuation<T, Never>?
  init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
  func resume(_ value: T) {
    continuation?.resume(returning: value)
    continuation = nil
  }
}
