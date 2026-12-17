import Foundation
import DewCore

/// `dew text`, `dew text --markdown` and `dew html`: page text for agents.
/// One walk over the page in a small script of Dew's own, applying `DewPageVisibility`, renders plain text, markdown or
/// HTML; the app adds the header (`DewPageText`) and cuts the text, not the header, to `--max-chars` / `--offset`
/// (`DewOutputWindow`, which `handle` leaves to these two).
extension DewCommands {
  func text(_ args: DewArguments, html: Bool) async throws -> Output {
    let markdown = args.has("markdown")
    if html && markdown { throw Failure("dew html has no --markdown (dew text --markdown)", code: 2) }
    if args.has("full") && !markdown { throw Failure("--full goes with --markdown: plain text is always the whole page", code: 2) }
    let window = try DewOutputWindow(args)
    let format: DewPageText.Format = html ? .html : markdown ? .markdown : .text
    let page = try tab(args[option: "tab"], popups: true)
    if let warning = try readErrorCard(page) { return warning }
    try await requireAgentAccess(to: page)
    let browser = try await browser(page)
    let selector = args[option: "selector"] ?? args.positionals.first
    let keepHidden = args.has("all-text")
    let options: [String: Any] = ["format": format.rawValue, "all": keepHidden, "full": args.has("full"), "selector": selector ?? NSNull()]
    // The pop-ups open over the page are said after it: they're pages of their own (`--tab popup-<id>`).
    return notingOpenPopups(try await answering(page) { [self] in
      // In Dew's isolated world: a `--selector` is Dew Agent's words, and the page's own scripts mustn't see it.
      guard let result = try await evaluateInDewWorld(browser, "\(Self.pageReadScript)(\(Self.json(options)))") as? [String: Any] else {
        throw Failure("the page has no document yet")
      }
      if let failure = result["error"] as? String { throw Failure(failure == "selector" ? "nothing matches \(selector ?? "")" : failure) }
      let content = result["text"] as? String ?? ""
      let hiddenData = result["hidden"] as? [String: Any] ?? [:]
      let hidden = DewPageText.Hidden(blocks: hiddenData["blocks"] as? Int ?? 0, bytes: hiddenData["bytes"] as? Int ?? 0,
                                      reasons: hiddenData["reasons"] as? [String: Int] ?? [:],
                                      reasonBytes: hiddenData["reasonBytes"] as? [String: Int] ?? [:])
      let cut = try window?.cut(content)
      let shown = cut?.content ?? content
      let flags = DewPageText.flags(in: shown)
      let origin = DewPageText.origin(of: page.url)
      let mainOnly = markdown && (result["from"] as? String).map { $0 != "page" && $0 != "selector" } == true
      var lines = [DewPageText.header(format: format, origin: origin, hidden: hidden, keptHidden: keepHidden,
                                      mainContentOnly: mainOnly, flags: flags), shown]
      if let note = cut.flatMap({ DewPageText.truncationNote($0, format: format) }) { lines.append(note) }

      var data: [String: Any] = ["untrusted": true, "source": "page", "origin": origin, "url": page.url?.absoluteString ?? "",
                                 "title": result["title"] as? String ?? "", "format": format.rawValue, "text": shown,
                                 "chars": content.count,
                                 "hidden": ["blocks": hidden.blocks, "bytes": hidden.bytes, "reasons": hidden.reasons, "kept": keepHidden,
                                            "tricks": ["blocks": hidden.tricks.blocks, "bytes": hidden.tricks.bytes],
                                            "notRevealed": hidden.notRevealed],
                                 "flags": flags.map(\.json)]
      if let cut {
        data["offset"] = cut.offset
        data["more"] = cut.more
        data["nextOffset"] = orNull(cut.nextOffset)
      }
      if markdown {
        var main: [String: Any] = ["from": result["from"] as? String ?? "page"]
        if let clutter = result["clutter"] as? [String: Any] { main["leftOut"] = clutter }
        data["mainContent"] = main
      }
      return Output(lines.joined(separator: "\n"), data: data)
    }, on: page)
  }

  /// `dew text --markdown` as a script that returns the page's main content as one string (`DewPageRead`).
  static let markdownTextScript = DewPageRead.markdownTextScript

  /// Reads the page (or `selector`'s element) as `format` (`DewPageRead`).
  static let pageReadScript = DewPageRead.script
}
