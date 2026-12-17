import AppKit
import DewCore
import Observation

/// "Your buttons", edited in the bars themselves:
/// "Customize Buttons" (a right-click on either bar, the command bar, Settings › General) turns the top bar, the title
/// bar and the sidebar's row editable. Every button wears a − and can be dragged along its place, into another, or off
/// them (a built-in is hidden, anything else removed); a panel under the top bar holds the hidden built-ins, a space (to drag between two buttons) and
/// a search for any command, to drag in or click in; Done (⏎ / Esc) or Reset to default (Esc never resets). Outside it, a right-click on a button offers Remove Button. While editing, every place
/// keeps the layout it has at rest: the −s and outlines are drawn inside the buttons' own frames, the
/// glyphs a little smaller (`glyphScale`), what folds is in the place's "…", to drag out or remove there, and the ones
/// their rule hides now are listed in the panel (Shown when needed, `WhenNeededButton`). The top
/// bar stays shown, the keyboard leaves the page, and the pages (dimmed) don't take clicks.
///
/// The drag is the window's own (AppKit's mouse events on a surface over each button, not drag and drop): a drop off the
/// bars is always seen, so it removes the button. Where it lands comes from the bars' and buttons' frames, which they register here as laid out.
///
/// The editor's state and its edits; its views (the buttons' −s, the panel, the outline) are in ButtonEditor.swift.
@MainActor
@Observable
final class ButtonEditing {
  /// The bars are being customized.
  var isEditing = false { didSet { if isEditing != oldValue { editingChanged() } } }
  /// A button being dragged, from a bar (`source`) or from the panel (nil), and where the pointer is (window points,
  /// from the top left).
  var drag: Drag?

  struct Drag: Equatable {
    var item: ButtonLayout.Item
    var source: ButtonLayout.Place?
    var location: CGPoint
    /// From the panel: a chip of Shown when needed (its place is `source`) let go off the bars changes nothing.
    var fromPanel = false
  }


  /// Where a drop lands.
  enum Target: Equatable {
    /// In a bar, before that button (nil: at its end).
    case bar(ButtonLayout.Place, before: ButtonLayout.Item?)
    /// Off the bars: a bar's button is removed (a built-in hidden).
    case remove
    /// Over the panel: a panel button's click (it's added); a bar's button is removed (a built-in hidden).
    case panel
    /// Nowhere (a panel button let go off the bars and the panel).
    case nothing
  }

  // Where the bars, their buttons, the panel and its buttons are: a view in each, registered as its probe
  // (`setBarProbe`), read when needed as the mouse's own points (window content, from the top left). Reported frames
  // can drift from what's drawn in the title bar after a move.
  @ObservationIgnored private var barProbes: [ButtonLayout.Place: WeakView] = [:]
  @ObservationIgnored private var itemProbes: [ButtonLayout.Place: [ButtonLayout.Item: WeakView]] = [:]
  @ObservationIgnored private var panelProbe: WeakView?
  @ObservationIgnored private var panelItemProbes: [ButtonLayout.Item: WeakView] = [:]
  @ObservationIgnored private var keyMonitor: Any?
  @ObservationIgnored private var closeObserver: NSObjectProtocol?
  /// The window's state (`AppState`): its window, its layout, its modals.
  @ObservationIgnored weak var owner: AppState?
  /// The panel's search has the keyboard (its Esc ends customizing; another field's is that field's).
  @ObservationIgnored var searchHasKeyboard = false
  @ObservationIgnored private var mouseMonitor: Any?
  @ObservationIgnored private var panelPress: (item: ButtonLayout.Item, source: ButtonLayout.Place?, start: CGPoint)?
  /// The panel's Shown when needed chips: where each is, and its place.
  @ObservationIgnored private var whenNeededProbes: [ButtonLayout.Item: WeakView] = [:]
  @ObservationIgnored private var whenNeededPlaces: [ButtonLayout.Item: ButtonLayout.Place] = [:]
  /// The panel's Hidden section: a bar's button held over it lights it up (a drop anywhere on the panel hides it).
  @ObservationIgnored private var hiddenSectionProbe: WeakView?

  final class WeakView {
    weak var view: NSView?
    init(_ view: NSView) { self.view = view }
  }

  /// A probe arrived in a window (`present`) or left it; a probe that left only unregisters itself (a new one may already
  /// stand for the same thing).
  private static func update<Key: Hashable>(_ probes: inout [Key: WeakView], _ key: Key, _ view: NSView, present: Bool) {
    if present { probes[key] = WeakView(view) } else if probes[key]?.view === view || probes[key]?.view == nil { probes[key] = nil }
  }

  func setBarProbe(_ view: NSView, present: Bool, for place: ButtonLayout.Place) { Self.update(&barProbes, place, view, present: present) }

  func setItemProbe(_ view: NSView, present: Bool, for item: ButtonLayout.Item, in place: ButtonLayout.Place) {
    Self.update(&itemProbes[place, default: [:]], item, view, present: present)
  }

  func setPanelProbe(_ view: NSView, present: Bool) {
    if present { panelProbe = WeakView(view) } else if panelProbe?.view === view || panelProbe?.view == nil { panelProbe = nil }
  }

  func setPanelItemProbe(_ view: NSView, present: Bool, for item: ButtonLayout.Item) {
    Self.update(&panelItemProbes, item, view, present: present)
  }

  func setWhenNeededProbe(_ view: NSView, present: Bool, for item: ButtonLayout.Item, in place: ButtonLayout.Place) {
    Self.update(&whenNeededProbes, item, view, present: present)
    if present { whenNeededPlaces[item] = place }
  }

  func setHiddenSectionProbe(_ view: NSView, present: Bool) {
    if present { hiddenSectionProbe = WeakView(view) } else if hiddenSectionProbe?.view === view || hiddenSectionProbe?.view == nil { hiddenSectionProbe = nil }
  }

  /// A bar's built-in is being dragged over the panel's Hidden section: let go, it's hidden. Not a command or a space: let
  /// go there, it's removed (only built-ins wait in Hidden), so the section doesn't offer to keep it.
  var isOverHiddenSection: Bool {
    guard let drag, drag.source != nil, !drag.fromPanel, case .builtIn = drag.item, let frame = Self.frame(hiddenSectionProbe) else { return false }
    return frame.insetBy(dx: -4, dy: -4).contains(drag.location)
  }

  /// A probe's frame now, in the window content's points from its top left (the mouse's); nil when it's not on screen.
  private static func frame(_ probe: WeakView?) -> CGRect? {
    guard let view = probe?.view, let content = view.window?.contentView, !view.isHiddenOrHasHiddenAncestor else { return nil }
    let r = view.convert(view.bounds, to: nil)
    guard r.width > 0, r.height > 0 else { return nil }
    return CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  var barFrames: [ButtonLayout.Place: CGRect] { barProbes.compactMapValues(Self.frame) }
  func itemFrames(_ place: ButtonLayout.Place) -> [ButtonLayout.Item: CGRect] { (itemProbes[place] ?? [:]).compactMapValues(Self.frame) }
  var panelFrame: CGRect? { Self.frame(panelProbe) }
  /// Where the panel's buttons are (the hidden built-ins, the Space, the search's results): a press on one that moves
  /// past 3 pt drags it. Watched from the window's mouse events, as no view over them gets the mouse there (over the
  /// page); the buttons themselves still take their clicks.
  var panelItemFrames: [ButtonLayout.Item: CGRect] { panelItemProbes.compactMapValues(Self.frame) }

  /// Where a button let go at `point` lands: the bar under it (a little beyond its edges too), before the first button
  /// whose middle is past the pointer; else off the bars. The sidebar's row first: the floating panel lies over the page's
  /// row, whose pill starts just after the band's buttons, under the panel (a drop on the panel's row went to the title bar).
  func target(at point: CGPoint, for drag: Drag) -> Target {
    for place in [ButtonLayout.Place.sidebar] + ButtonLayout.Place.bars.filter({ $0 != .sidebar }) {
      guard let bar = barArea(place), bar.insetBy(dx: -8, dy: -10).contains(point) else { continue }
      let frames = itemFrames(place).filter { $0.key != drag.item }.sorted { $0.value.minX < $1.value.minX }
      return .bar(place, before: landing(drag, in: place, before: frames.first { $0.value.midX > point.x }?.key))
    }
    if let panelFrame, panelFrame.contains(point) { return drag.fromPanel ? (drag.source == nil ? .panel : .nothing) : .remove }
    return drag.fromPanel || drag.source == nil ? .nothing : .remove
  }

  /// The button a drop before `before` really lands before, once the layout keeps its order: in the title bar copy link
  /// comes before the person's own buttons and the built-ins moved there (`ButtonLayout.copyLinkFirst`), so one dropped
  /// between the title and copy link lands just after copy link, and copy link dropped after them stays first. The
  /// insertion mark shows that spot. Elsewhere, and for a space, `before` as it is.
  private func landing(_ drag: Drag, in place: ButtonLayout.Place, before: ButtonLayout.Item?) -> ButtonLayout.Item? {
    guard place == .titleBar, !drag.item.isSpace, let app = owner else { return before }
    var layout = app.preferences.buttonLayout
    guard layout.place(drag.item, in: place, before: before, from: drag.source, counting: BarButtons.counting(app)) == nil,
          let at = layout.titleBar.firstIndex(of: drag.item) else { return before }
    return layout.titleBar.indices.contains(at + 1) ? layout.titleBar[at + 1] : nil
  }

  /// A bar and its buttons together (a pill's buttons can run past its own frame).
  private func barArea(_ place: ButtonLayout.Place) -> CGRect? {
    guard let bar = barFrames[place] else { return nil }
    return itemFrames(place).values.reduce(bar) { $0.union($1) }
  }

  /// Where the insertion mark goes for `target`: a thin line before the button it lands before, or after the bar's last.
  /// A button that isn't drawn now (one that applies only sometimes, a command that can't run here, one folded into
  /// "…") has no frame: the mark goes before the first drawn one after it in the place, else after the bar's last.
  func mark(for target: Target) -> CGRect? {
    guard case .bar(let place, let before) = target, let bar = barArea(place) else { return nil }
    let frames = itemFrames(place).filter { $0.key != drag?.item }
    let drawn = before.flatMap { before -> CGRect? in
      if let frame = frames[before] { return frame }
      let list = owner?.preferences.buttonLayout.items(place) ?? []
      guard let at = list.firstIndex(of: before) else { return nil }
      return list[at...].lazy.compactMap { frames[$0] }.first
    }
    let x = drawn?.minX ?? (frames.values.map(\.maxX).max() ?? bar.minX + 4)
    return CGRect(x: x - 1.5, y: bar.minY + 4, width: 3, height: max(12, bar.height - 8))
  }

  /// While customizing, a button's glyph is drawn this much smaller, so its − (inside the button's corner) and the glyph
  /// share the button's own width.
  static let glyphScale: CGFloat = 0.86

  // MARK: Dragging

  /// A drag that ends changing nothing: let go over its own "…" list, or its button left the window mid-drag.
  func cancelDrag() { drag = nil }

  func dragChanged(_ item: ButtonLayout.Item, from source: ButtonLayout.Place?, at location: CGPoint, fromPanel: Bool = false) {
    if drag == nil {
      drag = Drag(item: item, source: source, location: location, fromPanel: fromPanel)
    } else {
      drag?.location = location
    }
  }

  func dragEnded(at location: CGPoint, app: AppState) {
    guard var drag else { return }
    drag.location = location
    let target = target(at: location, for: drag)
    self.drag = nil
    // Not in `withAnimation` (nor is any change of the layout here): it first draws what's pending (the drag's last moves,
    // the pointer's hovers), and a view drawn there sometimes never saw the change made inside it (a space dropped into
    // the docked row stayed undrawn, about 1 drop in 5). The bars animate a change of the layout themselves
    // (`.animation(_:value:)` on the layout).
    switch target {
    case .bar(let place, let before):
      // Back and forward dropped from the panel: put back at the title bar's left.
      if case .builtIn(.backForward) = drag.item {
        app.preferences.buttonLayout.restore(.backForward)
      } else if let refusal = app.preferences.buttonLayout.place(drag.item, in: place, before: before, from: drag.source,
                                                                counting: BarButtons.counting(app)) {
        Self.say(refusal, app: app)
      }
    case .remove:
      if let source = drag.source { Self.remove(drag.item, from: source, app: app) }
    case .panel:
      // Let go over the panel: what its click does (a built-in back in its place, a command at the top bar's end).
      switch drag.item {
      case .builtIn(let b): app.preferences.buttonLayout.restore(b)
      case .command(let id): add(id, app: app)
      case .space: addSpace(app: app)
      case .unknown: break
      }
    case .nothing:
      break
    }
  }


  /// Adds a command's button at the end of a bar (the panel's click: the top bar), or says why not.
  func add(_ command: CommandID, to place: ButtonLayout.Place = .topBar, app: AppState) {
    let item = ButtonLayout.Item.command(command)
    guard !app.preferences.buttonLayout.items(place).contains(item) else { return }
    if let refusal = app.preferences.buttonLayout.place(item, in: place, counting: BarButtons.counting(app)) { Self.say(refusal, app: app) }
  }

  /// Removes a button from its place (its −, Remove, dragged off; a built-in is hidden), with a toast ("Hid Side page",
  /// "Removed Rename page") whose Undo (⌘Z too) puts it back where
  /// it was: the − disc covers much of a title-bar button, so a click meant for the button can remove it.
  static func remove(_ item: ButtonLayout.Item, from place: ButtonLayout.Place, app: AppState) {
    let list = app.preferences.buttonLayout.items(place)
    guard let index = list.firstIndex(of: item) else { return }
    let next = list.indices.contains(index + 1) ? list[index + 1] : nil
    app.preferences.buttonLayout.remove(item, from: place)
    guard !app.preferences.buttonLayout.items(place).contains(item) else { return }
    // The panel's search let go of the keyboard: with its typing still undoable, Edit ▸ Undo (⌘Z) would take that back
    // (`EditUndo`) rather than the button just taken away.
    app.buttonEditing.searchLetsGoOfKeyboard()
    let name = BarButtons.title(item, app: app)
    // A built-in goes to the panel's Hidden; a command or a space is gone (the pick of "Hidden").
    let hidden: Bool = { if case .builtIn = item { return true } else { return false } }()
    let title = "\(hidden ? "Hid" : "Removed") \(name)"
    // The top bar's buttons only.
    app.effects.registerUndo(title: title, menuName: hidden ? "Hide Button" : "Remove Button", stack: false, scope: .none, undo: { [weak app] in
      guard let app else { return }
      if case .builtIn(.backForward) = item {
        app.preferences.buttonLayout.restore(.backForward)
        return
      }
      // Before the one that followed it, while that's still there; else at the place's end.
      let layout = app.preferences.buttonLayout
      let before = next.flatMap { layout.items(place).contains($0) ? $0 : nil }
      if let refusal = app.preferences.buttonLayout.place(item.isSpace ? .newSpace : item, in: place, before: before,
                                                          counting: BarButtons.counting(app)) {
        Self.say(refusal, app: app)
      }
    }, cleanup: nil)
    app.effects.present(toast: ActionToast(title: title, icon: "minus.circle", showsUndo: true))
  }

  static func say(_ refusal: ButtonLayout.Refusal, app: AppState) {
    switch refusal {
    case .full(let place):
      let limit = place == .sidebar ? "The sidebar takes \(ButtonLayout.maxOwnSidebarButtons) of your own."
        : "Each bar takes \(ButtonLayout.maxOwnButtons) of your own."
      app.toasts.post(Toast(title: "The \(place.title.lowercased()) is full", text: limit, icon: "rectangle.badge.xmark", iconColorRole: .failure))
    case .fixed(.sidebarToggle):
      app.toasts.post(Toast(title: "The sidebar button stays at the left", icon: "sidebar.left", iconColorRole: .failure))
    case .fixed:
      app.toasts.post(Toast(title: "Back and forward stay at the left", icon: "arrow.left", iconColorRole: .failure))
    case .home(let b):
      // Customize Buttons edits the bars only: this is the sidebar rows' own (Dew Agent and `dew buttons`).
      app.toasts.post(Toast(title: "\(b.title) stays in \(b.defaultPlace.phrase)", icon: "rectangle.badge.xmark", iconColorRole: .failure))
    case .edge:
      sayWhereSpacesGo(app)
    case .already(let place):
      app.toasts.post(Toast(title: "Already in the \(place.title.lowercased())", text: "Drag it from there to move it.",
                            icon: "checkmark.circle", iconColorRole: .failure))
    // Page rows are Dew Agent's and `dew buttons`' only: Customize Buttons never drops there.
    case .notOnePage:
      app.toasts.post(Toast(title: "Page rows take buttons that act on their page", icon: "rectangle.badge.xmark", iconColorRole: .failure))
    case .noSpace:
      app.toasts.post(Toast(title: "Page rows have no room for a space", icon: "rectangle.badge.xmark", iconColorRole: .failure))
    }
  }

  /// The panel's Space clicked: one in the top bar's last free gap between two buttons, counting from its end (it sets
  /// the last button or buttons apart), or why not.
  func addSpace(app: AppState) {
    let items = app.preferences.buttonLayout.topBar
    for index in items.indices.reversed() where index > 0 && !items[index].isSpace && !items[index - 1].isSpace {
      var layout = app.preferences.buttonLayout
      if layout.place(.newSpace, in: .topBar, before: items[index]) == nil {
        app.preferences.buttonLayout = layout
        return
      }
    }
    Self.sayWhereSpacesGo(app)
  }

  /// A space just after `item` in `place` (VoiceOver's Add a space after), or why not.
  func addSpace(after item: ButtonLayout.Item, in place: ButtonLayout.Place, app: AppState) {
    let items = app.preferences.buttonLayout.items(place)
    guard let index = items.firstIndex(of: item) else { return }
    let next = items.indices.contains(index + 1) ? items[index + 1] : nil
    guard let next else { return Self.sayWhereSpacesGo(app) }
    if let refusal = app.preferences.buttonLayout.place(.newSpace, in: place, before: next) { Self.say(refusal, app: app) }
  }

  static func sayWhereSpacesGo(_ app: AppState) {
    app.toasts.post(Toast(title: "Drag a space between two buttons", icon: "square.dashed", iconColorRole: .failure))
  }

  // MARK: Editing

  /// While customizing, the panel's search gives the keyboard to the window (as when customizing began).
  func searchLetsGoOfKeyboard() {
    if isEditing, searchHasKeyboard { owner?.window?.makeFirstResponder(nil) }
  }

  /// Ends customizing; the page gets the keyboard back (not when the window is closing).
  func done(refocus: Bool = true) {
    let was = isEditing
    // The panel's search would keep the keyboard (its field editor), and the page never takes it from a text view.
    if was, searchHasKeyboard { owner?.window?.makeFirstResponder(nil) }
    withAppAnimation(.fastSnap) {
      drag = nil
      isEditing = false
    }
    if was, refocus { owner?.refocusDisplayedPage() }
  }

  /// While customizing: the top bar stays shown (`LayoutState.customizingButtons`), the keyboard leaves the page (the
  /// window is first responder), Esc and ⏎ end it (Esc never resets), and closing the window ends it.
  private func editingChanged() {
    owner?.layout.customizingButtons = isEditing
    if isEditing {
      // The keyboard leaves the page (and the command bar's field): keys don't reach it while customizing.
      owner?.window?.makeFirstResponder(nil)
      if keyMonitor == nil {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
          self?.handle(event) ?? event
        }
      }
      if mouseMonitor == nil {
        // Pointer action: buttons-customize-drag
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
          self?.watchPanel(event)
          return event
        }
      }
      if closeObserver == nil, let window = owner?.window {
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
          [weak self] _ in MainActor.assumeIsolated { self?.done(refocus: false) }
        }
      }
    } else {
      if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
      keyMonitor = nil
      if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
      mouseMonitor = nil
      panelPress = nil
      if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
      closeObserver = nil
    }
  }

  /// A panel button pressed and moved past 3 pt is dragged (`panelItemFrames`); the events go on as they were.
  private func watchPanel(_ event: NSEvent) {
    guard let window = owner?.window, event.window === window, let content = window.contentView else { return }
    let p = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
    switch event.type {
    case .leftMouseDown:
      // A Shown when needed chip moves from its place; the others come in from outside the bars.
      let hidden = whenNeededProbes.compactMapValues(Self.frame).first { $0.value.contains(p) }.map { ($0.key, whenNeededPlaces[$0.key], p) }
      panelPress = hidden ?? panelItemFrames.first { $0.value.contains(p) }.map { ($0.key, nil, p) }
    case .leftMouseDragged:
      guard let press = panelPress else { return }
      if drag == nil, hypot(p.x - press.start.x, p.y - press.start.y) < 3 { return }
      dragChanged(press.item, from: press.source, at: p, fromPanel: true)
    case .leftMouseUp:
      defer { panelPress = nil }
      guard panelPress != nil, drag != nil, let app = owner else { return }
      dragEnded(at: p, app: app)
    default:
      break
    }
  }

  /// Esc and ⏎ in this window only, and not while a modal shows over it (the command bar, Settings…) or a field is
  /// composing (an input method's marked text). ⏎ in the panel's search is the search's: it adds the top result.
  /// Returns the event to pass it on, nil when it ended customizing.
  func handle(_ event: NSEvent) -> NSEvent? {
    guard isEditing, let owner, let window = owner.window, event.window === window else { return event }
    guard !owner.cards.anyShownInWindow, owner.commandSystem?.env.modals.modal == nil else { return event }
    let field = window.firstResponder as? NSTextView
    if field?.hasMarkedText() == true { return event }
    switch event.keyCode {
    case 53:
      // Another field's Esc is its own (the find bar, a sidebar rename, Dew Agent's field); the panel's search, or none, ends it.
      if field != nil, !searchHasKeyboard { return event }
      done()
      return nil
    case 36, 76:
      if field != nil { return event }
      done()
      return nil
    default:
      return event
    }
  }
}

// MARK: - Shown when needed

/// A button in its place that its rule hides now (`BarButtons.applies`, the title bar's back / forward, one of
/// the person's own commands that can't run here): while customizing the bars show what they show at rest, and the panel
/// lists these with when they show and where they are.
struct WhenNeededButton: Identifiable, Hashable {
  let item: ButtonLayout.Item
  let place: ButtonLayout.Place
  /// When it shows ("while there are downloads").
  let note: String
  /// Where it is ("In the top bar, after Ask Dew").
  let position: String
  var id: String { "\(place.rawValue).\(item.token)" }

  /// This window's, in the places' order and each place's.
  @MainActor static func all(_ app: AppState) -> [WhenNeededButton] {
    let layout = app.preferences.buttonLayout
    let env = app.commandSystem?.env
    var out: [WhenNeededButton] = []
    for place in ButtonLayout.Place.bars {
      for item in layout.items(place) {
        guard let note = note(item, in: place, app: app) else { continue }
        out.append(WhenNeededButton(item: item, place: place, note: note,
                                position: position(of: item, in: layout.items(place), place: place, env: env, library: app.library)))
      }
    }
    return out
  }

  /// Why `item` doesn't show in `place` now, or nil when it does (or never does: a space, a newer build's token).
  @MainActor private static func note(_ item: ButtonLayout.Item, in place: ButtonLayout.Place, app: AppState) -> String? {
    switch item {
    case .space, .unknown:
      return nil
    case .command(let id):
      guard !BarButtons.runs(id, app: app) else { return nil }
      return UserCommands.whyHidden(id, in: app.library, workspaceID: app.currentWorkspace?.id,
                                    askDewOn: app.backend?.ai.isOn(.chat) != false) ?? "when it can run here"
    case .builtIn(let b):
      switch (b, place) {
      case (.backForward, _):
        guard let tab = app.mainPaneTab else { return nil }
        return app.runtime.canGoBack(tab) || tab.liveState.canGoForward ? nil : "once the page has history"
      default:
        guard !BarButtons.applies(b, app: app) else { return nil }
        switch b {
        case .downloads: return "while there are downloads"
        // The other built-ins always apply.
        default: return nil
        }
      }
    }
  }

  @MainActor private static func position(of item: ButtonLayout.Item, in list: [ButtonLayout.Item], place: ButtonLayout.Place,
                                          env: CommandEnvironment?, library: BrowserLibrary?) -> String {
    let name = place == .sidebar ? "the sidebar's row" : "the \(place.title.lowercased())"
    guard let index = list.firstIndex(of: item),
          let previous = list[..<index].last(where: { item in
            if case .unknown = item { return false }
            return !item.isSpace
          }) else { return "At the start of \(name)" }
    let after = previous == .builtIn(.sidebarToggle) ? "the sidebar button" : BarButtons.describe(previous, env: env, library: library).title
    return "In \(name), after \(after)"
  }
}
