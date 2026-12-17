import Combine
import ConvexMobile
import DewCore
import Foundation

/// Entry point resolved via `NSClassFromString("DewSyncDoorbellFactory")` when `ConvexDoorbell.start()` loads
/// `DewSync.framework` lazily on demand.
@objc(DewSyncDoorbellFactory)
public final class DewSyncDoorbellFactory: NSObject, ConvexDoorbellDriverFactory, Sendable {
  public override init() { super.init() }

  @MainActor
  public func makeDriver() -> any ConvexDoorbellDriver {
    ConvexMobileDoorbellDriver()
  }
}

@MainActor
final class ConvexMobileDoorbellDriver: ConvexDoorbellDriver {
  private var client: ConvexClient?
  private var subscription: AnyCancellable?
  private var socketState: AnyCancellable?

  func connect(deploymentURL: String, onSocketConnectedChange: @escaping @MainActor (Bool) -> Void) {
    let client = ConvexClient(deploymentUrl: deploymentURL)
    self.client = client
    socketState = client.watchWebSocketState().receive(on: DispatchQueue.main).sink { state in
      MainActor.assumeIsolated { onSocketConnectedChange(state == .connected) }
    }
  }

  func subscribe(
    query: String,
    token: String,
    onRing: @escaping @MainActor (ConvexDoorbell.Ring) -> Void,
    onFailure: @escaping @MainActor (ConvexDoorbell.Failure) -> Void
  ) {
    guard let client else { return }
    subscription = client.subscribe(to: query, with: ["token": token], yielding: ConvexDoorbell.Ring.self)
      .receive(on: DispatchQueue.main)
      .sink(receiveCompletion: { [weak self] completion in
        MainActor.assumeIsolated {
          guard let self, case .failure(let error) = completion else { return }
          self.subscription = nil
          onFailure(Self.mapError(error))
        }
      }, receiveValue: { ring in
        MainActor.assumeIsolated { onRing(ring) }
      })
  }

  func stop() {
    subscription?.cancel()
    subscription = nil
    socketState?.cancel()
    socketState = nil
    client = nil
  }

  private nonisolated static func mapError(_ error: ClientError) -> ConvexDoorbell.Failure {
    switch error {
    case .ConvexError(let data): return .convex(data)
    case .ServerError(let msg): return .server(msg)
    case .InternalError(let msg): return .internalError(msg)
    }
  }
}
