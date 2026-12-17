// Edge for Mac's latest real build per Chromium major (see SiteUserAgentVersions). The engine train writes the
// engine's major from Microsoft's release feed; a hand edit keeps one major per line, in this shape.
extension SiteUserAgentVersions {
  public static let edgeMacByMajor: [Int: String] = [
    158: "158.0.4370.61",
    159: "159.0.4402.43",
  ]
}
