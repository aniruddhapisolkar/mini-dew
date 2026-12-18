import AppKit
import DewCore
import Foundation
import WebKit

/// Handles Dew's internal `__dew_compat__` bridge messages (implementing Chrome APIs missing from WebKit
/// and bridging them to Dew's native stores) as well as real external native messaging hosts (1Password,
/// Bitwarden, Proton Pass, KeePassXC, etc.).
@available(macOS 15.4, *)
@MainActor
final class WebKitCompatBridge {
  struct SidePanelConfig {
    var defaultPath: String?
    var defaultEnabled: Bool = true
    var openPanelOnActionClick: Bool = false
    var tabOverrides: [UUID: (path: String?, enabled: Bool)] = [:]
  }

  private unowned let extensions: SessionExtensions
  private var controlPorts: [String: WKWebExtension.MessagePort] = [:]
  private var offscreenViews: [String: WKWebView] = [:]
  private var activeNotifications: [String: [String: [String: Any]]] = [:] // extID -> notifID -> options
  var sidePanelConfigs: [String: SidePanelConfig] = [:]
  /// Keyed as `"category.key"`, value is JSON-serializable (`Any`) + controlling extID.
  private var privacySettings: [String: (value: Any, ownerExtID: String)] = [:]
  private var passwordSavingControllersStorage: Set<String> = []
  private var nativePorts: [ObjectIdentifier: NativeMessagingSession] = [:]

  init(extensions: SessionExtensions) {
    self.extensions = extensions
  }

  var passwordSavingControllers: Set<String> { passwordSavingControllersStorage }

  private var host: WebKitExtensionHost? { extensions.host }

  // MARK: Native Messaging Router

  func handleSendMessage(
    _ message: Any,
    toApplicationWithIdentifier appID: String?,
    for context: WKWebExtensionContext,
    replyHandler: @escaping (Any?, (any Error)?) -> Void
  ) {
    let extID = context.uniqueIdentifier
    if appID == "__dew_compat__" {
      guard let dict = message as? [String: Any],
            let op = dict["__dewCompatOp"] as? String else {
        replyHandler(["__dewError": "Invalid compat message"], nil)
        return
      }
      Task { @MainActor in
        let response = await self.dispatchCompat(op: op, payload: dict, extID: extID, context: context)
        replyHandler(response, nil)
      }
      return
    }

    guard let appID, !appID.isEmpty else {
      replyHandler(nil, ChromeExtensionPackageError("Missing native messaging host identifier"))
      return
    }

    Task { @MainActor in
      guard let manifest = self.resolveNativeHost(name: appID, extensionID: extID) else {
        replyHandler(nil, ChromeExtensionPackageError("Specified native messaging host not found or access forbidden: \(appID)"))
        return
      }
      do {
        let requestData = try JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed])
        let replyData = try await NativeMessagingOneShot.send(
          requestData: requestData,
          executablePath: manifest.executablePath,
          origin: "chrome-extension://\(extID)/"
        )
        let replyObj = try JSONSerialization.jsonObject(with: replyData, options: [.fragmentsAllowed])
        replyHandler(replyObj, nil)
      } catch {
        replyHandler(nil, error)
      }
    }
  }

  func handleConnect(
    using port: WKWebExtension.MessagePort,
    for context: WKWebExtensionContext,
    completionHandler: @escaping ((any Error)?) -> Void
  ) {
    let extID = context.uniqueIdentifier
    let appID = port.applicationIdentifier

    if appID == "__dew_compat__" {
      controlPorts[extID] = port
      port.messageHandler = { _, _ in }
      port.disconnectHandler = { [weak self] _ in
        Task { @MainActor in
          if self?.controlPorts[extID] === port {
            self?.controlPorts.removeValue(forKey: extID)
          }
        }
      }
      completionHandler(nil)
      return
    }

    guard let appID, !appID.isEmpty,
          let manifest = resolveNativeHost(name: appID, extensionID: extID) else {
      completionHandler(ChromeExtensionPackageError("Specified native messaging host not found or access forbidden: \(appID ?? "")"))
      return
    }

    let key = ObjectIdentifier(port)
    let session = NativeMessagingSession(
      executablePath: manifest.executablePath,
      origin: "chrome-extension://\(extID)/",
      port: port
    ) { [weak self] in
      Task { @MainActor in self?.nativePorts.removeValue(forKey: key) }
    }
    nativePorts[key] = session
    do {
      try session.start()
      completionHandler(nil)
    } catch {
      nativePorts.removeValue(forKey: key)
      completionHandler(error)
    }
  }

  func extensionUnloaded(_ id: String) {
    controlPorts.removeValue(forKey: id)?.disconnect()
    if let web = offscreenViews.removeValue(forKey: id) {
      web.stopLoading()
      web.removeFromSuperview()
    }
    if passwordSavingControllersStorage.remove(id) != nil {
      extensions.onPasswordSavingControllersChange?()
    }
    sidePanelConfigs.removeValue(forKey: id)
    activeNotifications.removeValue(forKey: id)
  }

  func pushEvent(_ name: String, args: [Any], to extensionID: String? = nil) {
    let payload: [String: Any] = ["__dewEvent": name, "args": args]
    if let extensionID {
      controlPorts[extensionID]?.sendMessage(payload) { _ in }
    } else {
      for port in controlPorts.values {
        port.sendMessage(payload) { _ in }
      }
    }
  }

  // MARK: Compat Op Dispatcher

  private func dispatchCompat(
    op: String,
    payload: [String: Any],
    extID: String,
    context: WKWebExtensionContext
  ) async -> [String: Any] {
    do {
      let value = try await performCompatOp(op: op, payload: payload, extID: extID, context: context)
      if let value {
        return ["__dewValue": value]
      }
      return ["__dewValue": NSNull()]
    } catch {
      return ["__dewError": error.localizedDescription]
    }
  }

  private func performCompatOp(
    op: String,
    payload: [String: Any],
    extID: String,
    context: WKWebExtensionContext
  ) async throws -> Any? {
    switch op {
    // 1. Privacy API
    case "privacy.get":
      let category = payload["category"] as? String ?? ""
      let key = payload["key"] as? String ?? ""
      let fullKey = "\(category).\(key)"
      if let stored = privacySettings[fullKey] {
        return [
          "value": stored.value,
          "levelOfControl": stored.ownerExtID == extID ? "controlled_by_this_extension" : "controlled_by_other_extensions",
          "incognitoSpecific": false,
        ]
      }
      return [
        "value": payload["defaultValue"] ?? true,
        "levelOfControl": "controllable_by_this_extension",
        "incognitoSpecific": false,
      ]

    case "privacy.set":
      let category = payload["category"] as? String ?? ""
      let key = payload["key"] as? String ?? ""
      let fullKey = "\(category).\(key)"
      if let val = payload["value"] {
        privacySettings[fullKey] = (val, extID)
      }
      if fullKey == "services.passwordSavingEnabled" {
        let enabled = (payload["value"] as? Bool) ?? true
        let changed: Bool
        if !enabled {
          changed = passwordSavingControllersStorage.insert(extID).inserted
        } else {
          changed = passwordSavingControllersStorage.remove(extID) != nil
        }
        if changed {
          extensions.onPasswordSavingControllersChange?()
        }
      }
      return nil

    case "privacy.clear":
      let category = payload["category"] as? String ?? ""
      let key = payload["key"] as? String ?? ""
      let fullKey = "\(category).\(key)"
      privacySettings.removeValue(forKey: fullKey)
      if fullKey == "services.passwordSavingEnabled" {
        if passwordSavingControllersStorage.remove(extID) != nil {
          extensions.onPasswordSavingControllersChange?()
        }
      }
      return nil

    // 2. Action badge text color
    case "action.setBadgeTextColor":
      if let hexOrArray = payload["color"] {
        let rgba = Self.parseRGBA(hexOrArray)
        let tabUUID = resolveTabUUID(fromChromeTabID: payload["tabId"], context: context)
        extensions.setBadgeTextColor(rgba, forExtension: extID, tabID: tabUUID)
      }
      return nil

    case "action.getBadgeTextColor":
      let tabUUID = resolveTabUUID(fromChromeTabID: payload["tabId"], context: context)
      if let rgba = extensions.badgeTextColor(forExtension: extID, tabID: tabUUID) {
        return [Int(rgba.r * 255), Int(rgba.g * 255), Int(rgba.b * 255), Int(rgba.a * 255)]
      }
      return [255, 255, 255, 255]

    // 3. Dynamic webRequestBlocking rule sync -> native WebKit blocking
    case "webRequestBlockRule":
      if let urlStr = payload["url"] as? String, !urlStr.isEmpty {
        let cancel = (payload["cancel"] as? Bool) ?? false
        let initiator = payload["initiator"] as? String
        if cancel {
          extensions.recordDynamicBlockRule(urlString: urlStr, initiator: initiator, for: extID)
        }
      }
      return nil

    // 4. Side Panel API
    case "sidePanel.setOptions":
      var cfg = sidePanelConfigs[extID] ?? makeInitialSidePanelConfig(for: extID)
      let path = payload["path"] as? String
      let enabled = payload["enabled"] as? Bool
      if let rawTabId = payload["tabId"] {
        guard let tabUUID = resolveTabUUID(fromChromeTabID: rawTabId, context: context) else { return nil }
        var current = cfg.tabOverrides[tabUUID] ?? (cfg.defaultPath, cfg.defaultEnabled)
        if payload.keys.contains("path") { current.path = path }
        if let enabled { current.enabled = enabled }
        cfg.tabOverrides[tabUUID] = current
        sidePanelConfigs[extID] = cfg
        let handle = host?.runtime.browser(forTabID: tabUUID)
        extensions.onSidePanelOptionsChange?(extID, handle)
      } else {
        if payload.keys.contains("path") { cfg.defaultPath = path }
        if let enabled { cfg.defaultEnabled = enabled }
        sidePanelConfigs[extID] = cfg
        extensions.onSidePanelOptionsChange?(extID, nil)
      }
      return nil

    case "sidePanel.getOptions":
      let cfg = sidePanelConfigs[extID] ?? makeInitialSidePanelConfig(for: extID)
      if let tabUUID = resolveTabUUID(fromChromeTabID: payload["tabId"], context: context),
         let entry = cfg.tabOverrides[tabUUID] {
        var result: [String: Any] = ["enabled": entry.enabled]
        if let path = entry.path { result["path"] = path }
        return result
      }
      var result: [String: Any] = ["enabled": cfg.defaultEnabled]
      if let path = cfg.defaultPath ?? (payload["defaultPath"] as? String) {
        result["path"] = path
      }
      return result

    case "sidePanel.setPanelBehavior":
      var cfg = sidePanelConfigs[extID] ?? makeInitialSidePanelConfig(for: extID)
      if let openOnAction = payload["openPanelOnActionClick"] as? Bool {
        cfg.openPanelOnActionClick = openOnAction
        sidePanelConfigs[extID] = cfg
      }
      return nil

    case "sidePanel.getPanelBehavior":
      let cfg = sidePanelConfigs[extID] ?? makeInitialSidePanelConfig(for: extID)
      return ["openPanelOnActionClick": cfg.openPanelOnActionClick]

    case "sidePanel.open":
      guard let handle = resolveHandle(forChromeTabID: payload["tabId"], context: context) else {
        throw ChromeExtensionPackageError("No active tab for sidePanel.open")
      }
      let scope: ExtensionSidePanelRequest.Scope = payload["tabId"] != nil ? .page : (payload["windowId"] != nil ? .window : .fromOptions)
      extensions.onSidePanelRequest?(ExtensionSidePanelRequest(kind: .open, extensionID: extID, tab: handle, scope: scope))
      return nil

    case "sidePanel.close":
      guard let handle = resolveHandle(forChromeTabID: payload["tabId"], context: context) else { return nil }
      let scope: ExtensionSidePanelRequest.Scope = payload["tabId"] != nil ? .page : (payload["windowId"] != nil ? .window : .fromOptions)
      extensions.onSidePanelRequest?(ExtensionSidePanelRequest(kind: .close, extensionID: extID, tab: handle, scope: scope))
      return nil

    // 5. Offscreen Document API
    case "offscreen.createDocument":
      guard offscreenViews[extID] == nil else {
        throw ChromeExtensionPackageError("Only a single offscreen document may be created.")
      }
      guard let relURL = payload["url"] as? String,
            let url = URL(string: relURL, relativeTo: context.baseURL)?.absoluteURL ?? URL(string: relURL) else {
        throw ChromeExtensionPackageError("Invalid offscreen document url")
      }
      guard let config = context.webViewConfiguration else {
        throw ChromeExtensionPackageError("Extension configuration unavailable")
      }
      let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
      wv.load(URLRequest(url: url))
      offscreenViews[extID] = wv
      return nil

    case "offscreen.closeDocument":
      if let wv = offscreenViews.removeValue(forKey: extID) {
        wv.stopLoading()
      }
      return nil

    case "offscreen.hasDocument":
      return offscreenViews[extID] != nil

    // 6. Notifications API (backed by Dew ToastCenter)
    case "notifications.create":
      var notifID = (payload["notificationId"] as? String) ?? ""
      if notifID.isEmpty { notifID = UUID().uuidString }
      let opts = (payload["options"] as? [String: Any]) ?? [:]
      var map = activeNotifications[extID] ?? [:]
      map[notifID] = opts
      activeNotifications[extID] = map
      let title = (opts["title"] as? String) ?? extensions.metadata(for: extID)?.name ?? "Extension"
      let message = (opts["message"] as? String) ?? ""
      if let toasts = host?.activeAppState?.toasts {
        let toastID = "ext-notif-\(extID)-\(notifID)"
        let action = Toast.Action(title: "Open", plain: true) { [weak self] in
          self?.pushEvent("notificationsClicked", args: [notifID], to: extID)
        }
        let toast = Toast(
          id: toastID,
          title: title,
          text: message,
          icon: "puzzlepiece.extension.fill",
          action: action,
          onDismiss: { [weak self] in
            self?.activeNotifications[extID]?.removeValue(forKey: notifID)
            self?.pushEvent("notificationsClosed", args: [notifID, true], to: extID)
          }
        )
        _ = toasts.post(toast)
      }
      return notifID

    case "notifications.update":
      guard let notifID = payload["notificationId"] as? String,
            var map = activeNotifications[extID],
            let opts = payload["options"] as? [String: Any],
            map[notifID] != nil else {
        return false
      }
      map[notifID] = opts
      activeNotifications[extID] = map
      return true

    case "notifications.clear":
      guard let notifID = payload["notificationId"] as? String,
            var map = activeNotifications[extID],
            map.removeValue(forKey: notifID) != nil else {
        return false
      }
      activeNotifications[extID] = map
      host?.activeAppState?.toasts.dismiss(id: "ext-notif-\(extID)-\(notifID)")
      pushEvent("notificationsClosed", args: [notifID, false], to: extID)
      return true

    case "notifications.getAll":
      return activeNotifications[extID] ?? [:]

    // 7. Bookmarks API (backed directly by Dew BrowserLibrary Shelves)
    case "bookmarks.getTree":
      return [buildBookmarkTreeNode(id: "0")]

    case "bookmarks.getSubTree":
      let id = (payload["id"] as? String) ?? "0"
      if let node = buildBookmarkTreeNode(id: id) {
        return [node]
      }
      throw ChromeExtensionPackageError("Bookmark id not found: \(id)")

    case "bookmarks.getChildren":
      let id = (payload["id"] as? String) ?? "0"
      guard let node = buildBookmarkTreeNode(id: id, includeGrandchildren: false) else {
        throw ChromeExtensionPackageError("Bookmark folder not found: \(id)")
      }
      return node["children"] ?? []

    case "bookmarks.get":
      var ids: [String] = []
      if let single = payload["ids"] as? String {
        ids = [single]
      } else if let list = payload["ids"] as? [String] {
        ids = list
      }
      return ids.compactMap { buildBookmarkSingleNode(id: $0) }

    case "bookmarks.getRecent":
      let count = min(max((payload["count"] as? Int) ?? 20, 1), 200)
      guard let library = host?.library else { return [] }
      let pages = library.shelfItems.values
        .filter { $0.kind == .page }
        .sorted { $0.addedAt > $1.addedAt }
        .prefix(count)
      return pages.map { bookmarkDictionary(for: $0, index: 0) }

    case "bookmarks.search":
      guard let library = host?.library else { return [] }
      let queryStr: String
      var urlFilter: String?
      var titleFilter: String?
      if let s = payload["query"] as? String {
        queryStr = s.lowercased()
      } else if let q = payload["query"] as? [String: Any] {
        queryStr = (q["query"] as? String ?? "").lowercased()
        urlFilter = (q["url"] as? String)?.lowercased()
        titleFilter = (q["title"] as? String)?.lowercased()
      } else {
        queryStr = ""
      }
      return library.shelfItems.values.compactMap { item -> [String: Any]? in
        if let urlFilter, item.url?.absoluteString.lowercased() != urlFilter { return nil }
        if let titleFilter, item.title.lowercased() != titleFilter { return nil }
        if !queryStr.isEmpty {
          let hit = item.title.lowercased().contains(queryStr)
            || (item.url?.absoluteString.lowercased().contains(queryStr) ?? false)
          if !hit { return nil }
        }
        return bookmarkDictionary(for: item, index: 0)
      }

    case "bookmarks.create":
      guard let library = host?.library else { throw ChromeExtensionPackageError("Bookmarks unavailable") }
      let parentIDArg = payload["parentId"] as? String
      let title = (payload["title"] as? String) ?? ""
      let urlStr = payload["url"] as? String

      let targetParentID: String?
      if let parentIDArg {
        if parentIDArg == "0" || parentIDArg == "2" {
          targetParentID = nil // top-level shelf for folders, or default shelf for pages
        } else if parentIDArg == "1" {
          if let bar = library.shelfChildren(of: nil).first(where: { $0.kind == .folder && $0.title == ShelfItem.barShelfTitle }) {
            targetParentID = bar.id
          } else {
            targetParentID = library.addShelf(title: ShelfItem.barShelfTitle, icon: "⭐️").id
          }
        } else {
          targetParentID = parentIDArg
        }
      } else {
        targetParentID = nil
      }

      if let urlStr, let url = URL(string: urlStr) {
        let destFolder = targetParentID ?? library.ensureDefaultShelf().id
        if let item = library.placePage(url: url, title: title.isEmpty ? url.absoluteString : title, in: destFolder) {
          let dict = bookmarkDictionary(for: item, index: 0)
          pushEvent("bookmarksCreated", args: [item.id, dict])
          return dict
        }
        throw ChromeExtensionPackageError("Target folder does not accept bookmarks")
      } else {
        if let targetParentID, library.shelfItem(targetParentID) != nil {
          if let folder = library.addShelfFolder(title: title.isEmpty ? "New Folder" : title, in: targetParentID) {
            let dict = bookmarkDictionary(for: folder, index: 0)
            pushEvent("bookmarksCreated", args: [folder.id, dict])
            return dict
          }
          throw ChromeExtensionPackageError("Could not create folder")
        } else {
          let shelf = library.addShelf(title: title.isEmpty ? "New Shelf" : title)
          let dict = bookmarkDictionary(for: shelf, index: 0)
          pushEvent("bookmarksCreated", args: [shelf.id, dict])
          return dict
        }
      }

    case "bookmarks.update":
      guard let library = host?.library,
            let id = payload["id"] as? String else { return nil }
      let changes = (payload["changes"] as? [String: Any]) ?? [:]
      if let title = changes["title"] as? String {
        library.renameShelfItem(id, to: title)
      }
      if let updated = library.shelfItem(id) {
        let dict = bookmarkDictionary(for: updated, index: 0)
        pushEvent("bookmarksChanged", args: [id, changes])
        return dict
      }
      return nil

    case "bookmarks.move":
      guard let library = host?.library,
            let id = payload["id"] as? String,
            let item = library.shelfItem(id),
            let dest = payload["destination"] as? [String: Any] else { return nil }
      if let url = item.url, let newParent = dest["parentId"] as? String {
        let targetFolder = newParent == "1" ?
          (library.shelfChildren(of: nil).first(where: { $0.title == ShelfItem.barShelfTitle })?.id ?? library.ensureDefaultShelf().id)
          : newParent
        _ = library.movePage(url: url, title: item.title, to: targetFolder)
      }
      return buildBookmarkSingleNode(id: id)

    case "bookmarks.remove", "bookmarks.removeTree":
      guard let library = host?.library,
            let id = payload["id"] as? String else { return nil }
      _ = library.removeShelfItems([id])
      pushEvent("bookmarksRemoved", args: [id, [:]])
      return nil

    // 8. History API (backed by Dew HistoryStore)
    case "history.search":
      guard let db = host?.services.database else { return [] }
      let query = (payload["text"] as? String ?? "").lowercased()
      let maxResults = min(max((payload["maxResults"] as? Int) ?? 100, 1), 2000)
      let startTimeMs = payload["startTime"] as? Double
      let endTimeMs = payload["endTime"] as? Double
      let visits = (try? HistoryStore.recentVisits(in: db, limit: 2000)) ?? []
      var seenURLs = Set<String>()
      var items: [[String: Any]] = []
      for v in visits {
        let urlStr = v.url.absoluteString
        guard seenURLs.insert(urlStr).inserted else { continue }
        let visitedMs = v.visitDate.timeIntervalSince1970 * 1000.0
        if let startTimeMs, visitedMs < startTimeMs { continue }
        if let endTimeMs, visitedMs > endTimeMs { continue }
        if !query.isEmpty {
          let match = v.title.lowercased().contains(query) || urlStr.lowercased().contains(query)
          if !match { continue }
        }
        items.append([
          "id": String(urlStr.hashValue),
          "url": urlStr,
          "title": v.title,
          "lastVisitTime": visitedMs,
          "visitCount": 1,
          "typedCount": 0,
        ])
        if items.count >= maxResults { break }
      }
      return items

    case "history.getVisits":
      guard let history = host?.history,
            let urlStr = payload["url"] as? String,
            let url = URL(string: urlStr) else { return [] }
      let visits = (try? await history.visits(for: url)) ?? []
      return visits.map { v in
        [
          "id": String(v.id ?? 0),
          "visitId": String(v.id ?? 0),
          "visitTime": v.visitedAt.timeIntervalSince1970 * 1000.0,
          "referringVisitId": "0",
          "transition": "link",
        ]
      }

    case "history.addUrl":
      guard let history = host?.history, let session = history.recording.session,
            let urlStr = payload["url"] as? String,
            let url = URL(string: urlStr) else { return nil }
      let request = AddToHistoryUseCase.Request(url: url, title: url.host ?? urlStr)
      _ = try? await history.recordVisit(request, session: session)
      return nil

    case "history.deleteUrl":
      guard let history = host?.history,
            let urlStr = payload["url"] as? String,
            let url = URL(string: urlStr) else { return nil }
      _ = try? await history.remove(urls: [url])
      return nil

    case "history.deleteRange":
      guard let history = host?.history else { return nil }
      let startMs = (payload["startTime"] as? Double) ?? 0
      try? await history.clear(since: Date(timeIntervalSince1970: startMs / 1000.0))
      return nil

    case "history.deleteAll":
      try? await host?.history.clear(since: nil)
      return nil

    // 9. Downloads API (backed by Dew DownloadsModel)
    case "downloads.search":
      guard let downloads = host?.downloads else { return [] }
      let query = (payload["query"] as? [String] ?? []).map { $0.lowercased() }
      return downloads.entries.compactMap { entry -> [String: Any]? in
        if !query.isEmpty && !query.allSatisfy({ entry.filename.lowercased().contains($0) }) {
          return nil
        }
        let stateStr: String
        switch entry.state {
        case .inProgress, .paused: stateStr = "in_progress"
        case .completed: stateStr = "complete"
        case .cancelled, .failed: stateStr = "interrupted"
        }
        return [
          "id": entry.id,
          "url": entry.item?.url?.absoluteString ?? "",
          "filename": entry.destination?.path ?? entry.filename,
          "state": stateStr,
          "paused": entry.state == .paused,
          "bytesReceived": entry.received,
          "totalBytes": entry.total,
          "startTime": ISO8601DateFormatter().string(from: entry.startedAt),
          "mime": entry.item?.mimeType ?? "application/octet-stream",
        ]
      }

    case "downloads.download":
      guard let urlStr = payload["url"] as? String, let url = URL(string: urlStr) else {
        throw ChromeExtensionPackageError("Invalid download url")
      }
      if url.scheme?.lowercased() == "data" || url.scheme?.lowercased() == "blob" {
        // Trigger download via active WebView if data/blob, or write directly if data:.
        if let webView = (host?.activeAppState?.focusedTab.flatMap { host?.runtime.browser(for: $0) } as? WebKitBrowserHandle)?.webView {
          webView.startDownload(using: URLRequest(url: url)) { _ in }
          return Int.random(in: 100_000...999_999)
        }
      }
      if let handle = host?.activeAppState?.focusedTab.flatMap({ host?.runtime.browser(for: $0) }) as? WebKitBrowserHandle {
        handle.webView.startDownload(using: URLRequest(url: url)) { _ in }
        return Int.random(in: 100_000...999_999)
      }
      return 0

    case "downloads.pause":
      if let did = payload["downloadId"] as? Int { host?.downloads.entry(id: did)?.item?.pause() }
      return nil

    case "downloads.resume":
      if let did = payload["downloadId"] as? Int { host?.downloads.entry(id: did)?.item?.resume() }
      return nil

    case "downloads.cancel":
      if let did = payload["downloadId"] as? Int { host?.downloads.entry(id: did)?.item?.cancel() }
      return nil

    case "downloads.erase":
      host?.downloads.clearInactive()
      return []

    case "downloads.open":
      if let did = payload["downloadId"] as? Int,
         let url = host?.downloads.entry(id: did)?.destination {
        NSWorkspace.shared.open(url)
      }
      return nil

    case "downloads.show":
      if let did = payload["downloadId"] as? Int,
         let url = host?.downloads.entry(id: did)?.destination {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      }
      return nil

    case "downloads.showDefaultFolder":
      if let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
        NSWorkspace.shared.open(downloadsURL)
      }
      return nil

    // 10. Management API
    case "management.getAll":
      return extensions.installed.map { Self.managementInfoDictionary($0) }

    case "management.get":
      let targetID = (payload["id"] as? String) ?? extID
      guard let info = extensions.installed.first(where: { $0.id == targetID }) else {
        throw ChromeExtensionPackageError("Extension not found: \(targetID)")
      }
      return Self.managementInfoDictionary(info)

    case "management.getSelf":
      guard let info = extensions.installed.first(where: { $0.id == extID }) else {
        throw ChromeExtensionPackageError("Extension self info missing")
      }
      return Self.managementInfoDictionary(info)

    case "management.getPermissionWarningsById":
      let targetID = (payload["id"] as? String) ?? extID
      return extensions.installed.first(where: { $0.id == targetID })?.permissions ?? []

    case "management.getPermissionWarningsByManifest":
      let jsonText = (payload["manifestStr"] as? String) ?? "{}"
      return ExtensionPermissionMessages.lines(forManifest: jsonText)

    case "management.setEnabled":
      if let targetID = payload["id"] as? String, let enabled = payload["enabled"] as? Bool {
        try await extensions.setEnabled(targetID, enabled: enabled)
      }
      return nil

    case "management.uninstall":
      let targetID = (payload["id"] as? String) ?? extID
      let showConfirm = (payload["showConfirmDialog"] as? Bool) ?? false
      if showConfirm, let onPrompt = extensions.onExtensionPrompt,
         let info = extensions.installed.first(where: { $0.id == targetID }) {
        let allowed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
          onPrompt(WebKitSimplePromptRequest(
            kind: .removal,
            extensionID: targetID,
            extensionName: info.name,
            lines: ["Remove \(info.name)?"],
            message: nil
          ) { allow in cont.resume(returning: allow) })
        }
        guard allowed else {
          throw ChromeExtensionPackageError("User cancelled uninstallation")
        }
      }
      try await extensions.uninstall(targetID)
      return nil

    // 11. BrowsingData API
    case "browsingData.remove":
      let opts = (payload["options"] as? [String: Any]) ?? [:]
      let types = (payload["dataToRemove"] as? [String: Any]) ?? [:]
      let sinceMs = opts["since"] as? Double
      let sinceDate = sinceMs.map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? .distantPast
      if (types["history"] as? Bool) == true {
        try? await host?.history.clear(since: sinceMs.map { Date(timeIntervalSince1970: $0 / 1000.0) })
      }
      var wkTypes = Set<String>()
      if (types["cookies"] as? Bool) == true { wkTypes.insert(WKWebsiteDataTypeCookies) }
      if (types["cache"] as? Bool) == true || (types["cacheStorage"] as? Bool) == true {
        wkTypes.formUnion([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache])
      }
      if (types["localStorage"] as? Bool) == true { wkTypes.insert(WKWebsiteDataTypeLocalStorage) }
      if (types["indexedDB"] as? Bool) == true { wkTypes.insert(WKWebsiteDataTypeIndexedDBDatabases) }
      if (types["serviceWorkers"] as? Bool) == true { wkTypes.insert(WKWebsiteDataTypeServiceWorkerRegistrations) }
      if !wkTypes.isEmpty, let store = context.webExtensionController?.configuration.defaultWebsiteDataStore {
        await store.removeData(ofTypes: wkTypes, modifiedSince: sinceDate)
      }
      return nil

    // 12. Search / TopSites / Idle
    case "search.query":
      guard let text = payload["text"] as? String, !text.isEmpty,
            let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
            let url = URL(string: "https://www.google.com/search?q=\(encoded)") else { return nil }
      if let app = host?.activeAppState {
        let disp = (payload["disposition"] as? String) ?? "CURRENT_TAB"
        if disp == "NEW_TAB", let tab = host?.actions.createTab(in: app.currentWorkspace, url: url, switchToTab: true) {
          host?.noteTabOpened(tab)
        } else if let tab = app.focusedTab {
          app.open(url, in: tab)
        }
      }
      return nil

    case "topSites.get":
      guard let db = host?.services.database else { return [] }
      let visits = (try? HistoryStore.recentVisits(in: db, limit: 200)) ?? []
      var counts: [String: (title: String, count: Int)] = [:]
      for v in visits {
        let urlStr = v.url.absoluteString
        let existing = counts[urlStr]
        counts[urlStr] = (v.title.isEmpty ? (existing?.title ?? urlStr) : v.title, (existing?.count ?? 0) + 1)
      }
      return counts
        .sorted { $0.value.count > $1.value.count }
        .prefix(12)
        .map { ["url": $0.key, "title": $0.value.title] }

    case "idle.queryState":
      let threshold = (payload["interval"] as? Double) ?? 60.0
      let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
      return idleSeconds >= threshold ? "idle" : "active"

    default:
      return nil
    }
  }

  // MARK: Helpers

  private func makeInitialSidePanelConfig(for extID: String) -> SidePanelConfig {
    let defaultPath = extensions.metadata(for: extID)?.defaultSidePanelPath
    return SidePanelConfig(defaultPath: defaultPath, defaultEnabled: defaultPath != nil, openPanelOnActionClick: false)
  }

  func resolvedSidePanelLookup(_ extID: String, for tab: any BrowserHandle) -> ExtensionSidePanelLookup {
    guard let meta = extensions.metadata(for: extID),
          meta.isEnabled,
          let ctx = extensions.context(for: extID) else { return .none }
    let cfg = sidePanelConfigs[extID] ?? makeInitialSidePanelConfig(for: extID)
    let tabUUID = host?.runtime.tab(for: tab)?.id
    let rawPath: String?
    let enabled: Bool
    let isPageSpecific: Bool
    if let tabUUID, let specific = cfg.tabOverrides[tabUUID] {
      rawPath = specific.path ?? cfg.defaultPath
      enabled = specific.enabled
      isPageSpecific = true
    } else {
      rawPath = cfg.defaultPath
      enabled = cfg.defaultEnabled
      isPageSpecific = false
    }
    guard enabled, let rawPath, !rawPath.isEmpty,
          let url = URL(string: rawPath, relativeTo: ctx.baseURL)?.absoluteURL else {
      return .none
    }
    let allowed = tab.profile != .shared ? (meta.incognitoAllowed || ctx.hasAccessToPrivateData) : true
    return .panel(ExtensionSidePanelOptions(url: url, isPageSpecific: isPageSpecific, isAllowedHere: allowed))
  }

  func sidePanelOpensOnAction(_ extID: String) -> Bool {
    sidePanelConfigs[extID]?.openPanelOnActionClick ?? false
  }

  private func resolveTabUUID(fromChromeTabID raw: Any?, context: WKWebExtensionContext) -> UUID? {
    if let tabNum = raw as? Double {
      let target = Int(tabNum)
      if let adapter = context.openTabs.compactMap({ $0 as? WebKitExtensionTabAdapter }).first(where: { $0.hash == target }) {
        return adapter.tab?.id
      }
    }
    if let handle = resolveHandle(forChromeTabID: raw, context: context) {
      return host?.runtime.tab(for: handle)?.id
    }
    return nil
  }

  private func resolveHandle(forChromeTabID raw: Any?, context: WKWebExtensionContext) -> (any BrowserHandle)? {
    guard let app = host?.activeAppState, let tab = app.focusedTab else { return nil }
    return host?.runtime.browser(for: tab)
  }

  private func buildBookmarkTreeNode(id: String, includeGrandchildren: Bool = true) -> [String: Any]? {
    guard let library = host?.library else { return nil }
    let barShelf = library.shelfChildren(of: nil).first { $0.kind == .folder && $0.title == ShelfItem.barShelfTitle }
    if id == "0" {
      let c1 = includeGrandchildren ? buildBookmarkTreeNode(id: "1") : buildBookmarkSingleNode(id: "1")
      let c2 = includeGrandchildren ? buildBookmarkTreeNode(id: "2") : buildBookmarkSingleNode(id: "2")
      return [
        "id": "0",
        "title": "",
        "children": [c1, c2].compactMap { $0 },
      ]
    }
    if id == "1" {
      let barItems = barShelf.map { library.shelfChildren(of: $0.id) } ?? []
      let children = barItems.enumerated().compactMap { idx, item in
        includeGrandchildren ? buildBookmarkTreeNode(item: item, parentIDOverride: "1", index: idx) : bookmarkDictionary(for: item, index: idx, parentIDOverride: "1")
      }
      return [
        "id": "1",
        "parentId": "0",
        "index": 0,
        "title": "Bookmarks bar",
        "children": children,
      ]
    }
    if id == "2" {
      let otherShelves = library.shelfChildren(of: nil).filter { $0.id != barShelf?.id }
      let children = otherShelves.enumerated().compactMap { idx, item in
        includeGrandchildren ? buildBookmarkTreeNode(item: item, parentIDOverride: "2", index: idx) : bookmarkDictionary(for: item, index: idx, parentIDOverride: "2")
      }
      return [
        "id": "2",
        "parentId": "0",
        "index": 1,
        "title": "Other bookmarks",
        "children": children,
      ]
    }
    guard let item = library.shelfItem(id) else { return nil }
    return buildBookmarkTreeNode(item: item, parentIDOverride: nil, index: 0, recurse: includeGrandchildren)
  }

  private func buildBookmarkTreeNode(
    item: ShelfItem,
    parentIDOverride: String?,
    index: Int,
    recurse: Bool = true
  ) -> [String: Any] {
    var dict = bookmarkDictionary(for: item, index: index, parentIDOverride: parentIDOverride)
    if item.kind == .folder, let library = host?.library {
      let kids = library.shelfChildren(of: item.id)
      dict["children"] = kids.enumerated().map { idx, child in
        recurse ? buildBookmarkTreeNode(item: child, parentIDOverride: item.id, index: idx)
          : bookmarkDictionary(for: child, index: idx, parentIDOverride: item.id)
      }
    }
    return dict
  }

  private func buildBookmarkSingleNode(id: String) -> [String: Any]? {
    if id == "0" { return ["id": "0", "title": ""] }
    if id == "1" { return ["id": "1", "parentId": "0", "index": 0, "title": "Bookmarks bar"] }
    if id == "2" { return ["id": "2", "parentId": "0", "index": 1, "title": "Other bookmarks"] }
    guard let item = host?.library.shelfItem(id) else { return nil }
    return bookmarkDictionary(for: item, index: 0)
  }

  private func bookmarkDictionary(for item: ShelfItem, index: Int, parentIDOverride: String? = nil) -> [String: Any] {
    let parentID = parentIDOverride ?? item.parentID ?? "2"
    var dict: [String: Any] = [
      "id": item.id,
      "parentId": parentID,
      "index": index,
      "title": item.title,
      "dateAdded": item.addedAt.timeIntervalSince1970 * 1000.0,
    ]
    if let url = item.url?.absoluteString {
      dict["url"] = url
    }
    return dict
  }

  private static func managementInfoDictionary(_ info: ExtensionInfo) -> [String: Any] {
    [
      "id": info.id,
      "name": info.name,
      "shortName": info.name,
      "version": info.version,
      "description": info.description,
      "enabled": info.isEnabled,
      "mayDisable": true,
      "isApp": false,
      "type": "extension",
      "installType": info.isUnpacked ? "development" : "normal",
      "permissions": info.apiPermissions,
      "hostPermissions": info.hostPermissions,
      "optionsUrl": info.optionsURL?.absoluteString ?? "",
      "homepageUrl": info.homepageURL?.absoluteString ?? "",
    ]
  }

  private static func parseRGBA(_ raw: Any) -> RGBA? {
    if let hex = raw as? String {
      let clean = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
      if clean.count == 6, let val = UInt32(clean, radix: 16) {
        return RGBA(
          r: Double((val >> 16) & 0xFF) / 255.0,
          g: Double((val >> 8) & 0xFF) / 255.0,
          b: Double(val & 0xFF) / 255.0,
          a: 1.0
        )
      }
      if clean.count == 8, let val = UInt32(clean, radix: 16) {
        return RGBA(
          r: Double((val >> 24) & 0xFF) / 255.0,
          g: Double((val >> 16) & 0xFF) / 255.0,
          b: Double((val >> 8) & 0xFF) / 255.0,
          a: Double(val & 0xFF) / 255.0
        )
      }
    } else if let arr = raw as? [Any], arr.count >= 3,
              let r = (arr[0] as? Double) ?? (arr[0] as? Int).map(Double.init),
              let g = (arr[1] as? Double) ?? (arr[1] as? Int).map(Double.init),
              let b = (arr[2] as? Double) ?? (arr[2] as? Int).map(Double.init) {
      let a = arr.count >= 4 ? ((arr[3] as? Double) ?? (arr[3] as? Int).map(Double.init) ?? 255.0) : 255.0
      return RGBA(r: r / 255.0, g: g / 255.0, b: b / 255.0, a: a > 1 ? a / 255.0 : a)
    }
    return nil
  }

  // MARK: Native Messaging Manifest Lookup

  private struct ResolvedNativeHost {
    let executablePath: String
  }

  private func resolveNativeHost(name: String, extensionID: String) -> ResolvedNativeHost? {
    var searchDirs: [URL] = []
    if let dir = host?.nativeMessagingDirectory { searchDirs.append(dir) }
    searchDirs.append(URL(fileURLWithPath: "/Library/Application Support/Chromium/NativeMessagingHosts", isDirectory: true))
    searchDirs.append(URL(fileURLWithPath: "/Library/Google/Chrome/NativeMessagingHosts", isDirectory: true))
    let home = FileManager.default.homeDirectoryForCurrentUser
    searchDirs.append(contentsOf: NativeMessagingHostRegistry.defaultSources(homeDirectory: home).map(\.directory))

    let expectedChromeOrigin = "chrome-extension://\(extensionID)/"
    let expectedWebKitOrigin = "webkit-extension://\(extensionID)/"

    for dir in searchDirs {
      let file = dir.appendingPathComponent("\(name).json")
      guard let data = try? Data(contentsOf: file),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let path = obj["path"] as? String,
            FileManager.default.isExecutableFile(atPath: path) else { continue }
      let allowed = (obj["allowed_origins"] as? [Any] ?? []).compactMap { $0 as? String }
      if allowed.contains(expectedChromeOrigin) || allowed.contains(expectedWebKitOrigin) {
        return ResolvedNativeHost(executablePath: path)
      }
    }
    return nil
  }
}

// MARK: - Stdio Native Messaging Subprocess Transport

private enum NativeMessagingOneShot {
  static func send(requestData: Data, executablePath: String, origin: String) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: executablePath)
          process.arguments = [origin]
          let inPipe = Pipe()
          let outPipe = Pipe()
          process.standardInput = inPipe
          process.standardOutput = outPipe
          process.standardError = FileHandle.nullDevice
          try process.run()

          var len = UInt32(requestData.count).littleEndian
          var frame = Data(bytes: &len, count: 4)
          frame.append(requestData)
          try inPipe.fileHandleForWriting.write(contentsOf: frame)
          try? inPipe.fileHandleForWriting.close()

          let header = try outPipe.fileHandleForReading.read(upToCount: 4) ?? Data()
          guard header.count == 4 else {
            process.terminate()
            continuation.resume(throwing: ChromeExtensionPackageError("Native host returned empty response"))
            return
          }
          let respLen = Int(header.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
          guard respLen > 0, respLen <= 16 << 20 else {
            process.terminate()
            continuation.resume(throwing: ChromeExtensionPackageError("Invalid native host reply length"))
            return
          }
          let payload = try outPipe.fileHandleForReading.read(upToCount: respLen) ?? Data()
          process.terminate()
          continuation.resume(returning: payload)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

@available(macOS 15.4, *)
@MainActor
private final class NativeMessagingSession {
  private let executablePath: String
  private let origin: String
  private weak var port: WKWebExtension.MessagePort?
  private let onEnd: @MainActor () -> Void
  private var process: Process?
  private var stdinHandle: FileHandle?
  private let writeQueue = DispatchQueue(label: "com.dewbrowser.native-messaging.write")

  init(
    executablePath: String,
    origin: String,
    port: WKWebExtension.MessagePort,
    onEnd: @escaping @MainActor () -> Void
  ) {
    self.executablePath = executablePath
    self.origin = origin
    self.port = port
    self.onEnd = onEnd
  }

  func start() throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executablePath)
    proc.arguments = [origin]
    let inPipe = Pipe()
    let outPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    self.process = proc
    self.stdinHandle = inPipe.fileHandleForWriting

    port?.messageHandler = { [weak self] msg, _ in
      guard let self, let msg else { return }
      self.writeToHost(msg)
    }
    port?.disconnectHandler = { [weak self] _ in
      Task { @MainActor in self?.stop() }
    }

    let stdout = outPipe.fileHandleForReading
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      while true {
        guard let header = try? stdout.read(upToCount: 4), header.count == 4 else { break }
        let len = Int(header.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        guard len > 0, len <= 16 << 20,
              let body = try? stdout.read(upToCount: len), body.count == len else {
          break
        }
        Task { @MainActor [weak self] in
          if let json = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) {
            self?.port?.sendMessage(json) { _ in }
          }
        }
      }
      Task { @MainActor [weak self] in
        self?.port?.disconnect()
        self?.stop()
      }
    }
  }

  private func writeToHost(_ message: Any) {
    guard let handle = stdinHandle,
          JSONSerialization.isValidJSONObject(message),
          let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    writeQueue.async {
      var len = UInt32(data.count).littleEndian
      var frame = Data(bytes: &len, count: 4)
      frame.append(data)
      try? handle.write(contentsOf: frame)
    }
  }

  private func stop() {
    try? stdinHandle?.close()
    stdinHandle = nil
    if let proc = process, proc.isRunning { proc.terminate() }
    process = nil
    onEnd()
  }
}
