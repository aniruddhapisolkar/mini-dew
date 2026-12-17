import Foundation

/// A WebKit page's try of its failed load (`retryFailedLoad`: the error card's own retries, Try Again). Its card stays
/// through it, until it commits or fails, as a Chromium page's does: the handle keeps the error as a load starts only
/// while this says that load is the try. Every main-frame navigation is decided first (`decidePolicyFor`): one to another
/// address ends the try, so a try that never starts (canceled, handed to another app, saved as a download, or replaced
/// by another load) can't keep the card over the next page.
public struct WebKitFailedLoadRetry: Equatable, Sendable {
  /// The address being tried, until its load starts or another navigation is decided.
  public private(set) var url: URL?

  public init() {}

  /// A try of `url` goes out (before its load is asked for).
  public mutating func trying(_ url: URL) { self.url = url }

  /// A main-frame navigation to `url` was decided: one to another address ends the try.
  public mutating func decided(_ url: URL) {
    if self.url != url { self.url = nil }
  }

  /// A main-frame load started: whether it's the try, whose error stays. The try ends either way.
  public mutating func started() -> Bool {
    defer { url = nil }
    return url != nil
  }

  /// The load committed or failed.
  public mutating func ended() { url = nil }
}
