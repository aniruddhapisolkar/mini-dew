import Foundation

/// Objects the private repository keeps on one of Dew's own (`DewExtras`): one per type, made on first use. Public code
/// never reads it; the private side's extensions do (`backend.billing`, say).
public final class ExtrasBag: @unchecked Sendable {
  private let lock = NSLock()
  private var objects: [ObjectIdentifier: AnyObject] = [:]

  public init() {}

  /// The kept `T`, made by `make` the first time.
  public func get<T: AnyObject>(_ make: () -> T) -> T {
    lock.lock()
    if let object = objects[ObjectIdentifier(T.self)] as? T { lock.unlock(); return object }
    lock.unlock()
    let made = make()
    lock.lock()
    defer { lock.unlock() }
    if let object = objects[ObjectIdentifier(T.self)] as? T { return object }
    objects[ObjectIdentifier(T.self)] = made
    return made
  }

  /// The kept `T`, if one was made.
  public func existing<T: AnyObject>(_ type: T.Type) -> T? {
    lock.lock()
    defer { lock.unlock() }
    return objects[ObjectIdentifier(T.self)] as? T
  }

  /// Keeps `object` as the `T` (replacing one kept before).
  public func set<T: AnyObject>(_ object: T?, as type: T.Type = T.self) {
    lock.lock()
    defer { lock.unlock() }
    objects[ObjectIdentifier(T.self)] = object
  }
}
