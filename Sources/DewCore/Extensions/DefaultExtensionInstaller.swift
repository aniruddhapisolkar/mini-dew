import Foundation
import Observation

/// Installs a password manager or ad blocker picked as Dew's default, with nothing opening: a real store install (it
/// updates from the store), the import's way (`ImportExtensionInstaller`), never its store page. The pick is the
/// consent, as the import's Extensions tick is.
///
/// With a manifest Dew expects (uBlock Origin Lite's, `UBlockOriginLite.expectedManifest`), the install goes with that
/// copy: Chrome installs the store's current version when it asks for no permission the copy doesn't. When it asks for
/// more, Chrome refuses ("Manifest file is invalid"): the current version's manifest is read from the store, and what it
/// asks for beyond the copy goes to Dew's prompt (`askApproval`); Allow installs it, Don't allow leaves it out
/// (`declined`). With none (the password managers), the store's current manifest is read and installed.
///
/// The store unreachable, the engine refusing, or the account closing: `failed`, and a later `install()` (the next
/// launch, Settings' Try again) tries again.
@MainActor
@Observable
public final class DefaultExtensionInstaller {
  public enum State: Equatable, Sendable {
    case idle
    case installing
    case installed
    /// It didn't come in (the reason, for the log: "store unreachable", Chrome's answer, "account closed").
    case failed(String)
    /// Its current version asks for more than Dew expects, and the person said Don't allow.
    case declined
  }

  public let id: String
  public let name: String
  public private(set) var state: State = .idle
  /// Its last try failed, and it hasn't come in since: a retry (Try again, the next launch's) is still a problem being
  /// fixed, not a first install (Settings keeps the "didn't install" banner, with a spinner).
  public private(set) var hasFailed = false

  @ObservationIgnored let store: any WebStoreInstalling
  @ObservationIgnored let manifest: String?
  /// Dew's prompt for what the store's current version asks for beyond the expected manifest (Chrome's lines, the new
  /// ones; none when it can't tell which): true on Allow, false on "Don't allow", nil when it closed with no answer (Esc,
  /// another modal): then the install failed and is tried again later, rather than taken as a no.
  @ObservationIgnored public var askApproval: @MainActor ([String]) async -> Bool? = { _ in nil }

  public init(id: String, name: String, store: any WebStoreInstalling, expectedManifest: String? = nil) {
    self.id = id
    self.name = name
    self.store = store
    self.manifest = expectedManifest
  }

  /// Dew's ad blocker, with the manifest Dew expects.
  public static func uBlockOriginLite(store: any WebStoreInstalling) -> DefaultExtensionInstaller {
    DefaultExtensionInstaller(id: UBlockOriginLite.id, name: UBlockOriginLite.name, store: store,
                              expectedManifest: UBlockOriginLite.expectedManifest)
  }

  /// Installs it unless it's in. One at a time: a call while one runs answers `installing` and changes nothing.
  @discardableResult
  public func install() async -> State {
    guard state != .installing else { return state }
    state = .installing
    let outcome = await run()
    state = outcome
    if case .failed = outcome { hasFailed = true } else { hasFailed = false }
    return outcome
  }

  private func run() async -> State {
    if await store.isInstalled(id) { return .installed }
    var first: (installed: Bool, result: String)?
    if let manifest {
      let answer = await store.install(id, manifest: manifest, name: name)
      if Self.isIn(answer) { return .installed }
      if ImportExtensionInstaller.stoppingResults.contains(answer.result) { return .failed(answer.result) }
      first = answer
    }
    switch await store.currentManifest(id) {
    case .notOnStore:
      return .failed("not on the store")
    case .unreachable:
      return await landedLate(else: "store unreachable")
    case .manifest(let current):
      if let manifest, let first {
        // Chrome refused the copy for another reason than more permissions: no second try with more.
        guard first.result.localizedCaseInsensitiveContains("manifest file is invalid") else {
          return await landedLate(else: first.result)
        }
        let wanted = await store.permissionWarnings(forManifest: current) ?? []
        let had = await store.permissionWarnings(forManifest: manifest) ?? []
        // Chrome refused the copy, so the current version asks for more even when no new line shows here: the prompt
        // asks all the same, never an install unasked.
        switch await askApproval(wanted.filter { !had.contains($0) }) {
        case true?: break
        case false?: return .declined
        case nil: return .failed("asked, no answer")
        }
      }
      let answer = await store.install(id, manifest: current, name: name)
      if Self.isIn(answer) { return .installed }
      if ImportExtensionInstaller.stoppingResults.contains(answer.result) { return .failed(answer.result) }
      return await landedLate(else: answer.result)
    }
  }

  private static func isIn(_ answer: (installed: Bool, result: String)) -> Bool {
    answer.installed || answer.result.contains("already installed")
  }

  /// An install the engine stopped waiting for can land meanwhile: then it's in.
  private func landedLate(else reason: String) async -> State {
    await store.isInstalled(id) ? .installed : .failed(reason)
  }
}
