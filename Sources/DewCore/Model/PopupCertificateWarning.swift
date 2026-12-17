import Foundation

/// A Peek's or pop-up's certificate warning (`TabRuntime.popupCertificateWarning(for:)`): its load error while it's a
/// certificate's, for the warning over its card, as a page's error card shows over the page.
@MainActor
@Observable
public final class PopupCertificateWarning {
  public private(set) var error: LoadError?

  public init() {}

  func update(_ state: BrowserState) {
    let error = state.lastError.flatMap { ErrorPageContent.NetError.certErrors.contains($0.code) ? $0 : nil }
    if self.error != error { self.error = error }
  }
}
