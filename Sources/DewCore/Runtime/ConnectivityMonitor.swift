import Foundation
import Network

/// Whether the Mac has a usable connection (`NWPathMonitor`), told on the main actor once at start and then each time the
/// answer changes. The error card retries a page at once when it comes back (`ErrorAutoRetry.setOnline`).
@MainActor
public final class ConnectivityMonitor {
  private let monitor = NWPathMonitor()
  private var online: Bool?
  public var onChange: (@MainActor (Bool) -> Void)?

  public init() {}

  public func start() {
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied
      Task { @MainActor [weak self] in self?.update(online) }
    }
    monitor.start(queue: DispatchQueue(label: "com.dewbrowser.macos.connectivity", qos: .utility))
  }

  /// Another account's data opens in this process: this one stops (an `NWPathMonitor` can't start again).
  public func stop() {
    onChange = nil
    monitor.cancel()
  }

  private func update(_ online: Bool) {
    guard online != self.online else { return }
    self.online = online
    onChange?(online)
  }
}
