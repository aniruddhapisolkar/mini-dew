import Foundation

/// Site "User agent": the user agent a page sends and its scripts see, and with it the UA client hints
/// (`Sec-CH-UA*` headers, `navigator.userAgentData`). No metadata = no client hints, as for Safari's shapes.
public struct UserAgentOverride: Equatable, Sendable {
  public var userAgent: String
  public var metadata: UserAgentMetadata?
  /// `navigator.platform` (nil = the engine's own, "MacIntel" on a Mac, which Chrome, Edge and Safari on a Mac report too).
  public var platform: String?

  public init(userAgent: String, metadata: UserAgentMetadata? = nil, platform: String? = nil) {
    self.userAgent = userAgent
    self.metadata = metadata
    self.platform = platform
  }
}

/// What a Chromium browser reports as its UA client hints: CDP's `Emulation.UserAgentMetadata`.
public struct UserAgentMetadata: Equatable, Sendable {
  public struct Brand: Equatable, Sendable {
    public var brand: String
    public var version: String
    public init(_ brand: String, _ version: String) {
      self.brand = brand
      self.version = version
    }
  }

  /// `Sec-CH-UA`, `navigator.userAgentData.brands`: major versions.
  public var brands: [Brand]
  /// `Sec-CH-UA-Full-Version-List`: the same brands with full versions.
  public var fullVersionList: [Brand]
  /// `Sec-CH-UA-Full-Version` (deprecated, still asked for).
  public var fullVersion: String
  public var platform: String
  public var platformVersion: String
  public var architecture: String
  public var model: String
  public var mobile: Bool
  public var bitness: String
  public var wow64: Bool
  public var formFactors: [String]

  public init(brands: [Brand], fullVersionList: [Brand], fullVersion: String, platform: String, platformVersion: String,
              architecture: String, model: String, mobile: Bool, bitness: String, wow64: Bool, formFactors: [String]) {
    self.brands = brands
    self.fullVersionList = fullVersionList
    self.fullVersion = fullVersion
    self.platform = platform
    self.platformVersion = platformVersion
    self.architecture = architecture
    self.model = model
    self.mobile = mobile
    self.bitness = bitness
    self.wow64 = wow64
    self.formFactors = formFactors
  }

  /// CDP's `userAgentMetadata` parameter (`Emulation.setUserAgentOverride`).
  public var cdpParameter: [String: Any] {
    func list(_ brands: [Brand]) -> [[String: String]] { brands.map { ["brand": $0.brand, "version": $0.version] } }
    return ["brands": list(brands), "fullVersionList": list(fullVersionList), "fullVersion": fullVersion,
            "platform": platform, "platformVersion": platformVersion, "architecture": architecture, "model": model,
            "mobile": mobile, "bitness": bitness, "wow64": wow64, "formFactors": formFactors]
  }

  /// The brand list Chromium itself makes for a browser named `brand` (`embedder_support::GenerateBrandVersionList`,
  /// seeded by the major version): a GREASE brand, "Chromium" and `brand`, in an order the major version picks.
  /// `brandVersion` is `brand`'s own when it differs from Chromium's (Edge's full build beside Chromium's).
  public static func chromiumBrands(major: Int, brand: String, version: String, brandVersion: String? = nil,
                                    fullVersions: Bool) -> [Brand] {
    let greaseyChars = [" ", "(", ":", "-", ".", "/", ")", ";", "=", "?", "_"]
    let greasedVersions = ["8", "99", "24"]
    let seed = max(major, 0)
    let greaseVersion = greasedVersions[seed % greasedVersions.count]
    let grease = Brand("Not\(greaseyChars[seed % greaseyChars.count])A\(greaseyChars[(seed + 1) % greaseyChars.count])Brand",
                       fullVersions ? greaseVersion + ".0.0.0" : greaseVersion)
    let list = [grease, Brand("Chromium", version), Brand(brand, brandVersion ?? version)]
    let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
    let order = orders[seed % orders.count]
    var shuffled = list
    for (i, position) in order.enumerated() { shuffled[position] = list[i] }
    return shuffled
  }
}

/// The Mac the hints describe: what Chrome itself reports here (`platformVersion` is macOS's version, `architecture`
/// "arm" on Apple silicon, Rosetta included, else "x86").
public struct UserAgentHost: Equatable, Sendable {
  public var macOSVersion: String
  public var architecture: String

  public init(macOSVersion: String, architecture: String) {
    self.macOSVersion = macOSVersion
    self.architecture = architecture
  }

  public static let current: UserAgentHost = {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    var arm: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let isArm = sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0) == 0 && arm == 1
    return UserAgentHost(macOSVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)", architecture: isArm ? "arm" : "x86")
  }()
}

/// The user agents service and shared workers start with (pending Chromium patch 0076): their site's "User agent",
/// as their pages have it. Hosts as `PagePreference.normalizedHost` gives them; `everySite` for the others (the
/// default row's).
public struct WorkerUserAgentTable: Equatable, Sendable {
  public var everySite: UserAgentOverride?
  public var hosts: [String: UserAgentOverride]

  public init(everySite: UserAgentOverride? = nil, hosts: [String: UserAgentOverride] = [:]) {
    self.everySite = everySite
    self.hosts = hosts
  }

  /// The export's JSON: `{"default": ENTRY|null, "hosts": {"example.com": ENTRY}}`, ENTRY `{"userAgent", "metadata"}`
  /// (CDP's `UserAgentMetadata`; none: no client hints).
  public var json: String {
    func entry(_ o: UserAgentOverride) -> [String: Any] {
      var e: [String: Any] = ["userAgent": o.userAgent]
      if let metadata = o.metadata { e["metadata"] = metadata.cdpParameter }
      return e
    }
    let object: [String: Any] = ["default": everySite.map(entry) ?? NSNull(), "hosts": hosts.mapValues(entry)]
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return String(data: data, encoding: .utf8) ?? "{}"
  }
}
