import AppKit
import DewCore

/// The page's picture for its comeback after being freed to save memory (`PageComebacks`, `DewBrowser+Picture.h`).
extension CEFBrowserHandle: PagePictureCapturing {
  func capturePicture(quality: Int, timeout: TimeInterval) async -> PagePictureResult {
    await withCheckedContinuation { c in
      core.capturePicture(withQuality: quality, timeout: timeout) { jpeg, size, timings in
        guard let jpeg else {
          // Not asked while Chromium still holds the previous request: busy, not a failure.
          c.resume(returning: timings["outstanding"]?.boolValue == true ? .busy : .failed)
          return
        }
        c.resume(returning: .picture(PagePictureCapture(jpeg: jpeg, pixelSize: size, totalMillis: timings["total"]?.doubleValue ?? 0,
                                                        mainMillis: timings["main"]?.doubleValue ?? 0,
                                                        decodeMillis: timings["decode"]?.doubleValue ?? 0)))
      }
    }
  }
}
