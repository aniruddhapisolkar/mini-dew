import Foundation
import WebKit

/// WebKit's private notification calls (`WKNotificationManager`, `WKNotification` and the API types they take), looked
/// up by name once: none is linked, so a WebKit without one of them loads Dew as before and its pages simply get no
/// notifications (`WebKitNotifications`). The provider is WebKit's versioned C client (`WKNotificationProviderV0`),
/// which WebKit keeps working across releases by its version field.
struct WebKitNotificationSPI: @unchecked Sendable {
  typealias Ref = UnsafeRawPointer

  let contextGetNotificationManager: @convention(c) (Ref?) -> Ref?
  let sharedServiceWorkerManager: @convention(c) () -> Ref?
  let setProvider: @convention(c) (Ref?, UnsafeRawPointer?) -> Void
  let didShow: @convention(c) (Ref?, UInt64) -> Void
  let didClick: @convention(c) (Ref?, UInt64) -> Void
  let didClose: @convention(c) (Ref?, Ref?) -> Void
  let didUpdatePolicy: @convention(c) (Ref?, Ref?, Bool) -> Void
  let didRemovePolicies: @convention(c) (Ref?, Ref?) -> Void
  let copyTitle: @convention(c) (Ref?) -> Ref?
  let copyBody: @convention(c) (Ref?) -> Ref?
  let copyTag: @convention(c) (Ref?) -> Ref?
  let copyIconURL: @convention(c) (Ref?) -> Ref?
  let getID: @convention(c) (Ref?) -> UInt64
  let getIsPersistent: @convention(c) (Ref?) -> Bool
  let getSecurityOrigin: @convention(c) (Ref?) -> Ref?
  let originCopyToString: @convention(c) (Ref?) -> Ref?
  let originCreateFromString: @convention(c) (Ref?) -> Ref?
  let stringCopyCFString: @convention(c) (CFAllocator?, Ref?) -> Unmanaged<CFString>?
  let stringCreateWithCFString: @convention(c) (CFString) -> Ref?
  let uint64Create: @convention(c) (UInt64) -> Ref?
  let booleanCreate: @convention(c) (Bool) -> Ref?
  let arrayCreate: @convention(c) (UnsafePointer<Ref?>?, Int) -> Ref?
  let dictionaryCreate: @convention(c) (UnsafePointer<Ref?>?, UnsafePointer<Ref?>?, Int) -> Ref?
  let release: @convention(c) (Ref?) -> Void
  // Not needed for notifications to work: nil when missing.
  /// `WKNotificationAlert` (measured on macOS 26.7): 1 default, 2 `silent: true`, 4 `silent: false`.
  let getAlert: (@convention(c) (Ref?) -> UInt32)?
  /// A service worker's notification's data store (`WKWebsiteDataStore(forIdentifier:)`'s id), nil for the default one.
  let copyDataStoreIdentifier: (@convention(c) (Ref?) -> Ref?)?
  let arrayGetSize: (@convention(c) (Ref?) -> Int)?
  let arrayGetItem: (@convention(c) (Ref?, Int) -> Ref?)?
  let uint64GetValue: (@convention(c) (Ref?) -> UInt64)?

  /// The calls, or nil (and the name of the first one missing) when this WebKit lacks any.
  static let loaded: (spi: WebKitNotificationSPI?, missing: String?) = load()

  private static func load() -> (spi: WebKitNotificationSPI?, missing: String?) {
    guard let handle = dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW | RTLD_NOLOAD)
            ?? dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW) else { return (nil, "WebKit") }
    var missing: String?
    func sym<T>(_ name: String, _: T.Type) -> T? {
      guard missing == nil else { return nil }
      guard let p = dlsym(handle, name) else { missing = name; return nil }
      return unsafeBitCast(p, to: T.self)
    }
    typealias R = Ref
    let spi = WebKitNotificationSPI(
      contextGetNotificationManager: sym("WKContextGetNotificationManager", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      sharedServiceWorkerManager: sym("WKNotificationManagerGetSharedServiceWorkerNotificationManager", (@convention(c) () -> R?).self) ?? { nil },
      setProvider: sym("WKNotificationManagerSetProvider", (@convention(c) (R?, UnsafeRawPointer?) -> Void).self) ?? { _, _ in },
      didShow: sym("WKNotificationManagerProviderDidShowNotification", (@convention(c) (R?, UInt64) -> Void).self) ?? { _, _ in },
      didClick: sym("WKNotificationManagerProviderDidClickNotification", (@convention(c) (R?, UInt64) -> Void).self) ?? { _, _ in },
      didClose: sym("WKNotificationManagerProviderDidCloseNotifications", (@convention(c) (R?, R?) -> Void).self) ?? { _, _ in },
      didUpdatePolicy: sym("WKNotificationManagerProviderDidUpdateNotificationPolicy", (@convention(c) (R?, R?, Bool) -> Void).self) ?? { _, _, _ in },
      didRemovePolicies: sym("WKNotificationManagerProviderDidRemoveNotificationPolicies", (@convention(c) (R?, R?) -> Void).self) ?? { _, _ in },
      copyTitle: sym("WKNotificationCopyTitle", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      copyBody: sym("WKNotificationCopyBody", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      copyTag: sym("WKNotificationCopyTag", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      copyIconURL: sym("WKNotificationCopyIconURL", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      getID: sym("WKNotificationGetID", (@convention(c) (R?) -> UInt64).self) ?? { _ in 0 },
      getIsPersistent: sym("WKNotificationGetIsPersistent", (@convention(c) (R?) -> Bool).self) ?? { _ in false },
      getSecurityOrigin: sym("WKNotificationGetSecurityOrigin", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      originCopyToString: sym("WKSecurityOriginCopyToString", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      originCreateFromString: sym("WKSecurityOriginCreateFromString", (@convention(c) (R?) -> R?).self) ?? { _ in nil },
      stringCopyCFString: sym("WKStringCopyCFString", (@convention(c) (CFAllocator?, R?) -> Unmanaged<CFString>?).self) ?? { _, _ in nil },
      stringCreateWithCFString: sym("WKStringCreateWithCFString", (@convention(c) (CFString) -> R?).self) ?? { _ in nil },
      uint64Create: sym("WKUInt64Create", (@convention(c) (UInt64) -> R?).self) ?? { _ in nil },
      booleanCreate: sym("WKBooleanCreate", (@convention(c) (Bool) -> R?).self) ?? { _ in nil },
      arrayCreate: sym("WKArrayCreate", (@convention(c) (UnsafePointer<R?>?, Int) -> R?).self) ?? { _, _ in nil },
      dictionaryCreate: sym("WKDictionaryCreate", (@convention(c) (UnsafePointer<R?>?, UnsafePointer<R?>?, Int) -> R?).self) ?? { _, _, _ in nil },
      release: sym("WKRelease", (@convention(c) (R?) -> Void).self) ?? { _ in },
      getAlert: dlsym(handle, "WKNotificationGetAlert").map { unsafeBitCast($0, to: (@convention(c) (R?) -> UInt32).self) },
      copyDataStoreIdentifier: dlsym(handle, "WKNotificationCopyDataStoreIdentifier").map { unsafeBitCast($0, to: (@convention(c) (R?) -> R?).self) },
      arrayGetSize: dlsym(handle, "WKArrayGetSize").map { unsafeBitCast($0, to: (@convention(c) (R?) -> Int).self) },
      arrayGetItem: dlsym(handle, "WKArrayGetItemAtIndex").map { unsafeBitCast($0, to: (@convention(c) (R?, Int) -> R?).self) },
      uint64GetValue: dlsym(handle, "WKUInt64GetValue").map { unsafeBitCast($0, to: (@convention(c) (R?) -> UInt64).self) })
    return missing == nil ? (spi, nil) : (nil, missing)
  }

  // MARK: Helpers (each releases what it made)

  /// A copied `WKStringRef` as a Swift string (released).
  func string(_ copied: Ref?) -> String? {
    guard let copied else { return nil }
    defer { release(copied) }
    return stringCopyCFString(nil, copied)?.takeRetainedValue() as String?
  }

  func withString<T>(_ value: String, _ body: (Ref?) -> T) -> T {
    let s = stringCreateWithCFString(value as CFString)
    defer { release(s) }
    return body(s)
  }

  /// A `WKArrayRef` of `items` (each item, made by the caller, and the array released after `body`).
  func withArray<T>(_ items: [Ref?], _ body: (Ref?) -> T) -> T {
    let array = items.withUnsafeBufferPointer { arrayCreate($0.baseAddress, $0.count) }
    defer {
      release(array)
      for item in items { release(item) }
    }
    return body(array)
  }

  func origin(_ value: String) -> Ref? { withString(value) { originCreateFromString($0) } }

  /// The `UInt64`s of a `WKArrayRef` WebKit passed (not released: WebKit's).
  func ids(in array: Ref?) -> [UInt64] {
    guard let array, let arrayGetSize, let arrayGetItem, let uint64GetValue else { return [] }
    return (0..<arrayGetSize(array)).compactMap { arrayGetItem(array, $0).map(uint64GetValue) }
  }

  /// `WKNotificationProviderV0`: { int version; const void* clientInfo; show; cancel; didDestroyNotification;
  /// addNotificationManager; removeNotificationManager; notificationPermissions; clearNotifications }, as C lays it
  /// out (the int padded to a pointer). Allocated once per manager and never freed: WebKit copies it, but keeping it
  /// costs 72 bytes.
  static func makeProvider(clientInfo: UnsafeRawPointer?, show: UnsafeRawPointer, cancel: UnsafeRawPointer, destroy: UnsafeRawPointer,
                           permissions: UnsafeRawPointer, clear: UnsafeRawPointer, nop: UnsafeRawPointer) -> UnsafeRawPointer {
    let size = MemoryLayout<UnsafeRawPointer>.size
    let memory = UnsafeMutableRawPointer.allocate(byteCount: size * 9, alignment: MemoryLayout<UnsafeRawPointer>.alignment)
    memory.initializeMemory(as: UInt8.self, repeating: 0, count: size * 9)
    memory.storeBytes(of: Int32(0), as: Int32.self)
    memory.storeBytes(of: clientInfo, toByteOffset: size, as: UnsafeRawPointer?.self)
    for (i, fn) in [show, cancel, destroy, nop, nop, permissions, clear].enumerated() {
      memory.storeBytes(of: fn, toByteOffset: size * (2 + i), as: UnsafeRawPointer.self)
    }
    return UnsafeRawPointer(memory)
  }
}
