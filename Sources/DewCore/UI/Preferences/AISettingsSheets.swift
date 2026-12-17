import Foundation

/// The sheets Settings › AI's rows open over Settings, which keep the AI section quiet: Auto mode's, Folders' and How
/// Tidy sorts'. Here: their ids (`dew ui state`'s `shownSettingsSheetID`), the rows' summaries and Auto mode's words.
/// The row stays on the page with a summary and a button, as Waypoints' does; the feature switches, Daily allowance and
/// Translate into stay on the page.
public enum AISettingsSheets {
  /// Under Ask Dew: the switch stays on the page, Configure opens what auto mode may answer and what always asks.
  public static let autoMode = "autoMode"
  /// Under Use your files: the folders Dew Agent may always read, with their menus, Remove, Add Folder and Show log.
  public static let folders = "dewAgentFolders"
  /// Under Tidy pages: the person's instructions for Tidy, with the characters left.
  public static let tidy = "tidyInstructions"
  /// Browsing's one row: the six page features' switches, Reading's and Organizing's, with their own settings.
  public static let pageFeatures = "pageFeatures"
  /// Manage on Hindsight's row: how long it keeps pages, what else it keeps, the sites it skips, Export, Delete everything.
  public static let hindsight = "hindsight"

  /// Auto mode's sheet. What it may answer is the steps Dew Agent's gate reviews, what always asks its floors and
  /// its refusals. A switch for
  /// another kind of step auto mode may answer (sites, sign-ins) goes in its first group, under the text.
  public enum AutoMode {
    public static let subtitle = "Dew Agent asks only when it can't tell you meant it."
    public static let allowsGroup = "What auto mode can allow"
    public static let allowsSubtitle = "Sending and posting, forms Dew Agent filled in, creating and deleting, downloads, choosing files, "
      + "searches on other sites, and opening an address nobody gave."
    /// The switch for site cards (`DewAgentSiteSettings.autoDecide`), sealed and the person's,
    /// as sign-ins' is. A site card's Allow ⌄ menu turns it on too (`sitesItem`).
    public static let sitesTitle = "Let auto mode decide sites"
    public static let sitesSubtitle = "Chooses sites from what you asked. Payments and the rest below still ask."
    /// The item in a site card's Allow ⌄ menu that turns the switch on.
    public static let sitesItem = "Let auto mode decide sites from now on"
    /// What another agent's click on the switch or the item hears (`AgentInput.refused`).
    public static let sitesRefusal = "Only you can let auto mode decide sites."
    public static let allowsFooter = "Auto mode goes by what you wrote in this chat, never by what a page says."
    public static let asksGroup = "Always asks you"
    public static let asksSubtitle = "Also moving money, anything on a page that takes a payment, changing how you sign in, "
      + "and any step Dew can't check."
    /// The asks outside a page (files, commands, messaging agents): created as floors, the person's.
    public static let localSubtitle = "Opening folders or secret files, running commands, and messaging your agents unless coordination is on."
    public static let asksFooter = "Dew Agent never types passwords, one-time codes or card details. You fill those in, or Dew fills a login you allowed."
  }

  /// Folders' row and sheet.
  public enum Folders {
    public static let subtitle = "Folders Dew Agent can always read."
    public static let sheetSubtitle = "Folders Dew Agent can always read. A folder you give for one chat stays with that chat."
    public static let empty = "Dew Agent can't see any folders yet."

    /// "No folders yet.", "1 folder", "3 folders · 1 not found" (one whose bookmark leads nowhere now).
    public static func summary(count: Int, missing: Int) -> String {
      guard count > 0 else { return "No folders yet." }
      let folders = count == 1 ? "1 folder" : "\(count) folders"
      return missing > 0 ? "\(folders) · \(missing) not found" : folders
    }
  }

  /// How Tidy sorts' row and sheet.
  public enum Tidy {
    public static let subtitle = "Write in your own words how to group your pages. Tidy never closes pages or moves pinned ones."
    public static let example = "Keep GitHub and Linear together. Group by project, not by site. Never make folders."
    /// The row's line while there are no instructions: what Edit is for.
    public static let none = "Tell Tidy in your own words how to group your pages."

    /// The row's line: the instructions on one line, in quotes (the row cuts it to its width), or `none`.
    public static func summary(_ instructions: String) -> String {
      let line = instructions.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }.joined(separator: " ")
      return line.isEmpty ? none : "“\(line)”"
    }

    /// The instructions are at most this long: the field stops there, `dew settings` refuses longer.
    public static let maximumLength = 500

    /// "12 left", shown once the text is within 50 characters of `maximumLength`; nil before.
    public static func left(_ instructions: String) -> String? {
      instructions.count > maximumLength - 50 ? "\(maximumLength - instructions.count) left" : nil
    }

    /// Instructions as kept: line breaks as "\n" (blank lines between paragraphs one), tabs as spaces, other control
    /// characters, every invisible format character (bidi overrides and isolates, zero-width space, tag characters, which
    /// hide text the person can't see) and the supplementary variation selectors dropped, each line and the whole
    /// trimmed. The joiners U+200C and U+200D stay (👩‍💻 and Persian need them), and so does U+FE0F. Not cut.
    public static func clean(_ text: String) -> String {
      let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
      let scalars = unified.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
        if scalar == "\n" { return scalar }
        if scalar == "\t" { return " " }
        if CharacterSet.newlines.contains(scalar) { return "\n" }
        if scalar == "\u{200C}" || scalar == "\u{200D}" { return scalar }
        if dropped.contains(scalar.value) { return nil }
        switch scalar.properties.generalCategory {
        case .control, .format: return nil
        default: return scalar
        }
      }
      var lines: [String] = []
      for line in String(String.UnicodeScalarView(scalars)).components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty, lines.last?.isEmpty ?? true { continue }
        lines.append(trimmed)
      }
      while lines.last?.isEmpty == true { lines.removeLast() }
      return lines.joined(separator: "\n")
    }

    /// The supplementary variation selectors (U+E0100–E01EF): invisible, and not format characters.
    private static let dropped: ClosedRange<UInt32> = 0xE0100...0xE01EF
  }
}
