import AppKit
import DewCore

/// Where saved pages go, on the second ⌘S (Modals/Screens/ShelfPickerModalView.swift's `ShelfPickerModalView`, in
/// AppKit): the app's list modal (`ModalSearchList`) with the books' icon, its rows
/// Unsorted, each shelf and the folders inside it as paths ("Recipes › Baking"), "Here" at the right of a place every page
/// is in, then "Remove from Shelves" while any is on Shelves; typing filters them, and a name no shelf has offers
/// "New shelf: <name>". A pick moves the pages there (and only there; when that takes them off other places, "Moved to …"
/// with Undo); ⌥⏎ or an ⌥-click puts them there too, keeping them where they are, and while ⌥ is held the highlighted row
/// says "Also here". Every page selected in the sidebar goes at once (`Commands.savablePages`).
@MainActor
enum ShelfPicker {
  static func view(for modal: Modal, env: CommandEnvironment, app: AppState) -> NSView? {
    guard case .shelfPicker(let request) = modal else { return nil }
    let placeholder = request.pages.count > 1 ? "Choose a folder for \(request.pages.count) pages" : "Choose a folder, or type a new one's name"
    let list = ModalSearchList(env: env, app: app, placeholder: placeholder, iconName: "books.vertical.fill",
                                   options: options(request, env: env),
                                   searchOptionsOverride: { text in newShelfOption(text, request: request, env: env) })
    list.setAccessibilityIdentifier("shelves.picker")
    // The options are read again whenever the shelves change while it's open (a page saved or a shelf made elsewhere):
    // the rows follow, what's typed stays.
    let observation = StateObservation(read: {
      guard let library = env.context.shelfLibrary else { return }
      _ = library.shelfPlaces
      for page in request.pages { _ = library.shelvedPages(for: page.url) }
    }, changed: { [weak list] _ in list?.replaceOptions(options(request, env: env)) })
    objc_setAssociatedObject(list, &observationKey, observation, .OBJC_ASSOCIATION_RETAIN)
    return list
  }

  private nonisolated(unsafe) static var observationKey: UInt8 = 0

  /// `ShelfPickerModalView.icon`: one of Dew's own symbols by its name, else an SF Symbol name or an emoji.
  static func icon(_ name: String) -> IconSpec { DewSymbol(rawValue: name).map { .custom($0.rawValue) } ?? .symbol(name) }

  private static func options(_ request: ShelfPickerRequest, env: CommandEnvironment) -> [ModalOption] {
    guard let library = env.context.shelfLibrary else { return [] }
    let pages = request.pages
    let here = pages.map { Set(library.shelvedPages(for: $0.url).compactMap(\.parentID)) }.reduce(nil as Set<String>?) { all, page in
      all.map { $0.intersection(page) } ?? page
    } ?? []
    var options = library.shelfPlaces.map { place -> ModalOption in
      // Where the pages are already, ⌥ adds nothing: the row keeps saying "Here".
      let isHere = here.contains(place.id)
      return ModalOption(title: place.path, rightText: isHere ? "Here" : nil, icon: icon(place.icon),
                             optionRightText: isHere ? nil : "Also here", optionAction: {
        for page in pages { library.alsoPlacePage(url: page.url, title: page.title, in: place.id) }
      }) {
        env.context.moveOnShelves(pages, to: place.id, placeName: place.path, madeShelf: false)
      }
    }
    if pages.contains(where: { library.isShelved($0.url) }) {
      options.append(ModalOption(title: "Remove from Bookmarks", icon: .symbol("trash")) {
        let ids = pages.flatMap { library.shelvedPages(for: $0.url).map(\.id) }
        env.context.removeFromShelves(ids, toastTitle: "Removed from Bookmarks", menuName: "Remove from Bookmarks", subtitle: subtitle(pages))
      })
    }
    return options
  }

  /// `ShelfPickerModalView.subtitle`: the page's title, or how many pages.
  static func subtitle(_ pages: [ShelfPickerRequest.Page]) -> String {
    pages.count == 1 ? pages[0].title : "\(pages.count) pages"
  }

  /// A typed name no shelf has: "New shelf: <name>" makes it and moves the pages there (⌥: puts them there too).
  private static func newShelfOption(_ text: String, request: ShelfPickerRequest, env: CommandEnvironment) -> [ModalOption] {
    guard let library = env.context.shelfLibrary else { return [] }
    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty,
          !library.shelfPlaces.contains(where: { $0.isShelf && $0.path.caseInsensitiveCompare(name) == .orderedSame }) else { return [] }
    let pages = request.pages
    return [ModalOption(title: "New folder: \(name)", icon: .symbol("plus"), optionRightText: "Also here",
                            optionAction: {
      let shelf = library.addShelf(title: name)
      for page in pages { library.alsoPlacePage(url: page.url, title: page.title, in: shelf.id) }
    }) {
      let shelf = library.addShelf(title: name)
      env.context.moveOnShelves(pages, to: shelf.id, placeName: shelf.title, madeShelf: true)
    }]
  }
}
