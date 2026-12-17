import Foundation

/// Where a copy of Dew is, as the person put it there.
enum AppLocation {
  /// `app`'s own bundle: for a copy macOS runs from App Translocation (opened from Downloads before it was moved), the
  /// bundle it was opened from, which stays the same between launches; otherwise `app` itself. Nil when a translocated
  /// copy's own bundle can't be found (the system call is missing or fails).
  static func originalPath(of app: URL) -> String? {
    let path = app.standardizedFileURL.path
    guard path.contains("/AppTranslocation/") else { return path }
    // Security.framework's SecTranslocateCreateOriginalPathForURL (macOS 10.12+), looked up by name: not in the SDK's
    // headers. As Sparkle and LetsMove find a translocated app's own folder.
    typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
    guard let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
          let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return nil }
    let original = unsafeBitCast(symbol, to: Original.self)
    guard let url = original(app as CFURL, nil)?.takeRetainedValue() as URL? else { return nil }
    return url.standardizedFileURL.path
  }
}
