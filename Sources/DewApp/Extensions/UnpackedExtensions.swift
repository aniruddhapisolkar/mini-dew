import AppKit
import DewCore

// What `dew://unpacked-extensions` (UnpackedExtensionsPage.swift) lists and how an import records it, apart from the
// page's views.

extension ExtensionsSystem {
  /// An import's extensions from folders: kept for the page (icons copied), merged with earlier imports'.
  func recordUnpacked(_ found: [ImportedExtension], browser: String) {
    guard !found.isEmpty else { return }
    unpackedRecord.merge(unpackedStore.entries(found, browser: browser))
    unpackedStore.save(unpackedRecord)
    unpackedOffer = nil // made again, with the new rows, when a page shows them
  }

  /// Those not in Dew yet (the Extensions manager's row, the command bar's).
  var unpackedToAdd: Int {
    let installed = Set(model.installed.map(\.id))
    return unpackedRecord.entries.filter { !installed.contains($0.dewID) }.count
  }

  /// Dew's list changed: an extension Dew added from the page that isn't in Dew any more is no longer Dew's (saved), so
  /// Remove never takes out a copy loaded again another way. Only on a current list (an early empty one isn't).
  func unpackedInstalledDidChange() {
    guard controller.isInstalledListCurrent, !unpackedRecord.entries.isEmpty else { return }
    let installed = Set(model.installed.map(\.id))
    unpackedOffer?.reconcile(installed: installed)
    if unpackedRecord.forgetOwnershipNotIn(installed) { unpackedStore.save(unpackedRecord) }
  }

  /// The page's rows: Dew's list decides which show added; `addedByDew` which can be turned off.
  func unpackedOfferForPage() -> ImportFolderExtensions {
    if let unpackedOffer { return unpackedOffer }
    let installed = Set(model.installed.map(\.id))
    let offer = ImportFolderExtensions(
      extensions: unpackedRecord.entries.map { $0.imported(iconFile: unpackedStore.iconURL($0)) },
      loader: EngineFolderExtensionLoader(extensions: self), installed: installed, owned: unpackedRecord.owned)
    offer.willLoad = { [weak self] ext in self?.expectImportedInstall(ext) ?? ext.isEnabled }
    offer.didLoad = { [weak self] ext, id in
      guard let self else { return }
      // Chrome gave it another id (its folder's path read differently): it lands where this one would have.
      if id != ext.id { self.land(id, as: ext) }
      self.adoptImportedDefault(ext)
    }
    offer.didNotLoad = { [weak self] ext in self?.model.cancelExpectedInstall(ext.id) }
    offer.didChange = { [weak self, weak offer] in
      guard let self, let offer else { return }
      if self.unpackedRecord.setOwned(offer.owned) { self.unpackedStore.save(self.unpackedRecord) }
    }
    unpackedOffer = offer
    return offer
  }

  /// On in every workspace, or off (as it was in the other browser): where the import's other extensions land.
  private func land(_ id: String, as ext: ImportedExtension) {
    model.move(id, to: ext.isEnabled ? .global : .disabled, from: nil)
  }

  /// Opens the page (the one open in this workspace, if there is one).
  func openUnpackedExtensionsPage() { context.openDewPage(.unpackedExtensions) }

  /// The page still opens once by itself (`openUnpackedExtensionsPageAfterSetup`).
  var opensUnpackedPageAfterSetup: Bool { !unpackedRecord.openedAfterSetup && unpackedToAdd > 0 }

  /// Right after setup: the page opens once by itself, when an import found some not in Dew yet ("Open the page
  /// once").
  func openUnpackedExtensionsPageAfterSetup() {
    guard opensUnpackedPageAfterSetup else { return }
    unpackedRecord.openedAfterSetup = true
    unpackedStore.save(unpackedRecord)
    openUnpackedExtensionsPage()
  }
}

extension String {
  /// nil for an empty string.
  var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The engine behind the page's Add: Chrome's "Load unpacked" with the folder, nothing shown
/// (`ExtensionsController.loadUnpacked`), and the model's uninstall to take one out again.
@MainActor
final class EngineFolderExtensionLoader: FolderExtensionLoading {
  let extensions: ExtensionsSystem

  init(extensions: ExtensionsSystem) { self.extensions = extensions }

  func load(_ folder: URL) async -> Result<String, FolderExtensionLoadError> {
    do {
      let id = try await extensions.controller.loadUnpacked(at: folder)
      extensions.installedDidChange()
      return .success(id)
    } catch {
      return .failure(FolderExtensionLoadError("\(error)"))
    }
  }

  func installedIDs() -> Set<String> { Set(extensions.controller.installed.map(\.id)) }

  func remove(_ id: String) async -> Bool {
    do {
      try await extensions.model.uninstall(id)
      extensions.installedDidChange()
      return true
    } catch {
      return false
    }
  }
}
