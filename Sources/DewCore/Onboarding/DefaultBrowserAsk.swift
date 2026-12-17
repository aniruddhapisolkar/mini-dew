import Foundation

/// "Make Dew my default" asks macOS once. Accepting its prompt for http makes Dew the https and HTML handler too (its
/// agent, CoreServicesUIAgent, sets all three); a second call for https was refused ("Unentitled request …") and logged
/// as a failure though Dew had https. https is asked only when Dew has http already and so lacks just https.
@MainActor
public enum DefaultBrowserAsk {
  /// Calls `set` with the one scheme to ask for; throws what `set` throws (Keep, or macOS couldn't ask).
  public static func run(handlesHTTP: Bool, set: (String) async throws -> Void) async throws {
    try await set(handlesHTTP ? "https" : "http")
  }
}
