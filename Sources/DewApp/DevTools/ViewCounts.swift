import AppKit
import Darwin
import MachO
import ObjectiveC
import QuartzCore

@_silgen_name("swift_demangle")
private func swift_demangle(_ mangled: UnsafePointer<CChar>, _ length: Int, _ output: UnsafeMutablePointer<CChar>?,
                            _ outputSize: UnsafeMutablePointer<Int>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

/// `DEW_COUNTS=1`: a measuring switch for page-speed runs. Counts, by class, every view laid out
/// (`NSView.layout`), every view drawn (`NSView.draw(_:)` through `displayIfNeeded`) and every layer whose contents
/// were redrawn (`CALayer.display`), every observation that fired (`StateObservation`, by where it was made,
/// `File:line`) and every one that fired for a write of the same value and so did nothing (`init(value:…)`), and prints
/// the busiest every 5 s to stderr as `dew.counts <seconds> layout … | draw … | display … | fires … | unchanged … |
/// changed … | laid out for … | intrinsic … | writes …` (`ViewCountsWrites`). A Speedometer run with it says which of
/// the app's views redo work while a page runs: what makes each commit heavy. Off, nothing is swapped.
@MainActor
enum ViewCounts {
  static let isOn = ProcessInfo.processInfo.environment["DEW_COUNTS"] == "1"
  nonisolated(unsafe) static var layouts: [String: Int] = [:]
  nonisolated(unsafe) static var draws: [String: Int] = [:]
  nonisolated(unsafe) static var displays: [String: Int] = [:]
  nonisolated(unsafe) static var fires: [String: Int] = [:]
  nonisolated(unsafe) static var unchangedFires: [String: Int] = [:]
  /// For a value-based observation that changed: which of its `Reads` fields did (`Site#field`).
  nonisolated(unsafe) static var changedFields: [String: Int] = [:]
  /// Why the window's root view, the top bar and the title pill were laid out, one count per layout (its total is theirs):
  /// `View<caller<caller's caller@Site`, the write that set its `needsLayout` while it was off (the first two frames of
  /// Dew's own code past AppKit's; `@File:line`, the observation whose `changed` was running), or, with no such write
  /// since its last layout, `View<(resized)` (its size changed: a parent's layout set its frame) or `View<(no mark)`
  /// (marked some other way: AppKit's own pass, a mark made without the setter). `(AppKit)` as the caller: a write from
  /// AppKit with no Dew code under it but the run loop. A frame set by a parent's layout can read as that parent
  /// (`…<RootView.layoutShell`) rather than `(resized)`, when AppKit marks the view through the setter. What lays the
  /// whole shell out again while a page runs. A marker whose `needsLayout` was cleared with no layout after it (a view
  /// leaving its window) is kept, and names the next layout if no write marks the view before it: rare.
  nonisolated(unsafe) static var laidOutFor: [String: Int] = [:]
  /// For each watched view marked since its last layout, who marked it.
  nonisolated(unsafe) static var markers: [ObjectIdentifier: String] = [:]
  /// Each watched view's size at its last layout.
  nonisolated(unsafe) static var laidSizes: [ObjectIdentifier: CGSize] = [:]
  /// The observation whose `changed` is running (`File:line`), while one is.
  nonisolated(unsafe) static var firingSite: String?
  /// A return address's name, as `callers` makes it.
  nonisolated(unsafe) private static var names: [UInt: String?] = [:]
  /// `invalidateIntrinsicContentSize` by class (a label's words set again lays its superviews out).
  nonisolated(unsafe) static var intrinsic: [String: Int] = [:]
  /// Writes of the state the shell's views read, by property (`ViewCountsWrites`).
  nonisolated(unsafe) static var writes: [String: Int] = [:]
  private static var started = false
  private static var timer: Timer?
  private static let start = CACurrentMediaTime()

  static func startIfAsked() {
    guard isOn, !started else { return }
    started = true
    swap(NSView.self, #selector(NSView.layout), #selector(NSView.viewCounts_layout))
    swap(NSView.self, #selector(NSView.draw(_:)), #selector(NSView.viewCounts_draw(_:)))
    swap(CALayer.self, #selector(CALayer.display), #selector(CALayer.viewCounts_display))
    swap(NSView.self, #selector(setter: NSView.needsLayout), #selector(NSView.viewCounts_setNeedsLayout(_:)))
    swap(NSView.self, #selector(NSView.invalidateIntrinsicContentSize), #selector(NSView.viewCounts_invalidateIntrinsicContentSize))
    timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
      MainActor.assumeIsolated { report() }
    }
    // And what's counted since the last report as the process exits (a quit, or the E2E runner's `exit`): a short spec
    // (a few seconds) printed nothing. Only on the main thread (where the counts are kept).
    atexit {
      guard Thread.isMainThread else { return }
      MainActor.assumeIsolated { ViewCounts.reportAtExit() }
    }
  }

  private static func reportAtExit() { report() }

  private static func swap(_ cls: AnyClass, _ original: Selector, _ replacement: Selector) {
    guard let a = class_getInstanceMethod(cls, original), let b = class_getInstanceMethod(cls, replacement) else { return }
    method_exchangeImplementations(a, b)
  }

  /// The views whose markers `laidOutFor` counts, by a short name.
  ///
  /// To watch a view, add one `case is YourView: "ShortName"` line under its area's comment. A line per view keeps two
  /// additions apart, so they merge without a conflict. A subclass listed after its superclass is counted under the
  /// superclass's name.
  nonisolated static func watched(_ view: NSView) -> String? {
    switch view {
    case is RootView: "Root"
    case is TopBar: "TopBar"
    case is TitlePill: "Pill"
    // Shell, window, page content
    case is ModalLayerHostingView: "ShellModalLayer"
    case is ShellModalLayer: "ShellModals"
    // Sidebar and workspaces
    // Top bar
    // Command modals, sheets, command bar
    // Settings, account, sign-in
    case is SettingsLookPicture: "ThemePicture"
    // Extensions, passwords, autofill
    // Dew Agent
    // Shared kit
    case is Toasts: "Toasts"
    case is ToastHostingView: "ToastLayer"
    case is SplitHome: "SideHome"
    case is DownloadsSide: "Downloads"
    case is TabDragPreview: "DragPreview"
    // Others
    case is ExtensionPillCluster: "ExtPill"
    case is ExtensionAnchoredPopupLayer: "ExtPopup"
    case is ExtensionsManager: "ExtManager"
    case is UnpackedExtensionsPage: "Unpacked"
    case is AcknowledgementsPage: "Acknowledgements"
    case is MissionControlOverlayView: "MissionControlOverlay"
    case is MissionControlBlur: "MissionControlBlur"
    case is PasswordsPage: "Passwords"
    case is PreferencesView: "Settings"
    case is SettingsPage: "SettingsPage"
    case is SignInCard: "SignInCard"
    case is SignInModal: "SignInModal"
    case is ModalLayer: "ModalLayer"
    case is LazySearch: "LazySearch"
    case is PromptCard: "PromptCard"
    case is ModalSearchList: "ModalList"
    case is Shelves: "Shelves"
    case is ReportSheet: "Report"
    case is PageCard: "Card"
    case is MiniWindowRoot: "MiniRoot"
    case is Sidebar: "Sidebar"
    case is TabRow: "TabRow"
    case is FolderRow: "FolderRow"
    case is DividerRow: "DividerRow"
    case is WorkspaceTitle: "WorkspaceTitle"
    case is WorkspaceActions: "WorkspaceActions"
    case is Favorites: "Applets"
    case is WorkspaceColumn: "WorkspaceColumn"
    case is WorkspaceColumn.Tile: "WorkspaceTile"
    case is WorkspaceRowView: "WorkspaceRow"
    case is WorkspaceRowTitle: "WorkspaceRowTitle"
    case is WorkspaceRowTile: "WorkspaceRowTile"
    case is NowPlayingCard: "NowPlaying"
    case is FolderPeekList: "FolderPeek"
    // The kept cheat sheet.
    case is CheatSheet: "CheatSheet"
    // The private side's views, by their class's name (`Private/`).
    default: String(describing: type(of: view)) == "UIPointCardView" ? "UIPointCard" : nil
    }
  }

  /// The first two frames of Dew's own code in a stack (the app's binary, DewCore, DewEngine; past AppKit, the system's,
  /// Swift's thunks and this file's own swaps), demangled and short: who asked. a Debug `make build` doesn't strip, so internal and
  /// private functions keep their names; a small one inlined into its caller (a `didSet`) reads as that caller. A frame
  /// far past its nearest symbol (a stripped build) says so with its offsets (`name+0x…@0x…`, in the binary).
  nonisolated static func callers(_ addresses: [NSNumber]) -> String {
    var found: [String] = []
    for number in addresses.dropFirst(1) where found.count < 2 {
      let address = number.uintValue
      let name: String?
      if let known = names[address] {
        name = known
      } else {
        name = frameName(address)
        names[address] = name
      }
      guard let name else { continue }
      if name == "main" { break }  // the run loop: nothing of Dew's asked
      // The observation machinery: `@Site` already names it, so the slot goes to a real caller.
      if name.hasPrefix("StateObservation.") || name.hasPrefix("UpdateCycle.") { continue }
      if name != found.last { found.append(name) }  // an `@objc` thunk and the method it calls read as one
    }
    return found.isEmpty ? "(AppKit)" : found.joined(separator: "<")
  }

  /// A frame's short name, or nil for one that isn't Dew's own (or is a thunk or one of this file's swaps).
  private nonisolated static func frameName(_ address: UInt) -> String? {
    guard let pointer = UnsafeRawPointer(bitPattern: address) else { return nil }
    var info = Dl_info()
    guard dladdr(pointer, &info) != 0, let path = info.dli_fname.map({ String(cString: $0) }) else { return nil }
    let base = UInt(bitPattern: info.dli_fbase)
    guard ownImage(path, base: base) else { return nil }
    let symbol = info.dli_sname.map { String(cString: $0) } ?? ""
    if symbol.contains("viewCounts_") { return nil }
    // The run loop's bottom: `main`, or in a Debug build the debug dylib's entry point the stub's `main` calls.
    if symbol == "main" || symbol == "_main" || symbol.hasSuffix("_debug_main_executable_dylib_entry_point") { return "main" }
    let full = symbol.isEmpty ? "?" : demangle(symbol)
    for thunk in ["thunk for ", "reabstraction thunk", "partial apply for ", "outlined "] where full.hasPrefix(thunk) {
      return nil
    }
    var label = short(full)
    let start = UInt(bitPattern: info.dli_saddr)
    if start == 0 || address - start > 4096 {
      label += "+0x\(String(start == 0 ? 0 : address - start, radix: 16))@0x\(String(address - base, radix: 16))"
    }
    return label
  }

  /// The app's own code: its main binary (or, in a Debug build, the `Dew.debug.dylib` beside it), or the DewCore /
  /// DewEngine frameworks inside it.
  private nonisolated static func ownImage(_ path: String, base: UInt) -> Bool {
    if base != 0, base == mainImageBase { return true }
    let file = (path as NSString).lastPathComponent
    return file == "DewCore" || file == "DewEngine" || file == debugImage  // a Debug build's app code
  }

  /// A Debug build's app code: `Dew.debug.dylib`, beside the main binary (a stub that loads it).
  private nonisolated static let debugImage = (Bundle.main.executableURL?.lastPathComponent ?? "Dew") + ".debug.dylib"

  /// The main binary's load address (dyld's image 0).
  private nonisolated static let mainImageBase: UInt = UInt(bitPattern: _dyld_get_image_header(0))

  private nonisolated static func demangle(_ symbol: String) -> String {
    let mangled = symbol.hasPrefix("_$s") ? String(symbol.dropFirst()) : symbol
    guard mangled.hasPrefix("$s") else { return symbol }
    guard let out = mangled.withCString({ swift_demangle($0, strlen($0), nil, nil, 0) }) else { return symbol }
    defer { free(out) }
    return String(cString: out)
  }

  /// `Dew.TitlePill.layout() -> ()` → `TitlePill.layout`; `Dew.RootView.(layoutShell in _9F…)() -> ()` →
  /// `RootView.layoutShell`; `closure #3 (…) -> () in Dew.RootView.init(…) -> ()` → `RootView.init#c3`;
  /// `Dew.TitlePill.ink.didset : …` → `TitlePill.ink.didset`. A name of another shape stays whole.
  private nonisolated static func short(_ name: String) -> String {
    var s = name
    // A private declaration's discriminator: `(name in _HEX)` → `name`.
    s = s.replacingOccurrences(of: #"\(([^()]*?) in _[0-9A-Fa-f]+\)"#, with: "$1", options: .regularExpression)
    // Wrappers first (`specialized closure #3 … in …`), then a closure: its enclosing function (after the last ` in `),
    // with the innermost closure's number.
    // An extension of a system type: `(extension in Dew):__C.NSView.foo` → `NSView.foo`.
    s = s.replacingOccurrences(of: #"\(extension in [^)]*\):"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: "__C.", with: "")
    s = s.replacingOccurrences(of: #"^((@objc |merged |specialized )|(generic|function signature) specialization <.*?> of )+"#,
                               with: "", options: .regularExpression)
    var closure = ""
    if s.hasPrefix("closure #") || s.hasPrefix("implicit closure #"),
       let number = s.range(of: #"#\d+"#, options: .regularExpression), let enclosing = s.range(of: " in ", options: .backwards) {
      closure = "#c" + s[number].dropFirst()
      s = String(s[enclosing.upperBound...])
    }
    for module in ["DewApp.", "DewApp.", "DewCore.", "DewEngine.", "Dew."] {
      s = s.replacingOccurrences(of: module, with: "")
    }
    if let typed = s.range(of: " : ") { s = String(s[..<typed.lowerBound]) }
    if let paren = s.firstIndex(of: "("), paren != s.startIndex { s = String(s[..<paren]) }
    // A generic function's parameters (`Foo.bar<A where A: …>`): `<` separates the callers.
    if let angle = s.firstIndex(of: "<"), angle != s.startIndex { s = String(s[..<angle]) }
    // `=` and `|` would break reading the counts line's `key=value` fields.
    return String((s + closure).replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "=", with: "~")
      .replacingOccurrences(of: "|", with: "/").prefix(70))
  }

  private static func top(_ counts: [String: Int]) -> String {
    let total = counts.values.reduce(0, +)
    let busiest = counts.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    return "total=\(total) \(busiest)"
  }

  private static func report() {
    let seconds = Int(CACurrentMediaTime() - start)
    let line = "dew.counts \(seconds)s layout \(top(layouts)) | draw \(top(draws)) | display \(top(displays))"
      + " | fires \(top(fires)) | unchanged \(top(unchangedFires)) | changed \(top(changedFields))"
      + " | laid out for \(top(laidOutFor)) | intrinsic \(top(intrinsic)) | writes \(top(writes))\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    layouts.removeAll(keepingCapacity: true)
    draws.removeAll(keepingCapacity: true)
    displays.removeAll(keepingCapacity: true)
    fires.removeAll(keepingCapacity: true)
    unchangedFires.removeAll(keepingCapacity: true)
    changedFields.removeAll(keepingCapacity: true)
    laidOutFor.removeAll(keepingCapacity: true)
    intrinsic.removeAll(keepingCapacity: true)
    writes.removeAll(keepingCapacity: true)
  }
}

// `nonisolated`: AppKit can call these off the main thread (a warning there, not a crash); an isolated `@objc` method
// would trap at its isolation check before the `Thread.isMainThread` guard ran.
extension NSView {
  @objc nonisolated func viewCounts_layout() {
    if Thread.isMainThread {
      ViewCounts.layouts[String(describing: type(of: self)), default: 0] += 1
      if let watched = ViewCounts.watched(self) {
        // One count per layout of a watched view: the write that marked it, else why it was laid out unasked.
        let id = ObjectIdentifier(self)
        let size = MainActor.assumeIsolated { bounds.size }
        let reason = ViewCounts.markers.removeValue(forKey: id)
          ?? (ViewCounts.laidSizes[id].map { $0 != size } ?? true ? "(resized)" : "(no mark)")
        ViewCounts.laidSizes[id] = size
        ViewCounts.laidOutFor["\(watched)<\(reason)", default: 0] += 1
      }
    }
    viewCounts_layout()  // swapped: NSView's own layout
  }

  @objc nonisolated func viewCounts_draw(_ dirtyRect: NSRect) {
    if Thread.isMainThread { ViewCounts.draws[String(describing: type(of: self)), default: 0] += 1 }
    viewCounts_draw(dirtyRect)
  }

  @objc nonisolated func viewCounts_setNeedsLayout(_ flag: Bool) {
    if flag, Thread.isMainThread, ViewCounts.watched(self) != nil {
      let id = ObjectIdentifier(self)
      // The write that dirties it (off → on), replacing any older marker a clear without a layout left; later writes
      // before its layout ask nothing new (and take no stack). A clear (`false`) keeps the marker for the layout to use.
      if !MainActor.assumeIsolated({ needsLayout }) {
        ViewCounts.markers[id] = ViewCounts.callers(Thread.callStackReturnAddresses)
          + (ViewCounts.firingSite.map { "@\($0)" } ?? "")
      }
    }
    viewCounts_setNeedsLayout(flag)
  }

  @objc nonisolated func viewCounts_invalidateIntrinsicContentSize() {
    if Thread.isMainThread { ViewCounts.intrinsic[String(describing: type(of: self)), default: 0] += 1 }
    viewCounts_invalidateIntrinsicContentSize()
  }
}

extension CALayer {
  @objc func viewCounts_display() {
    if Thread.isMainThread {
      let owner = delegate.map { String(describing: type(of: $0)) } ?? String(describing: type(of: self))
      ViewCounts.displays[owner, default: 0] += 1
    }
    viewCounts_display()
  }
}
