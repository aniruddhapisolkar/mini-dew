import AppKit
import CryptoKit
import Foundation

public enum ChromeExtensionID {
  /// Chrome extension IDs are 32 lowercase characters in `a...p` (nibbles 0...15 of 16 bytes).
  public static func isValid(_ value: String) -> Bool {
    value.count == 32 && value.unicodeScalars.allSatisfy { $0.value >= 0x61 && $0.value <= 0x70 }
  }

  /// Computes Chrome's extension ID from a DER-encoded SubjectPublicKeyInfo (`crx_file::id_util::GenerateId`).
  public static func fromPublicKey(_ derData: Data) -> String {
    let digest = SHA256.hash(data: derData)
    return encodeFirst16Bytes(Data(digest))
  }

  /// Computes a Chrome extension ID from raw 16-byte `crx_id` protobuf bytes.
  public static func fromRawCRXID(_ bytes: Data) -> String? {
    guard bytes.count == 16 else { return nil }
    return encodeFirst16Bytes(bytes)
  }

  /// Computes the Chrome extension ID from a base64-encoded manifest `"key"` field.
  public static func fromManifestKey(_ base64: String) -> String? {
    let cleaned = base64.replacingOccurrences(of: "\n", with: "")
      .replacingOccurrences(of: "\r", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, let data = Data(base64Encoded: cleaned) else { return nil }
    return fromPublicKey(data)
  }

  /// Deterministically maps an arbitrary seed (archive hash or folder path) into a valid 32-char `a...p` ID.
  public static func deterministic(seed: String) -> String {
    let digest = SHA256.hash(data: Data(seed.utf8))
    return encodeFirst16Bytes(Data(digest))
  }

  private static func encodeFirst16Bytes(_ data: Data) -> String {
    var result = ""
    result.reserveCapacity(32)
    for byte in data.prefix(16) {
      let high = UInt32((byte >> 4) & 0x0F)
      let low = UInt32(byte & 0x0F)
      result.unicodeScalars.append(UnicodeScalar(0x61 + high)!)
      result.unicodeScalars.append(UnicodeScalar(0x61 + low)!)
    }
    return result
  }
}

public struct CRXPackageInfo: Sendable, Equatable {
  public let zipStart: Int
  public let extensionID: String?
  public let isCRX: Bool

  public static func parse(data: Data) throws -> CRXPackageInfo {
    let bytes = [UInt8](data)
    let start = try WebStoreManifest.zipStart(bytes)
    guard start > 0 else {
      return CRXPackageInfo(zipStart: 0, extensionID: nil, isCRX: false)
    }
    let version = WebStoreManifest.le32(bytes, 4)
    var extID: String?
    if version == 2 {
      let keyLen = Int(WebStoreManifest.le32(bytes, 8))
      if 16 + keyLen <= start {
        extID = ChromeExtensionID.fromPublicKey(Data(bytes[16..<(16 + keyLen)]))
      }
    } else if version == 3 {
      let headerSize = Int(WebStoreManifest.le32(bytes, 8))
      if 12 + headerSize <= start {
        extID = parseCRX3ExtensionID(bytes[12..<(12 + headerSize)])
      }
    }
    return CRXPackageInfo(zipStart: start, extensionID: extID, isCRX: true)
  }

  /// Extracts Chrome ID from CRX3 `CrxFileHeader` protobuf: prefers `SignedData.crx_id` (field 10000 -> 1),
  /// falling back to the first RSA/ECDSA `AsymmetricKeyProof.public_key` (field 2/3 -> 1).
  private static func parseCRX3ExtensionID(_ slice: ArraySlice<UInt8>) -> String? {
    var pubKeyFallback: String?
    var cursor = slice.startIndex
    while cursor < slice.endIndex {
      guard let (tag, nextCursor) = readVarint(slice, from: cursor) else { break }
      cursor = nextCursor
      let fieldNumber = tag >> 3
      let wireType = tag & 0x07
      switch wireType {
      case 2: // length-delimited
        guard let (length, payloadStart) = readVarint(slice, from: cursor) else { return pubKeyFallback }
        let len = Int(length)
        guard len >= 0, payloadStart + len <= slice.endIndex else { return pubKeyFallback }
        let payload = slice[payloadStart..<(payloadStart + len)]
        cursor = payloadStart + len
        if fieldNumber == 10000 { // signed_header_data (SignedData)
          if let signedID = parseNestedBytesField(payload, targetField: 1),
             let decoded = ChromeExtensionID.fromRawCRXID(signedID) {
            return decoded
          }
        } else if (fieldNumber == 2 || fieldNumber == 3), pubKeyFallback == nil {
          if let keyBytes = parseNestedBytesField(payload, targetField: 1) {
            pubKeyFallback = ChromeExtensionID.fromPublicKey(keyBytes)
          }
        }
      case 0:
        guard let (_, end) = readVarint(slice, from: cursor) else { return pubKeyFallback }
        cursor = end
      case 1:
        guard cursor + 8 <= slice.endIndex else { return pubKeyFallback }
        cursor += 8
      case 5:
        guard cursor + 4 <= slice.endIndex else { return pubKeyFallback }
        cursor += 4
      default:
        return pubKeyFallback
      }
    }
    return pubKeyFallback
  }

  private static func parseNestedBytesField(_ slice: ArraySlice<UInt8>, targetField: UInt64) -> Data? {
    var cursor = slice.startIndex
    while cursor < slice.endIndex {
      guard let (tag, next) = readVarint(slice, from: cursor) else { break }
      cursor = next
      let fieldNumber = tag >> 3
      let wireType = tag & 0x07
      switch wireType {
      case 2:
        guard let (length, payloadStart) = readVarint(slice, from: cursor) else { return nil }
        let len = Int(length)
        guard len >= 0, payloadStart + len <= slice.endIndex else { return nil }
        let payload = slice[payloadStart..<(payloadStart + len)]
        cursor = payloadStart + len
        if fieldNumber == targetField { return Data(payload) }
      case 0:
        guard let (_, end) = readVarint(slice, from: cursor) else { return nil }
        cursor = end
      case 1:
        guard cursor + 8 <= slice.endIndex else { return nil }
        cursor += 8
      case 5:
        guard cursor + 4 <= slice.endIndex else { return nil }
        cursor += 4
      default:
        return nil
      }
    }
    return nil
  }

  private static func readVarint(_ slice: ArraySlice<UInt8>, from start: Int) -> (UInt64, Int)? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    var idx = start
    while idx < slice.endIndex && shift < 64 {
      let byte = slice[idx]
      idx += 1
      result |= UInt64(byte & 0x7F) << shift
      if (byte & 0x80) == 0 {
        return (result, idx)
      }
      shift += 7
    }
    return nil
  }
}

public struct ChromeExtensionPackageError: LocalizedError, Sendable {
  public let reason: String
  public init(_ reason: String) { self.reason = reason }
  public var errorDescription: String? { reason }
}

public struct ChromeExtensionMetadata: Codable, Sendable, Equatable {
  public var id: String
  public var name: String
  public var version: String
  public var description: String
  public var isEnabled: Bool
  public var isUnpacked: Bool
  public var installedFromWebStore: Bool
  public var sourcePath: String?
  public var originalPermissions: [String]
  public var originalHostPermissions: [String]
  public var requestedNativeMessaging: Bool
  public var actionType: String?
  public var actionDefaultTitle: String?
  public var actionDefaultPopup: String?
  public var actionDefaultIconPath: String?
  public var defaultSidePanelPath: String?
  public var hasSidePanelPermission: Bool
  public var chromeURLOverrides: [String: String]
  public var managedDefaultsJSON: String?
  public var hasWebRequestBlocking: Bool
  public var webRequestBlockingURLs: [String]
  public var backgroundPagePath: String?
  public var optionsPagePath: String?
  public var homepageURLString: String?
  public var incognitoAllowed: Bool
  public var permissionWarnings: [String]
  public var originalManifestJSON: String

  public init(
    id: String,
    name: String,
    version: String,
    description: String,
    isEnabled: Bool,
    isUnpacked: Bool,
    installedFromWebStore: Bool,
    sourcePath: String?,
    originalPermissions: [String],
    originalHostPermissions: [String],
    requestedNativeMessaging: Bool,
    actionType: String?,
    actionDefaultTitle: String?,
    actionDefaultPopup: String?,
    actionDefaultIconPath: String?,
    defaultSidePanelPath: String?,
    hasSidePanelPermission: Bool,
    chromeURLOverrides: [String: String],
    managedDefaultsJSON: String?,
    hasWebRequestBlocking: Bool,
    webRequestBlockingURLs: [String],
    backgroundPagePath: String?,
    optionsPagePath: String?,
    homepageURLString: String?,
    incognitoAllowed: Bool,
    permissionWarnings: [String],
    originalManifestJSON: String
  ) {
    self.id = id
    self.name = name
    self.version = version
    self.description = description
    self.isEnabled = isEnabled
    self.isUnpacked = isUnpacked
    self.installedFromWebStore = installedFromWebStore
    self.sourcePath = sourcePath
    self.originalPermissions = originalPermissions
    self.originalHostPermissions = originalHostPermissions
    self.requestedNativeMessaging = requestedNativeMessaging
    self.actionType = actionType
    self.actionDefaultTitle = actionDefaultTitle
    self.actionDefaultPopup = actionDefaultPopup
    self.actionDefaultIconPath = actionDefaultIconPath
    self.defaultSidePanelPath = defaultSidePanelPath
    self.hasSidePanelPermission = hasSidePanelPermission
    self.chromeURLOverrides = chromeURLOverrides
    self.managedDefaultsJSON = managedDefaultsJSON
    self.hasWebRequestBlocking = hasWebRequestBlocking
    self.webRequestBlockingURLs = webRequestBlockingURLs
    self.backgroundPagePath = backgroundPagePath
    self.optionsPagePath = optionsPagePath
    self.homepageURLString = homepageURLString
    self.incognitoAllowed = incognitoAllowed
    self.permissionWarnings = permissionWarnings
    self.originalManifestJSON = originalManifestJSON
  }
}

public enum ChromeExtensionPackager {
  public static let compatScriptFileName = "__dew_chrome_compat.js"
  public static let swEntryFileName = "__dew_sw_entry.js"
  public static let metadataFileName = ".dew-extension-meta.json"
  public static let originalManifestFileName = ".dew-manifest.original.json"

  public struct StageResult: Sendable {
    public let id: String
    public let stagedDirectory: URL
    public let metadata: ChromeExtensionMetadata
  }

  /// Extracts a `.crx`, `.zip`, or directory extension, validates its manifest, normalizes it with Dew's
  /// compatibility layer, and places the ready extension inside `<extensionsRoot>/<id>/source`.
  public static func stagePackage(
    at sourceURL: URL,
    into extensionsRoot: URL,
    preferredID: String? = nil,
    isUnpacked: Bool,
    installedFromWebStore: Bool,
    isEnabled: Bool = true
  ) throws -> StageResult {
    let fm = FileManager.default
    try fm.createDirectory(at: extensionsRoot, withIntermediateDirectories: true)
    let workDir = extensionsRoot.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workDir) }

    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
      throw ChromeExtensionPackageError("Extension source not found: \(sourceURL.lastPathComponent)")
    }

    var crxInfo: CRXPackageInfo?
    if isDir.boolValue {
      try copyDirectoryContents(from: sourceURL, to: workDir)
    } else {
      let rawData = try Data(contentsOf: sourceURL)
      let parsedCRX = try CRXPackageInfo.parse(data: rawData)
      crxInfo = parsedCRX
      let zipURL: URL
      if parsedCRX.isCRX {
        zipURL = workDir.appendingPathComponent(".__payload.zip")
        try Data(rawData[parsedCRX.zipStart...]).write(to: zipURL)
      } else {
        zipURL = sourceURL
      }
      try extractZip(zipURL, to: workDir)
      if parsedCRX.isCRX { try? fm.removeItem(at: zipURL) }
      try? fm.removeItem(at: workDir.appendingPathComponent("__MACOSX", isDirectory: true))
    }

    let contentRoot = try unwrapSingleFolderIfNeeded(in: workDir)
    let manifestURL = contentRoot.appendingPathComponent("manifest.json")
    guard fm.fileExists(atPath: manifestURL.path) else {
      throw ChromeExtensionPackageError("Missing manifest.json at top level of extension package")
    }

    var originalData = try Data(contentsOf: manifestURL)
    if originalData.starts(with: [0xEF, 0xBB, 0xBF]) {
      originalData = Data(originalData.dropFirst(3))
      try originalData.write(to: manifestURL)
    }
    guard let originalManifestString = String(data: originalData, encoding: .utf8),
          let manifestObj = try JSONSerialization.jsonObject(with: originalData) as? [String: Any] else {
      throw ChromeExtensionPackageError("manifest.json is not valid JSON")
    }
    if manifestObj["theme"] != nil {
      throw ThemeNotSupportedError()
    }

    // Resolve authentic 32-char Chrome Extension ID.
    let resolvedID: String
    if let preferredID, ChromeExtensionID.isValid(preferredID) {
      resolvedID = preferredID
    } else if let crxID = crxInfo?.extensionID, ChromeExtensionID.isValid(crxID) {
      resolvedID = crxID
    } else if let keyString = manifestObj["key"] as? String,
              let keyID = ChromeExtensionID.fromManifestKey(keyString) {
      resolvedID = keyID
    } else {
      let seed: String
      if isDir.boolValue {
        seed = "folder|\(sourceURL.standardizedFileURL.path)"
      } else {
        let digest = SHA256.hash(data: (try? Data(contentsOf: sourceURL)) ?? originalData)
        seed = digest.map { String(format: "%02x", $0) }.joined()
      }
      resolvedID = ChromeExtensionID.deterministic(seed: seed)
    }

    let extFolder = extensionsRoot.appendingPathComponent(resolvedID, isDirectory: true)
    let stagedDir = extFolder.appendingPathComponent("source", isDirectory: true)
    try fm.createDirectory(at: extFolder, withIntermediateDirectories: true)
    if fm.fileExists(atPath: stagedDir.path) {
      try fm.removeItem(at: stagedDir)
    }
    try fm.moveItem(at: contentRoot, to: stagedDir)

    let metadata = try normalizeInPlace(
      directory: stagedDir,
      id: resolvedID,
      originalManifestData: originalData,
      originalManifestString: originalManifestString,
      isUnpacked: isUnpacked,
      installedFromWebStore: installedFromWebStore,
      sourcePath: isDir.boolValue ? sourceURL.path : nil,
      isEnabled: isEnabled
    )
    return StageResult(id: resolvedID, stagedDirectory: stagedDir, metadata: metadata)
  }

  /// Re-applies Dew's compat wrapper and regenerates metadata on an already staged extension directory,
  /// preserving its original manifest if previously saved.
  @discardableResult
  public static func normalizeInPlace(
    directory stagedDir: URL,
    id: String,
    originalManifestData: Data? = nil,
    originalManifestString: String? = nil,
    isUnpacked: Bool = false,
    installedFromWebStore: Bool = false,
    sourcePath: String? = nil,
    isEnabled: Bool = true
  ) throws -> ChromeExtensionMetadata {
    let fm = FileManager.default
    let extRoot = stagedDir.deletingLastPathComponent()
    let backupURL = extRoot.appendingPathComponent(originalManifestFileName)
    let manifestURL = stagedDir.appendingPathComponent("manifest.json")

    let origData: Data
    let origString: String
    if let originalManifestData, let originalManifestString {
      origData = originalManifestData
      origString = originalManifestString
      try origData.write(to: backupURL)
    } else if fm.fileExists(atPath: backupURL.path) {
      origData = try Data(contentsOf: backupURL)
      origString = String(data: origData, encoding: .utf8) ?? "{}"
    } else {
      origData = try Data(contentsOf: manifestURL)
      origString = String(data: origData, encoding: .utf8) ?? "{}"
      try origData.write(to: backupURL)
    }

    guard var manifest = try JSONSerialization.jsonObject(with: origData) as? [String: Any] else {
      throw ChromeExtensionPackageError("manifest.json is not a JSON object")
    }

    let rawName = localizedString(manifest["name"] as? String, in: stagedDir, manifest: manifest)
    let rawDescription = localizedString(manifest["description"] as? String, in: stagedDir, manifest: manifest)
    let version = (manifest["version"] as? String) ?? "1.0"

    let rawPermissions = (manifest["permissions"] as? [Any] ?? []).compactMap { $0 as? String }
    let requestedNativeMessaging = rawPermissions.contains("nativeMessaging")
    let rawHostPermissions = (manifest["host_permissions"] as? [Any] ?? []).compactMap { $0 as? String }
    let patternPerms = rawPermissions.filter { $0.contains("://") || $0 == "<all_urls>" }
    let apiPerms = rawPermissions.filter { !$0.contains("://") && $0 != "<all_urls>" }
    let allHostPerms = rawHostPermissions + patternPerms

    // Ensure "nativeMessaging" is declared in the staged manifest so __dew_compat__ bridge calls work in MV2 & MV3.
    var patchedPermissions = rawPermissions
    if !requestedNativeMessaging {
      patchedPermissions.append("nativeMessaging")
    }
    manifest["permissions"] = patchedPermissions

    // Action info (`action` in MV3, `browser_action` / `page_action` in MV2).
    let actionDict: [String: Any]?
    let actionType: String?
    if let d = manifest["action"] as? [String: Any] {
      actionDict = d; actionType = "action"
    } else if let d = manifest["browser_action"] as? [String: Any] {
      actionDict = d; actionType = "browser_action"
    } else if let d = manifest["page_action"] as? [String: Any] {
      actionDict = d; actionType = "page_action"
    } else {
      actionDict = nil; actionType = nil
    }
    let actionDefaultTitle = localizedString(actionDict?["default_title"] as? String, in: stagedDir, manifest: manifest) ?? rawName
    let actionDefaultPopup = actionDict?["default_popup"] as? String
    let actionDefaultIconPath = pickIconPath(from: actionDict?["default_icon"]) ?? pickIconPath(from: manifest["icons"])

    // Side panel default path.
    let sidePanelDict = manifest["side_panel"] as? [String: Any]
    let defaultSidePanelPath = sidePanelDict?["default_path"] as? String
    let hasSidePanelPerm = apiPerms.contains("sidePanel")

    // URL overrides.
    var overrides: [String: String] = [:]
    if let rawOverrides = manifest["chrome_url_overrides"] as? [String: Any] {
      for (k, v) in rawOverrides {
        if let s = v as? String { overrides[k] = s }
      }
    }

    // Managed storage schema defaults.
    let managedDefaultsJSON = extractManagedSchemaDefaultsJSON(manifest: manifest, stagedDir: stagedDir)

    // Write compat JS script into extension root.
    let compatURL = stagedDir.appendingPathComponent(compatScriptFileName)
    let compatSource = ChromeCompatScript.runtimeShim(
      extensionID: id,
      metadataManagedDefaultsJSON: managedDefaultsJSON,
      defaultSidePanelPath: defaultSidePanelPath,
      requestedPermissions: apiPerms
    )
    try compatSource.write(to: compatURL, atomically: true, encoding: .utf8)

    // Inject compat script into MV3 service_worker or MV2 background scripts/page.
    var bgPagePath: String?
    if var bg = manifest["background"] as? [String: Any] {
      if let swPath = bg["service_worker"] as? String, !swPath.isEmpty {
        let isModule = (bg["type"] as? String) == "module"
        let trimmed = swPath.hasPrefix("/") ? String(swPath.dropFirst()) : (swPath.hasPrefix("./") ? String(swPath.dropFirst(2)) : swPath)
        let swFileURL = stagedDir.appendingPathComponent(trimmed)
        let swDir = swFileURL.deletingLastPathComponent()
        let swFilename = swFileURL.lastPathComponent
        let wrapperURL = swDir.appendingPathComponent(swEntryFileName)
        let relativePrefix = swDir.standardizedFileURL == stagedDir.standardizedFileURL ? "" :
          trimmed.dropLast(swFilename.count).description
        let wrapperContent: String
        if isModule {
          wrapperContent = """
          import '/\(compatScriptFileName)';
          import './\(swFilename)';
          """
        } else {
          wrapperContent = """
          importScripts('/\(compatScriptFileName)', './\(swFilename)');
          """
        }
        try fm.createDirectory(at: swDir, withIntermediateDirectories: true)
        try wrapperContent.write(to: wrapperURL, atomically: true, encoding: .utf8)
        bg["service_worker"] = relativePrefix + swEntryFileName
      }
      if var scripts = bg["scripts"] as? [Any] {
        let strScripts = scripts.compactMap { $0 as? String }
        if strScripts.first != compatScriptFileName {
          scripts.removeAll { ($0 as? String) == compatScriptFileName }
          scripts.insert(compatScriptFileName, at: 0)
          bg["scripts"] = scripts
        }
      }
      if let pagePath = bg["page"] as? String, !pagePath.isEmpty {
        bgPagePath = pagePath
        let cleanPage = pagePath.hasPrefix("/") ? String(pagePath.dropFirst()) : pagePath
        let pageURL = stagedDir.appendingPathComponent(cleanPage)
        try injectScriptTagIntoHTML(at: pageURL, scriptSrc: "/\(compatScriptFileName)")
      }
      manifest["background"] = bg
    }

    let optionsPath = (manifest["options_ui"] as? [String: Any])?["page"] as? String
      ?? manifest["options_page"] as? String

    // Inject compat script into extension HTML pages (popups, options, dashboards, side panels, offscreen docs)
    // so they receive the compat Chrome namespaces synchronously even inside WebKit-owned WKWebExtensionAction.popupWebView.
    injectCompatScriptIntoExtensionHTMLPages(in: stagedDir, scriptSrc: "/\(compatScriptFileName)")

    let homepageURL = manifest["homepage_url"] as? String
    let warnings = ExtensionPermissionMessages.lines(forManifest: origString)

    let patchedData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    try patchedData.write(to: manifestURL)

    let meta = ChromeExtensionMetadata(
      id: id,
      name: rawName ?? id,
      version: version,
      description: rawDescription ?? "",
      isEnabled: isEnabled,
      isUnpacked: isUnpacked,
      installedFromWebStore: installedFromWebStore,
      sourcePath: sourcePath,
      originalPermissions: apiPerms,
      originalHostPermissions: allHostPerms,
      requestedNativeMessaging: requestedNativeMessaging,
      actionType: actionType,
      actionDefaultTitle: actionDefaultTitle,
      actionDefaultPopup: actionDefaultPopup,
      actionDefaultIconPath: actionDefaultIconPath,
      defaultSidePanelPath: defaultSidePanelPath,
      hasSidePanelPermission: hasSidePanelPerm,
      chromeURLOverrides: overrides,
      managedDefaultsJSON: managedDefaultsJSON,
      hasWebRequestBlocking: apiPerms.contains("webRequestBlocking") && apiPerms.contains("webRequest"),
      webRequestBlockingURLs: allHostPerms,
      backgroundPagePath: bgPagePath,
      optionsPagePath: optionsPath,
      homepageURLString: homepageURL,
      incognitoAllowed: false,
      permissionWarnings: warnings,
      originalManifestJSON: origString
    )
    try saveMetadata(meta, to: extRoot)
    return meta
  }

  public static func saveMetadata(_ metadata: ChromeExtensionMetadata, to extensionFolder: URL) throws {
    let url = extensionFolder.appendingPathComponent(metadataFileName)
    let data = try JSONEncoder().encode(metadata)
    try data.write(to: url, options: .atomic)
  }

  public static func loadMetadata(from extensionFolder: URL) -> ChromeExtensionMetadata? {
    let url = extensionFolder.appendingPathComponent(metadataFileName)
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(ChromeExtensionMetadata.self, from: data)
  }

  public static func iconPNGData(for metadata: ChromeExtensionMetadata, stagedDir: URL) -> Data? {
    guard let manifestData = metadata.originalManifestJSON.data(using: .utf8),
          let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else { return nil }
    let relPath = pickIconPath(from: manifest["icons"]) ?? metadata.actionDefaultIconPath
    guard let relPath else { return nil }
    let clean = relPath.hasPrefix("/") ? String(relPath.dropFirst()) : relPath
    let iconURL = stagedDir.appendingPathComponent(clean)
    guard let image = NSImage(contentsOf: iconURL) else { return try? Data(contentsOf: iconURL) }
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }

  // MARK: Helpers

  private static func injectCompatScriptIntoExtensionHTMLPages(in root: URL, scriptSrc: String) {
    guard let enumerator = FileManager.default.enumerator(
      at: root,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: [.skipsHiddenFiles]
    ) else { return }
    for case let fileURL as URL in enumerator {
      let ext = fileURL.pathExtension.lowercased()
      guard ext == "html" || ext == "htm" else { continue }
      if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
         values.isRegularFile == true,
         (values.fileSize ?? 0) <= 1_000_000 {
        try? injectScriptTagIntoHTML(at: fileURL, scriptSrc: scriptSrc)
      }
    }
  }

  private static func injectScriptTagIntoHTML(at url: URL, scriptSrc: String) throws {
    guard FileManager.default.fileExists(atPath: url.path),
          var html = try? String(contentsOf: url, encoding: .utf8) else { return }
    let tag = "<script src=\"\(scriptSrc)\"></script>"
    guard !html.contains(tag) else { return }
    // Only inject into full HTML documents (skip partial fragments/templates).
    if let range = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) {
      html.insert(contentsOf: "\n\(tag)", at: range.upperBound)
      try html.write(to: url, atomically: true, encoding: .utf8)
    } else if let range = html.range(of: "<html[^>]*>", options: [.regularExpression, .caseInsensitive]) {
      html.insert(contentsOf: "\n<head>\(tag)</head>", at: range.upperBound)
      try html.write(to: url, atomically: true, encoding: .utf8)
    }
  }

  private static func extractManagedSchemaDefaultsJSON(manifest: [String: Any], stagedDir: URL) -> String? {
    guard let storage = manifest["storage"] as? [String: Any],
          let schemaPath = storage["managed_schema"] as? String else { return nil }
    let clean = schemaPath.hasPrefix("/") ? String(schemaPath.dropFirst()) : schemaPath
    let url = stagedDir.appendingPathComponent(clean)
    guard let data = try? Data(contentsOf: url),
          let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let properties = schema["properties"] as? [String: Any] else { return nil }
    var defaults: [String: Any] = [:]
    for (key, value) in properties {
      if let propDict = value as? [String: Any], let defVal = propDict["default"] {
        defaults[key] = defVal
      }
    }
    guard !defaults.isEmpty,
          let jsonData = try? JSONSerialization.data(withJSONObject: defaults),
          let text = String(data: jsonData, encoding: .utf8) else { return "{}" }
    return text
  }

  private static func pickIconPath(from value: Any?) -> String? {
    if let str = value as? String, !str.isEmpty { return str }
    guard let dict = value as? [String: Any] else { return nil }
    let ranked = dict.compactMap { k, v -> (Int, String)? in
      guard let size = Int(k), let path = v as? String, !path.isEmpty else { return nil }
      return (size, path)
    }.sorted { $0.0 < $1.0 }
    if let match = ranked.first(where: { $0.0 >= 48 }) { return match.1 }
    return ranked.last?.1
  }

  private static func localizedString(_ raw: String?, in dir: URL, manifest: [String: Any]) -> String? {
    guard let raw else { return nil }
    guard raw.hasPrefix("__MSG_"), raw.hasSuffix("__"), raw.count > 8 else { return raw }
    let key = String(raw.dropFirst(6).dropLast(2))
    let defaultLocale = (manifest["default_locale"] as? String) ?? "en"
    for locale in [Locale.current.language.languageCode?.identifier ?? defaultLocale, defaultLocale, "en", "en_US"] {
      let messagesURL = dir.appendingPathComponent("_locales/\(locale)/messages.json")
      if let data = try? Data(contentsOf: messagesURL),
         let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        // i18n keys in Chromium are matched case-insensitively.
        if let entry = (dict[key] ?? dict.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value) as? [String: Any],
           let msg = entry["message"] as? String {
          return msg
        }
      }
    }
    return raw
  }

  private static func copyDirectoryContents(from source: URL, to destination: URL) throws {
    let fm = FileManager.default
    let entries = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
    for entry in entries {
      try fm.copyItem(at: entry, to: destination.appendingPathComponent(entry.lastPathComponent))
    }
  }

  private static func extractZip(_ zipURL: URL, to destination: URL) throws {
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-qq", "-o", zipURL.path, "-d", destination.path]
    let errPipe = Pipe()
    unzip.standardError = errPipe
    try unzip.run()
    unzip.waitUntilExit()
    if unzip.terminationStatus == 0 || unzip.terminationStatus == 1 {
      return
    }
    // Fallback to ditto for archives with extended ZIP metadata.
    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = ["-x", "-k", zipURL.path, destination.path]
    let dittoErr = Pipe()
    ditto.standardError = dittoErr
    try ditto.run()
    ditto.waitUntilExit()
    guard ditto.terminationStatus == 0 else {
      let msg = String(data: dittoErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        ?? String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        ?? "Could not unpack archive"
      throw ChromeExtensionPackageError(msg.trimmingCharacters(in: .whitespacesAndNewlines))
    }
  }

  private static func unwrapSingleFolderIfNeeded(in dir: URL) throws -> URL {
    let fm = FileManager.default
    if fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) {
      return dir
    }
    let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
      .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
    if items.count == 1 {
      var isSubdir: ObjCBool = false
      if fm.fileExists(atPath: items[0].path, isDirectory: &isSubdir), isSubdir.boolValue,
         fm.fileExists(atPath: items[0].appendingPathComponent("manifest.json").path) {
        return items[0]
      }
    }
    return dir
  }
}
