import AppKit
import Darwin
import Foundation

/// A picture the engine took of a shown page (`PagePictureCapturing`): a JPEG at the screen's pixels.
public struct PagePictureCapture: Sendable {
  public var jpeg: Data
  public var pixelSize: CGSize
  /// Milliseconds: asked → here; the engine's own work on the main thread once it came; decoding it off the main thread.
  public var totalMillis: Double
  public var mainMillis: Double
  public var decodeMillis: Double
  public init(jpeg: Data, pixelSize: CGSize, totalMillis: Double = 0, mainMillis: Double = 0, decodeMillis: Double = 0) {
    self.jpeg = jpeg; self.pixelSize = pixelSize
    self.totalMillis = totalMillis; self.mainMillis = mainMillis; self.decodeMillis = decodeMillis
  }
}

/// What a capture gave (`PagePictureCapturing`).
public enum PagePictureResult: Sendable {
  case picture(PagePictureCapture)
  /// Not asked: Chromium still holds this page's previous request (it can outlive the wait). Try again later.
  case busy
  /// No picture: nothing drawn in time (a window that can't draw), a private page, or the capture failed.
  case failed

  public var capture: PagePictureCapture? { if case .picture(let c) = self { return c } else { return nil } }
}

/// Browsers whose engine can take the picture a page freed to save memory shows while it comes back (`PageComebacks`).
@MainActor public protocol PagePictureCapturing: AnyObject {
  /// The page as it's shown now (`quality` 1–100).
  func capturePicture(quality: Int, timeout: TimeInterval) async -> PagePictureResult
}

/// A page's last picture, kept for its comeback after it's freed (`PageComebacks`).
public struct ComebackPicture: Equatable, Sendable {
  public var jpeg: Data
  public var pixelSize: CGSize
  /// The page's view in points when it was taken: the picture is shown at that size, from the page's top-left corner.
  public var pointSize: CGSize
  /// The page's address then.
  public var url: URL
  /// The page was at its top. A page closed to save memory comes back at its address only, at its top: only such a
  /// picture shows for it (one freed in place comes back where it was).
  public var atTop: Bool
  /// The page's own background then: under the picture, which the light sweep dims.
  public var background: RGBA?
  /// The cookie jar the page was in: only shown for the page in the same one.
  public var profile: ProfileKind?
  /// The page changed after it was taken and was hidden before the next one (`PagePictures.markStale`): it doesn't show
  /// where the page is now.
  public var isStale = false
  public var takenAt: Date

  public init(jpeg: Data, pixelSize: CGSize, pointSize: CGSize, url: URL, atTop: Bool, background: RGBA? = nil,
              profile: ProfileKind? = .shared, takenAt: Date = Date()) {
    self.jpeg = jpeg; self.pixelSize = pixelSize; self.pointSize = pointSize; self.url = url; self.atTop = atTop
    self.background = background; self.profile = profile; self.takenAt = takenAt
  }

  public var bytes: Int { jpeg.count }

  /// Of the page at `url` (the fragment aside: a same-page link doesn't change what's shown much).
  public func isOf(_ url: URL?) -> Bool {
    guard let url else { return false }
    return Self.withoutFragment(url) == Self.withoutFragment(self.url)
  }

  static func withoutFragment(_ url: URL) -> String {
    let s = url.absoluteString
    return s.firstIndex(of: "#").map { String(s[..<$0]) } ?? s
  }
}

/// The pages' last pictures, kept compressed (a JPEG each, a few hundred kB) within `budget`: the least
/// recently shown page's picture goes first. Never a private page's; a page's goes when it's closed. Entries beyond
/// `ramBudget` spill transparently to a private per-instance temp folder so idle background tabs hold minimal dirty RAM
/// in the browser process while still serving instant comebacks. The one owner of the pictures' bytes: a freed page's
/// comeback reads them from here, and goes when its picture does (`onRemove`).
@MainActor
public final class PagePictures {
  private struct Stored {
    var picture: ComebackPicture
    var bytes: Int
    var generation: UInt64
    var spilledFile: URL?
    var spilling = false
  }

  private final class SpillFolder: @unchecked Sendable {
    private static let prefix = "dew-page-pictures-"
    private let lock = NSLock()
    private var directory: URL?
    private var closed = false

    func url(for id: UUID, generation: UInt64) -> URL? {
      lock.lock()
      defer { lock.unlock() }
      if closed { return nil }
      if let directory {
        return directory.appendingPathComponent("\(id.uuidString)-\(generation).jpg")
      }
      let pid = ProcessInfo.processInfo.processIdentifier
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(Self.prefix)\(pid)-\(UUID().uuidString)", isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        directory = dir
        return dir.appendingPathComponent("\(id.uuidString)-\(generation).jpg")
      } catch {
        return nil
      }
    }

    var isClosed: Bool {
      lock.lock()
      defer { lock.unlock() }
      return closed
    }

    func cleanUp() {
      lock.lock()
      closed = true
      let dir = directory
      directory = nil
      lock.unlock()
      if let dir {
        try? FileManager.default.removeItem(at: dir)
      }
    }

    static func removeStaleFolders() {
      let fm = FileManager.default
      let tmp = fm.temporaryDirectory
      guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey],
                                                    options: .skipsHiddenFiles) else { return }
      let myPID = ProcessInfo.processInfo.processIdentifier
      let now = Date()
      for item in items {
        let name = item.lastPathComponent
        guard name.hasPrefix(prefix) else { continue }
        let suffix = name.dropFirst(prefix.count)
        if let dash = suffix.firstIndex(of: "-"), let pid = Int32(suffix[..<dash]), pid > 0 {
          if pid == myPID { continue }
          if kill(pid, 0) != 0 && errno == ESRCH {
            try? fm.removeItem(at: item)
          }
        } else if let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(mtime) > 60 {
          try? fm.removeItem(at: item)
        }
      }
    }

    deinit {
      cleanUp()
    }
  }

  /// Bytes all pictures may take together (RAM + disk spill).
  public var budget: Int { didSet { trim(); spillExcessToDisk() } }
  /// Dirty RAM cap for hot JPEGs before spilling older entries to disk.
  private let ramBudget: Int
  public private(set) var totalBytes = 0
  private var residentBytes = 0
  private var nextGeneration: UInt64 = 0
  private var pictures: [UUID: Stored] = [:]
  /// Least recently shown first.
  private var order: [UUID] = []
  private let spillFolder = SpillFolder()
  private let spillQueue = DispatchQueue(label: "com.dewbrowser.page-pictures.spill", qos: .utility)

  /// A picture went (the budget, `remove`), not replaced by a newer one of the same page.
  var onRemove: ((UUID) -> Void)?

  public init(budget: Int = 16 << 20, ramBudget: Int = 2 << 20) {
    self.budget = budget
    self.ramBudget = max(0, ramBudget)
  }

  public var count: Int { pictures.count }
  /// The pages with a picture, least recently shown first.
  public var ids: [UUID] { order }

  /// Fast metadata-only existence check that never touches disk for spilled entries.
  public func hasPicture(for id: UUID) -> Bool {
    pictures[id] != nil
  }

  /// Removes this instance's temporary spill folder (called on clean termination).
  public func cleanUpSpillFolder() {
    spillFolder.cleanUp()
  }

  /// Cleans up spill folders left behind by terminated/crashed previous processes.
  public nonisolated static func removeStaleSpillFolders() {
    DispatchQueue.global(qos: .background).async {
      SpillFolder.removeStaleFolders()
    }
  }

  public func picture(for id: UUID) -> ComebackPicture? {
    guard let stored = pictures[id] else { return nil }
    if let file = stored.spilledFile {
      guard let jpeg = try? Data(contentsOf: file) else {
        remove(id)
        return nil
      }
      var copy = stored.picture
      copy.jpeg = jpeg
      return copy
    }
    return stored.picture
  }

  /// `picture` is `id`'s page's latest: it replaces the one before and counts as just shown. A private page's is never
  /// kept (and any earlier one goes); one larger than the whole budget isn't either.
  public func store(_ picture: ComebackPicture, for id: UUID, isPrivate: Bool) {
    guard !isPrivate, picture.bytes > 0, picture.bytes <= budget else {
      remove(id)
      return
    }
    drop(id)
    nextGeneration &+= 1
    let size = picture.bytes
    pictures[id] = Stored(picture: picture, bytes: size, generation: nextGeneration, spilledFile: nil)
    order.append(id)
    totalBytes += size
    residentBytes += size
    trim(keeping: id)
    spillExcessToDisk(keeping: id)
  }

  /// `id`'s page changed after its picture was taken and was hidden before the next one.
  public func markStale(_ id: UUID) {
    pictures[id]?.picture.isStale = true
  }

  /// `id`'s page was shown: its picture goes last.
  public func touch(_ id: UUID) {
    guard pictures[id] != nil, let index = order.firstIndex(of: id) else { return }
    order.remove(at: index)
    order.append(id)
  }

  public func remove(_ id: UUID) {
    guard drop(id) else { return }
    onRemove?(id)
  }

  @discardableResult
  private func drop(_ id: UUID) -> Bool {
    guard let old = pictures.removeValue(forKey: id) else { return false }
    totalBytes -= old.bytes
    if let file = old.spilledFile {
      spillQueue.async { try? FileManager.default.removeItem(at: file) }
    } else {
      residentBytes -= old.bytes
    }
    order.removeAll { $0 == id }
    return true
  }

  public func removeAll() {
    for id in order { remove(id) }
  }

  private func trim(keeping kept: UUID? = nil) {
    var index = 0
    while totalBytes > budget, index < order.count {
      let id = order[index]
      if id == kept { index += 1; continue }
      remove(id)
    }
  }

  private func spillExcessToDisk(keeping kept: UUID? = nil) {
    let cap = min(budget, ramBudget)
    guard residentBytes > cap else { return }
    var projectedResident = residentBytes
    for id in order {
      if projectedResident <= cap { break }
      if id == kept { continue }
      guard var stored = pictures[id], stored.spilledFile == nil, !stored.picture.jpeg.isEmpty else { continue }
      if stored.spilling {
        projectedResident -= stored.bytes
        continue
      }
      stored.spilling = true
      pictures[id] = stored
      projectedResident -= stored.bytes
      let jpeg = stored.picture.jpeg
      let gen = stored.generation
      let folder = spillFolder
      spillQueue.async { [weak self] in
        guard let file = folder.url(for: id, generation: gen) else {
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              if var cur = self?.pictures[id], cur.generation == gen {
                cur.spilling = false
                self?.pictures[id] = cur
              }
            }
          }
          return
        }
        let wrote = (try? jpeg.write(to: file)) != nil
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            guard let self else {
              if wrote { try? FileManager.default.removeItem(at: file) }
              return
            }
            guard var cur = self.pictures[id], cur.generation == gen else {
              if wrote { self.spillQueue.async { try? FileManager.default.removeItem(at: file) } }
              return
            }
            cur.spilling = false
            if wrote, !self.spillFolder.isClosed {
              self.residentBytes -= cur.bytes
              cur.picture.jpeg = Data()
              cur.spilledFile = file
            } else if wrote {
              self.spillQueue.async { try? FileManager.default.removeItem(at: file) }
            }
            self.pictures[id] = cur
          }
        }
      }
    }
  }

  /// Waits for all queued async disk spills (and their main-actor completions) to finish (unit tests).
  func waitForPendingSpillsForTesting() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      spillQueue.async {
        DispatchQueue.main.async { cont.resume() }
      }
    }
  }

  /// Returns the spilled file URL for `id`, if spilled (unit tests).
  func spilledFileForTesting(for id: UUID) -> URL? {
    pictures[id]?.spilledFile
  }
}
