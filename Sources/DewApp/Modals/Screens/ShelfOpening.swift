import DewCore
import Foundation

// Opening a shelf, apart from the Shelves sheet's views.

enum ShelfOpening {
  /// Open: the shelf's pages as a folder in this workspace (`BrowserActions.openShelf`), its first page shown. Past
  /// `shelfOpenConfirmLimit` pages it asks first, and Cancel comes back here.
  @MainActor
  static func open(_ shelfID: String, env: CommandEnvironment) {
    guard let library = env.context.shelfLibrary, let shelf = library.shelfItem(shelfID) else { return }
    let count = library.shelfPageCount(shelfID)
    guard count > 0 else { return }
    let name = shelf.isUnsorted ? ShelfItem.unsortedTitle : shelf.displayTitle
    guard count <= BrowserLibrary.shelfOpenConfirmLimit else {
      env.modals.present(.modalAlert(ModalContent(
        title: "Open \(count) pages?", icon: .symbol("books.vertical.fill"),
        text: "They open here, in a folder “\(name)”. The bookmark folder stays as it is.",
        buttons: [
          ModalButton(title: "Open \(count) pages", style: .mainAction) { openNow(shelfID, env: env) },
          ModalButton(title: "Cancel", style: .cancelAction) { env.modals.present(.shelves) },
        ]), large: false))
      return
    }
    openNow(shelfID, env: env)
  }

  @MainActor
  private static func openNow(_ shelfID: String, env: CommandEnvironment) {
    env.modals.dismiss()
    env.context.openShelf(shelfID)
  }
}
