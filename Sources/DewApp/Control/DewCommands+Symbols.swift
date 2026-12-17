import AppKit
import DewCore

/// `dew symbol`: drawn symbols, for a person at a terminal and an outside agent
/// through `dew mcp`. `draw` checks an SVG as Dew Agent's drawing does, keeps it as a draft (shown, never kept or synced)
/// and answers with the same picture and notes, so an agent draws with its own model; putting it on a button stays the
/// person's (`dew buttons icon <button> custom:<id>`, or Dew Agent on its card). `list` names the drawn symbols here.
extension DewCommands {
  func symbol(_ args: DewArguments) async throws -> Output {
    switch args.positionals.first?.lowercased() ?? "list" {
    case "list":
      let kept = try app.library.drawnSymbols.map { ($0, false) }
      let lines = kept.map { s, _ in "\(s.name)  custom:\(DrawnSymbol.text(for: s.id))" }
      return Output(lines.isEmpty ? "No drawn symbols." : lines.joined(separator: "\n"),
                    data: kept.map { s, _ in ["id": "custom:" + DrawnSymbol.text(for: s.id), "name": s.name, "by": s.by] })
    case "draw":
      guard let svg = args[option: "svg"], !svg.isEmpty else {
        throw Failure("usage: dew symbol draw --svg '<svg viewBox=\"0 0 120 120\">…</svg>' [--name <name>]", code: 2)
      }
      // The checks, the outline and what it measured off the main thread, as Dew Agent's drawing does: stroking a
      // drawing within every limit can take tenths of a second.
      let heavier = NSFont.Weight.semibold.rawValue
      let checked = await Task.detached(priority: .userInitiated) { () -> SymbolChecked in
        do {
          return SymbolChecked(outline: try DrawnSymbolOutline.make(svg), notes: DrawnSymbolReview.notes(svg, heavier: heavier) ?? [])
        } catch {
          return SymbolChecked(problem: "\(error)")
        }
      }.value
      guard let outline = checked.outline else { throw Failure("The SVG \(checked.problem ?? "doesn't draw").") }
      guard let png = DrawnSymbolPreview.drawer(outline) else { throw Failure("It couldn't be drawn.") }
      let draft = DrawnSymbol(name: DrawnSymbol.cleanName(args[option: "name"] ?? "Icon"), svg: svg, by: Self.fromAgent ? "agent" : "you")
      // In Dew's own folder, as a screenshot through `dew mcp` is.
      let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dew/symbol-\(DrawnSymbol.text(for: draft.id)).png")
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try png.write(to: url)
      Self.keepNewestSymbolPictures(in: url.deletingLastPathComponent())
      DrawnSymbolCatalog.addDraft(draft)
      DrawnSymbolCatalog.seed(draft, weight: 0, outline: outline)
      let id = "custom:" + DrawnSymbol.text(for: draft.id)
      let notes = checked.notes
      let message = "Drew \(draft.name): \(id), a draft on no button yet. "
        + (notes.isEmpty ? "The measures find nothing off." : "What it measured: " + notes.joined(separator: " "))
        + " To use it: dew buttons icon <button> \(id), the person's to run, or ask Dew."
      return Output(message, data: ["path": url.path, "width": 760, "height": 380, "id": id, "notes": notes, "message": message])
    default:
      throw Failure("no dew symbol \(args.positionals.first ?? ""): draw or list", code: 2)
    }
  }

  /// The newest few `dew symbol draw` pictures are kept (`dew mcp` reads one after the answer); older ones go.
  static func keepNewestSymbolPictures(in folder: URL, keeping: Int = 5) {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let pictures = files.filter { $0.lastPathComponent.hasPrefix("symbol-") && $0.pathExtension == "png" }
      .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
      .sorted { $0.1 > $1.1 }
    for (old, _) in pictures.dropFirst(keeping) { try? FileManager.default.removeItem(at: old) }
  }
}

/// A drawing checked off the main thread (CGPath is immutable once made).
private struct SymbolChecked: @unchecked Sendable {
  var outline: CGPath?
  var notes: [String] = []
  var problem: String?
}
