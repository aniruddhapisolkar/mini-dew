import AppKit
import DewCore

// The Tips cards: one card in two sizes, made of Dew's own parts. The hint card is the strip (`HintStripView`,
// Hints/HintSidebarCard.swift's `HintA2StripBody`: icon, title and ✓ on one row, the words under it), the same interior
// as the sidebar's footer strip, the mini-window's and the card beside a Lazy Search row; the tour's is the large one
// (step dots, a 22 pt title, "Skip tour" and "Show me"); both are this file's pieces, laid out as stacks and drawn in
// one pass:
// - The surface is a toast's: Dew's Liquid Glass (`MaxGlassView` cut to `HintCardShape`) tinted with
//   `palette.background` (65 % light / 85 % dark / Ink glass in incognito) and the rows' emboss on its outline, tip
//   included. No rim. In full screen, with Reduce Transparency, or where our glass can't draw, the fill is solid
//   `palette.background` (plus a 0.5 pt inner hairline in light mode; dark already has the emboss's white hairline).
// - The title is the setup's face (display bold), the words the system's, with Lazy Search's clear glass keys in the
//   sentence (`HintGlassKey`), the caps of one shortcut never parted (`HintBodyText`'s runs and `HintFlow`).
// - The tour's last row is the setup's pair: the quiet action as words at the left, the main one a small flat button at
//   the right (`HintActions`).
// The design switches of the review build (`HintLook`, read in a debug build only) aren't drawn here: the app
// draws each switch's default, which is all a published build has.

/// The colors a card's parts are drawn in (`HintInk`).
struct HintInk {
  var title: NSColor
  var body: NSColor
  /// The main button ("Got it!", "Show me", "Done") and the ✓'s disc: the fill and what sits on it.
  var mainFill: NSColor
  var mainLabel: NSColor
  /// The quiet action ("Later", "Skip tour").
  var quietLabel: NSColor
  /// The strip's icon and its ✓ (`HintInk.discInk`): the card's color, where it reads on the frame's.
  var discInk: NSColor

  /// On the card, for a card whose color is `color` (the accent; a tour step's).
  @MainActor
  static func onCard(_ palette: Palette, color: NSColor? = nil, increasedContrast: Bool) -> HintInk {
    let color = color ?? palette.accent
    return HintInk(title: .labelColor, body: NSColor.labelColor.opacity(increasedContrast ? 1 : 0.8), mainFill: color,
                   mainLabel: onAccentFill(palette, on: color, increasedContrast: increasedContrast),
                   quietLabel: NSColor.labelColor.opacity(increasedContrast ? 1 : 0.7),
                   discInk: color.readable(on: palette.background, minimum: increasedContrast ? 7 : 3))
  }

  /// Personal and workspace colors use the app's primary text on the actual fill. Magic keeps the neutral
  /// background ink to avoid picking up a page tint. Increase Contrast asks for 7:1 without changing the fill.
  @MainActor
  static func onAccentFill(_ palette: Palette, on fill: NSColor? = nil, increasedContrast: Bool = false) -> NSColor {
    if palette.setting == .custom && !palette.incognito {
      return NSColor.labelColor.readable(on: fill ?? palette.accent, minimum: increasedContrast ? 7 : Contrast.text)
    }
    let base: NSColor = palette.setting == .magic && !palette.incognito ? .staticBackground : palette.background
    return increasedContrast ? base.readable(on: fill ?? palette.accent, minimum: 7) : base
  }
}

extension TourStep {
  /// The step's color (TourCardView.swift's `TourStep.color`): the accent on every step (`HintLook.stepColor`'s
  /// default), a color per step in the review build's other look.
  @MainActor
  func color(_ palette: Palette) -> NSColor {
    if HintLook.stepColor == .accent { return palette.accent }
    return switch self {
    case .lazySearch, .workspaceRow, .workspaces, .finale: palette.accent
    case .done, .askDew, .dewAgentSetup: palette.accentComplement
    case .sidebar, .split: palette.accentAlt
    }
  }
}

/// A card's title face: the setup's (display bold), as `HintType.titleNSFont` measures it.
@MainActor
enum HintType {
  static func titleFont(_ size: CGFloat) -> NSFont {
    // A tip's title follows Text size (it isn't one of the setup's hero moments, F7).
    DewType.font(size, weight: .bold, design: HintLook.titleFace == .rounded ? .rounded : .display)
  }
}

// MARK: - What a card draws

/// One thing a card draws in its words' layer, in the card's top-left coordinates.
private enum HintDrawn {
  case text(NSAttributedString, CGRect)
  case key(String, CGRect, more: Bool)
  case icon(String, CGRect, ink: NSColor, size: CGFloat)
  /// A step dot (a capsule).
  case capsule(CGRect, NSColor)
  /// A symbol in a color (the step's result ✓).
  case symbol(String, CGRect, NSColor, pointSize: CGFloat, weight: NSFont.Weight)
}

/// A card's button (`HintActions.Action`): its words, its E2E and accessibility id, and what it does.
struct HintCardAction {
  var title: String
  var id: String
  var perform: () -> Void
}

/// A card laid out at its own size: what it draws, where its buttons go, and where the ✓ of a hint just done goes.
private struct HintCardPlan {
  var size: CGSize = .zero
  var drawn: [HintDrawn] = []
  var quiet: (HintCardAction, CGRect)?
  /// A second quiet action at the row's right, where the main one goes (Sort with Dew's Ready card: Skip tour at the
  /// left, Not now at the right; the plan's own Open and Apply are in Dew Agent's chat).
  var quietRight: (HintCardAction, CGRect)?
  var main: (HintCardAction, CGRect, wide: Bool)?
  /// The ✓'s disc, where "Got it!" was (a hint just done).
  var check: CGRect?
  /// The step dots (for their accessibility) and the step's result line.
  var dots: CGRect?
  var result: CGRect?
  /// The title's frame (one heading to VoiceOver).
  var title: CGRect = .zero
  /// A hint's strip (`HintA2StripBody`), where it sits in the card.
  var strip: CGRect?
  /// Where a tour card's words end (its title, and its instructions or its result), above its buttons' row: the words
  /// before fade out within that much of the card as these come in (`HintCardView.takeWords`).
  var wordsBottom: CGFloat = 0
}

/// The pieces of a card's words that stay together on a line (`HintBodyText`'s runs, line for line).
private enum HintPiece: Hashable {
  case word(String)
  /// A word the catalog marks (`HintTextPart.emphasis`): semibold, in the card's color.
  case emphasis(String)
  case keys([String])
  case icon(String)
}

@MainActor
private enum HintCardPlanner {
  /// The buttons' row, grown with Text size as the body line does.
  static var mainHeight: CGFloat { DewType.height(34) }
  static var wideHeight: CGFloat { DewType.height(40) }

  static func wordFont(_ size: CGFloat) -> NSFont { DewType.font(size) }

  /// One line of text's height: the layout manager's default line height for `font`, rounded up.
  static func lineHeight(_ font: NSFont) -> CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }

  static func runs(_ parts: [HintTextPart]) -> [[HintPiece]] {
    var runs: [[HintPiece]] = []
    var joins = false
    var quoted = false
    func add(_ piece: HintPiece) {
      if joins, !runs.isEmpty { runs[runs.count - 1].append(piece) } else { runs.append([piece]) }
    }
    // Key caps and a control's icon stay on the line with the word before them, unless that word ends a sentence.
    func addKeeping(_ piece: HintPiece) {
      if !joins, let last = runs.last, !endsSentence(last), endsWithWord(last) {
        runs[runs.count - 1].append(.word(" "))
        runs[runs.count - 1].append(piece)
      } else {
        add(piece)
      }
    }
    // Plain and marked words alike: a mark or a quoted word stays on the word before it.
    func addWords(_ text: String, emphasized: Bool) {
      guard !text.isEmpty else { return }
      if text.hasPrefix(" ") { joins = false }
      for word in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
        let mark = !word.contains { $0.isLetter || $0.isNumber }
        if !joins, !runs.isEmpty, quoted || mark {
          runs[runs.count - 1].append(emphasized ? .emphasis(" " + word) : .word(" " + word))
        } else {
          add(emphasized ? .emphasis(word) : .word(word))
        }
        joins = false
        if let open = word.lastIndex(of: "“") {
          quoted = !word[open...].contains("”")
        } else if word.contains("”") {
          quoted = false
        }
      }
      joins = !text.hasSuffix(" ")
    }
    for part in parts {
      switch part {
      case .text(let text):
        addWords(text, emphasized: false)
      case .emphasis(let text):
        addWords(text, emphasized: true)
      case .keys(let keys):
        guard !keys.isEmpty else { continue }
        addKeeping(.keys(keys))
        joins = true
      case .icon(let name):
        addKeeping(.icon(name))
        joins = true
      }
    }
    return runs
  }

  static func endsWithWord(_ run: [HintPiece]) -> Bool {
    switch run.last {
    case .word, .emphasis: true
    default: false
    }
  }

  static func endsSentence(_ run: [HintPiece]) -> Bool {
    for piece in run.reversed() {
      let word: String
      switch piece {
      case .word(let w), .emphasis(let w): word = w
      default: continue
      }
      guard word.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
      let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: " ”’\"')"))
      return bare.hasSuffix(".") || bare.hasSuffix("?") || bare.hasSuffix("!")
    }
    return false
  }

  /// The words with their key caps, at `width` from `origin` (`HintBodyText` in `HintFlow`): their drawing and height.
  /// Marked words are semibold in `emphasis` (`HintBodyText`'s `emphasisInk`: the card's color where it reads).
  static func body(_ parts: [HintTextPart], ink: NSColor, emphasis: NSColor, size: CGFloat, width: CGFloat, origin: CGPoint,
                   more: Bool, into drawn: inout [HintDrawn]) -> CGFloat {
    let font = wordFont(size)
    let emphasisFont = DewType.font(size, weight: .semibold)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
    let emphasisAttributes: [NSAttributedString.Key: Any] = [.font: emphasisFont, .foregroundColor: emphasis]
    let wordHeight = lineHeight(font)
    // The words' size at Text size: their spacing and lines follow it; key caps keep theirs, icons grow half as much.
    let textSize = DewType.size(size)
    let iconSize = DewType.icon(size)
    let space = (textSize * 0.25).rounded()
    let lineHeight = (textSize * 1.42 * 2).rounded() / 2
    // Each run as one piece: its parts side by side (an HStack with no spacing), centered on its height.
    struct Placed { var drawn: [(HintDrawn, CGRect)]; var size: CGSize }
    var placed: [Placed] = []
    let runList = runs(parts)
    // A run that is one plain word (no key caps or icon: `HintIsSingleWord`).
    let singleWords = runList.map { run -> Bool in run.count == 1 && endsWithWord(run) }
    for run in runList {
      var items: [(kind: HintPiece, size: CGSize)] = []
      for piece in run {
        switch piece {
        case .word(let word):
          let w = (word as NSString).size(withAttributes: [.font: font]).width
          items.append((piece, CGSize(width: w, height: wordHeight)))
        case .emphasis(let word):
          let w = (word as NSString).size(withAttributes: [.font: emphasisFont]).width
          items.append((piece, CGSize(width: w, height: wordHeight)))
        case .keys(let keys):
          let caps = ShortcutModifiers.menuOrdered(keys).map { HintGlassKey.size(key: $0, height: size + 5) }
          let w = caps.map(\.width).reduce(0, +) + CGFloat(max(0, caps.count - 1)) * 3
          items.append((piece, CGSize(width: w, height: caps.map(\.height).max() ?? 0)))
        case .icon:
          items.append((piece, CGSize(width: iconSize + 7 + 4, height: iconSize + 7)))
        }
      }
      let height = items.map { $0.size.height }.max() ?? 0
      var x: CGFloat = 0
      var pieces: [(HintDrawn, CGRect)] = []
      for item in items {
        let frame = CGRect(x: x, y: (height - item.size.height) / 2, width: item.size.width, height: item.size.height)
        switch item.kind {
        case .word(let word):
          pieces.append((.text(NSAttributedString(string: word, attributes: attributes), frame), frame))
        case .emphasis(let word):
          pieces.append((.text(NSAttributedString(string: word, attributes: emphasisAttributes), frame), frame))
        case .keys(let keys):
          var kx = frame.minX
          for key in ShortcutModifiers.menuOrdered(keys) {
            let cap = HintGlassKey.size(key: key, height: size + 5)
            let capFrame = CGRect(x: kx, y: (height - cap.height) / 2, width: cap.width, height: cap.height)
            pieces.append((.key(key, capFrame, more: more), capFrame))
            kx += cap.width + 3
          }
        case .icon(let name):
          let box = CGRect(x: frame.minX + 2, y: frame.minY, width: iconSize + 7, height: iconSize + 7)
          pieces.append((.icon(name, box, ink: ink, size: iconSize), box))
        }
        x += item.size.width
      }
      placed.append(Placed(drawn: pieces, size: CGSize(width: ceil(x), height: ceil(height))))
    }
    // `HintFlow`: left to right, wrapping at `width`, each line `lineHeight` tall (or its tallest piece), the pieces
    // centered on it.
    var lines: [(items: [Int], width: CGFloat, height: CGFloat)] = [([], 0, lineHeight)]
    for (index, run) in placed.enumerated() {
      var line = lines[lines.count - 1]
      let lead = line.items.isEmpty ? 0 : space
      if !line.items.isEmpty, line.width + lead + run.size.width > width {
        lines.append(([index], run.size.width, max(lineHeight, run.size.height)))
        continue
      }
      line.items.append(index)
      line.width += lead + run.size.width
      line.height = max(line.height, run.size.height)
      lines[lines.count - 1] = line
    }
    // Left-aligned words fill their column, but a last line of one lone word takes the word before it down with it,
    // where the two fit (`HintFlow.lines`, unbalanced).
    if width.isFinite, lines.count > 1, let last = lines.last, last.items.count == 1, let only = last.items.first,
       singleWords[only], lines[lines.count - 2].items.count >= 2, let pulled = lines[lines.count - 2].items.last,
       placed[pulled].size.width + space + placed[only].size.width <= width {
      let p = lines.count - 2
      lines[p].items.removeLast()
      lines[p].width = lines[p].items.reduce(0) { $0 + placed[$1].size.width } + CGFloat(max(0, lines[p].items.count - 1)) * space
      lines[p].height = lines[p].items.reduce(lineHeight) { max($0, placed[$1].size.height) }
      lines[p + 1].items.insert(pulled, at: 0)
      lines[p + 1].width = placed[pulled].size.width + space + placed[only].size.width
      lines[p + 1].height = max(lineHeight, max(placed[pulled].size.height, placed[only].size.height))
    }
    var y = origin.y
    for line in lines {
      var x = origin.x
      for index in line.items {
        let run = placed[index]
        let top = y + (line.height - run.size.height) / 2
        for (item, _) in run.drawn { drawn.append(item.offset(x: x, y: top)) }
        x += run.size.width + space
      }
      y += line.height
    }
    return y - origin.y
  }

  /// The hint card (`HintCardView`) or the tour's (`TourCardView`), at its own size.
  static func plan(_ content: HintPresenter.Content, palette: Palette, side: HintCardSide?, celebrating: Bool,
                   actions: HintCardActions) -> HintCardPlan {
    let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    let m = HintCardMetrics.self
    var plan = HintCardPlan()
    let tip = m.tipLength
    let inset = CGPoint(x: m.padding + (side == .leading ? tip : 0), y: m.padding + (side == .top ? tip : 0))
    var y = inset.y
    let width: CGFloat
    switch content {
    case .hint(let model):
      // The strip (`HintCardView`: `HintA2StripBody` 244 pt wide, 11 pt in at the sides and 9 above and below, the tip
      // outside that), its ✓ the only button: no "Later" any more.
      let stripWidth: CGFloat = 244
      let stripHeight = HintStripView.height(model, width: stripWidth)
      let origin = CGPoint(x: 11 + (side == .leading ? tip : 0), y: 9 + (side == .top ? tip : 0))
      plan.strip = CGRect(x: origin.x, y: origin.y, width: stripWidth, height: stripHeight)
      plan.size = CGSize(width: ceil(stripWidth + 22 + (side == .leading || side == .trailing ? tip : 0)),
                         height: ceil(stripHeight + 18 + (side == .top || side == .bottom ? tip : 0)))
      return plan
    case .tour(let model):
      // Only a card sitting inside the sidebar under the open workspace row is the sidebar's width (TourCardView).
      width = model.anchor == .homeWorkspaceTile ? m.narrowTextWidth : m.textWidth
      let color = model.step.color(palette)
      let ink = HintInk.onCard(palette, color: color, increasedContrast: more)
      let showsDots = model.step != .finale
      if showsDots {
        // The setup's dots, small (`TourStepDots`): this step a 24 pt bar in its color.
        var x = inset.x
        for i in 1...max(model.stepCount, 1) {
          let w: CGFloat = i == model.stepIndex ? 24 : 7
          plan.drawn.append(.capsule(CGRect(x: x, y: y, width: w, height: 7),
                                     i == model.stepIndex ? color : NSColor.labelColor.opacity(0.35)))
          x += w + 6
        }
        plan.dots = CGRect(x: inset.x, y: y, width: x - 6 - inset.x, height: 7)
        y += 7 + 12
      }
      let font = HintType.titleFont(HintLook.tourTitle)
      let titleText = NSAttributedString(string: model.title, attributes: [.font: font, .foregroundColor: ink.title])
      let titleHeight = ceil(titleText.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                    options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
      plan.drawn.append(.text(titleText, CGRect(x: inset.x, y: y, width: width, height: titleHeight)))
      plan.title = CGRect(x: inset.x, y: y, width: width, height: titleHeight)
      y += titleHeight
      // No small line under the title; a tour picked up after a quit says so there, in the setup's gray.
      if model.resumed {
        let sub = NSAttributedString(string: "Picking up where you left off",
                                     attributes: [.font: DewType.font(13),
                                                  .foregroundColor: NSColor.labelColor.opacity(more ? 1 : 0.55)])
        let h = ceil(sub.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                      options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        plan.drawn.append(.text(sub, CGRect(x: inset.x, y: y + 6, width: width, height: h)))
        y += 6 + h
      }
      y += 12
      if let result = model.result {
        // The step was just done: what happened, in place of what to do (`TourResultLine`: the card kept saying to do
        // what had just been done), until Next. "✓ Marked as done" in the step's color, the buttons' height.
        let resultColor = color.readable(on: palette.background, minimum: more ? 7 : Contrast.text)
        let text = NSAttributedString(string: result, attributes: [.font: DewType.font(14, weight: .medium),
                                                                   .foregroundColor: resultColor])
        let mark = DewType.icon(17)
        let symbol = CGRect(x: inset.x, y: y + (mainHeight - mark) / 2, width: mark, height: mark)
        plan.drawn.append(.symbol("checkmark.circle.fill", symbol, resultColor, pointSize: DewType.icon(14), weight: .medium))
        let words = CGRect(x: symbol.maxX + 6, y: y + (mainHeight - lineHeight(DewType.font(14))) / 2,
                           width: width - 6 - mark, height: lineHeight(DewType.font(14)))
        plan.drawn.append(.text(text, words))
        plan.result = CGRect(x: inset.x, y: y, width: width, height: mainHeight)
        y += mainHeight
      } else {
        // Both inks made now, the one drawn picked by Increase contrast as the card last restyled (`HintEmphasisInk`;
        // its panel's appearance is plain Aqua or Dark Aqua; the card's restyle in init runs before its first draw), so
        // a card left open follows the setting when its restyle redraws the words.
        let plainEmphasis = color.readable(on: palette.background, minimum: Contrast.text)
        let strongEmphasis = color.readable(on: palette.background, minimum: 7)
        let emphasis = NSColor.dynamic { _ in HintEmphasisInk.increasedContrast ? strongEmphasis : plainEmphasis }
        y += body(model.bodyParts, ink: ink.body, emphasis: emphasis, size: 14, width: width, origin: CGPoint(x: inset.x, y: y), more: more, into: &plan.drawn)
      }
      plan.wordsBottom = y
      y += 16
      // The card's buttons as the step has them (`TourCardView.actions`): the quiet one at the left, the main one at the
      // right, or one main button across the row (the last card). One row whatever the step.
      let skipTour = HintCardAction(title: "Skip tour", id: "tour.card.skip", perform: actions.skip)
      let notNow = HintCardAction(title: "Not now", id: "tour.card.notNow", perform: actions.notNow)
      if model.result == nil, model.step == .finale, let offer = model.offerButton {
        let row = CGRect(x: inset.x, y: y, width: width, height: mainHeight)
        plan.quiet = (HintCardAction(title: "Start browsing", id: "tour.card.finish", perform: actions.finish), row)
        plan.main = (HintCardAction(title: offer, id: "tour.card.offer", perform: actions.openOffer), row, false)
        y += mainHeight
      } else if model.result == nil, model.step == .finale {
        // (Return and Esc too, while it's up: `HintSystem.finaleKeys`.)
        let row = CGRect(x: inset.x, y: y, width: width, height: wideHeight)
        plan.main = (HintCardAction(title: "Start browsing", id: "tour.card.finish", perform: actions.finish), row, true)
        y += wideHeight
      } else {
        let row = CGRect(x: inset.x, y: y, width: width, height: mainHeight)
        if model.result != nil {
          // The person moves on when they've read it: no timer (Return too: `HintSystem.watchResultKeys`).
          plan.quiet = (skipTour, row)
          plan.main = (HintCardAction(title: "Next", id: "tour.card.next", perform: actions.next), row, false)
        } else if model.needsSidebar {
          // The sidebar closed during a step in it: the way on is to open it again (Skip tour stays).
          plan.quiet = (skipTour, row)
          plan.main = (HintCardAction(title: "Open sidebar", id: "tour.card.openSidebar", perform: actions.openSidebar), row, false)
        } else if model.step == .dewAgentSetup, !model.needsAI, model.setup == .working {
          // Onboarding's setup still at work: the tour goes on without it if they like, and it waits in Dew Agent.
          plan.quiet = (skipTour, row)
          plan.main = (HintCardAction(title: "Show it later", id: "tour.card.later", perform: actions.setupLater), row, false)
        } else if model.step == .dewAgentSetup, !model.needsAI, model.setup == .ready {
          // The plan is in Dew Agent's chat beside it, with its own Open and Apply: the card goes on (Not now) or ends the tour.
          plan.quiet = (skipTour, row)
          plan.quietRight = (notNow, row)
        } else if model.step == .dewAgentSetup, !model.needsAI, model.setup == .readyElsewhere || model.setup == .editingElsewhere {
          // The setup's chat brought back to Dew Agent's panel: its plan, or where Dew Agent waits to hear what to change.
          plan.quiet = (skipTour, row)
          let title = model.setup == .editingElsewhere ? "Show chat" : "Show plan"
          plan.main = (HintCardAction(title: title, id: "tour.card.showPlan", perform: actions.setupShowPlan), row, false)
        } else if model.step == .dewAgentSetup, !model.needsAI, case .couldNot = model.setup {
          // It couldn't run: the card says why, and Next goes on.
          plan.quiet = (skipTour, row)
          plan.main = (HintCardAction(title: "Next", id: "tour.card.next", perform: actions.setupNext), row, false)
        } else if model.step == .dewAgentSetup {
          // Theirs to answer: no Show me, and no Skip tour (Not now is the way past it); with AI off, "Turn on AI" first.
          // (Onboarding's plan ready: the plan's own Open and Apply in the chat are the way on, Not now here.)
          plan.quiet = (notNow, row)
          if model.needsAI { plan.main = (HintCardAction(title: "Turn on AI", id: "tour.card.goAhead", perform: actions.goAhead), row, false) }
        } else if model.step == .askDew, model.needsAI {
          plan.quiet = (notNow, row)
          plan.main = (HintCardAction(title: "Turn on AI", id: "tour.card.showMe", perform: actions.showMe), row, false)
        } else {
          plan.quiet = (skipTour, row)
          // (The sidebar step and Quick-in-other-window fallback have nothing to demo: "Next". Show me's hop, away:
          // "Hop back", which comes back and goes on. Ask Dew with AI off: its Show me turns AI on first.)
          let main = model.demo ? HintCardAction(title: "Hop back", id: "tour.card.hopBack", perform: actions.showMe)
            : HintCardAction(title: model.needsAI ? "Turn on AI" : (model.step == .sidebar || model.usesNextButton) ? "Next" : "Show me",
                             id: "tour.card.showMe", perform: actions.showMe)
          plan.main = (main, row, false)
        }
        y += mainHeight
      }
    }
    plan.size = CGSize(width: ceil(width + 2 * m.padding + (side == .leading || side == .trailing ? tip : 0)),
                       height: ceil(y + m.padding + (side == .bottom ? tip : 0)))
    return plan
  }
}

private extension HintDrawn {
  func offset(x: CGFloat, y: CGFloat) -> HintDrawn {
    switch self {
    case .text(let text, let r): .text(text, r.offsetBy(dx: x, dy: y))
    case .key(let key, let r, let more): .key(key, r.offsetBy(dx: x, dy: y), more: more)
    case .icon(let name, let r, let ink, let size): .icon(name, r.offsetBy(dx: x, dy: y), ink: ink, size: size)
    case .capsule(let r, let c): .capsule(r.offsetBy(dx: x, dy: y), c)
    case .symbol(let name, let r, let c, let p, let w): .symbol(name, r.offsetBy(dx: x, dy: y), c, pointSize: p, weight: w)
    }
  }
}

/// What a card's buttons do (the presenter's: "Got it!", "Later", the tour's).
struct HintCardActions {
  var gotIt: () -> Void = {}
  var later: () -> Void = {}
  var skip: () -> Void = {}
  var showMe: () -> Void = {}
  var finish: () -> Void = {}
  var openOffer: () -> Void = {}
  var goAhead: () -> Void = {}
  var notNow: () -> Void = {}
  /// A step's result card: on to the next step (`HintSystem.tourNext`).
  var next: () -> Void = {}
  /// Sort with Dew while onboarding's setup still works: on, the setup waiting in Dew Agent (`HintSystem.tourSetupLater`).
  var setupLater: () -> Void = {}
  /// Sort with Dew when onboarding's setup couldn't run: on (`HintSystem.tourSetupNext`).
  var setupNext: () -> Void = {}
  /// Sort with Dew with the plan ready in a chat Dew Agent's panel isn't showing: that chat again (`tourSetupShowPlan`).
  var setupShowPlan: () -> Void = {}
  /// A step in the sidebar with the sidebar closed: opens it (`HintSystem.tourOpenSidebar`).
  var openSidebar: () -> Void = {}
  /// A hint's "Turn off tips" (its right-click, VoiceOver).
  var turnOffTips: (() -> Void)?
}

// MARK: - The glass key

/// A key of Lazy Search's glass (`HintGlassKey`): lit from above, embossed as the selected page row, its side showing
/// under it, clear (no tint). The same room round the glyph on all four sides, measured on what shows of it, and its face
/// centered on the line of words; the side is drawn under the face and takes no room.
@MainActor
enum HintGlassKey {
  /// How much of the key's side shows under its face.
  static let travel: CGFloat = 1.5

  private struct Metrics { var glyph: CGFloat; var shown: CGFloat; var room: CGFloat; var radius: CGFloat }

  private static func metrics(_ height: CGFloat) -> Metrics {
    let glyph = (height * 0.58).rounded()
    let shown = NSFont.systemFont(ofSize: glyph, weight: .semibold).capHeight  // text-size: a glass key keeps its size
    let room = ((height - shown) / 2 * 2).rounded() / 2
    return Metrics(glyph: glyph, shown: shown, room: room, radius: (height * 0.28).rounded())
  }

  private static func glyphSize(_ key: String, _ m: Metrics) -> CGSize {
    switch KeyGlyph.face(for: key) {
    case .symbol(let symbol):
      return symbolImage(symbol, pointSize: m.glyph, weight: .semibold)?.size ?? CGSize(width: m.shown, height: m.shown)
    case .text(let text):
      return (text as NSString).size(withAttributes: [.font: textFont(text, m)])
    }
  }

  static func roundedFont(_ size: CGFloat, weight: NSFont.Weight = .semibold) -> NSFont {
    let system = NSFont.systemFont(ofSize: size, weight: weight)  // text-size: a glass key's face keeps its size
    return system.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? system
  }

  /// A bracket ("[", "]") a point larger and bold, so it reads as heavy as the letters beside it.
  private static func isBracket(_ text: String) -> Bool { text == "[" || text == "]" }

  private static func textFont(_ text: String, _ m: Metrics) -> NSFont {
    isBracket(text) ? roundedFont(m.glyph + 1, weight: .bold) : roundedFont(m.glyph)
  }

  static func symbolImage(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
  }

  /// The key's face: as wide as its glyph and its room, never narrower than it is tall, nor than `minWidth` when given
  /// (design rule K16's 20 pt for a narrow key: the side panel's rows and headings).
  static func size(key: String, height: CGFloat, minWidth: CGFloat = 0) -> CGSize {
    let m = metrics(height)
    let glyph = glyphSize(key, m)
    return CGSize(width: ceil(max(glyph.width + m.room * 2, m.shown + m.room * 2, minWidth)), height: m.shown + m.room * 2)
  }

  /// The key as a picture for a layer (a tip's toast: `Keycap.place` lays it out): its face `layout`, the side and
  /// the emboss's shadow in its margin.
  static func drawn(_ key: String, height: CGFloat, minWidth: CGFloat = 0, more: Bool, appearance: NSAppearance, scale: CGFloat) -> Keycap.Drawn? {
    let face = size(key: key, height: height, minWidth: minWidth)
    let margin = Emboss.reach
    let canvas = CGSize(width: face.width + 2 * margin, height: face.height + 2 * margin)
    let pixelsW = Int((canvas.width * scale).rounded(.up)), pixelsH = Int((canvas.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(pixelsH))
    context.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    appearance.performAsCurrentDrawingAppearance {
      draw(key, in: CGRect(origin: CGPoint(x: margin, y: margin), size: face), more: more, dark: ColorMath.isDark(appearance), scale: scale)
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let image = context.makeImage() else { return nil }
    return Keycap.Drawn(image: image, layout: face, margin: margin)
  }

  /// Draws the key with its face in `face`, in the current (flipped) context.
  static func draw(_ key: String, in face: CGRect, more: Bool, dark: Bool, scale: CGFloat) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let m = metrics(face.height)
    let radius = m.radius
    // The side, under the face.
    context.saveGState()
    context.addPath(Shapes.continuousAsSwiftUI(face.offsetBy(dx: 0, dy: travel).insetBy(dx: -0.5, dy: -0.5), radius: radius + 0.5))
    context.setFillColor(NSColor.black.withAlphaComponent(dark ? 0.24 : 0.10).cgColor)
    context.fillPath()
    context.restoreGState()
    // The rows' emboss: its shadow outside the face, its light inside the top and the right side.
    if let shadow = Emboss.shadowImage(size: face.size, cornerRadius: radius, dark: dark, scale: scale) {
      let reach = Emboss.reach
      HintArt.drawUpright(shadow, in: face.insetBy(dx: -reach, dy: -reach))
    }
    let outline = Shapes.continuousAsSwiftUI(face, radius: radius)
    context.saveGState()
    context.addPath(outline)
    context.clip()
    let top = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.95), bottom = NSColor.white.withAlphaComponent(dark ? 0.10 : 0.62)
    if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top.cgColor, bottom.cgColor] as CFArray,
                                 locations: [0, 1]) {
      context.drawLinearGradient(gradient, start: CGPoint(x: face.midX, y: face.minY), end: CGPoint(x: face.midX, y: face.maxY), options: [])
    }
    context.restoreGState()
    let line: CGFloat = more ? 1 : 0.5
    context.addPath(Shapes.continuousAsSwiftUI(face.insetBy(dx: line / 2, dy: line / 2), radius: radius - line / 2))
    context.setStrokeColor(NSColor.labelColor.opacity(more ? 0.4 : dark ? 0.16 : 0.10).cgColor)
    context.setLineWidth(line)
    context.strokePath()
    if let light = Emboss.lightImage(size: face.size, cornerRadius: radius, dark: dark, scale: scale) {
      HintArt.drawUpright(light, in: face)
    }
    // The glyph, its box the face's middle, the cap height tall.
    let ink = NSColor.labelColor.opacity(more ? 1 : 0.85)
    let box = face.insetBy(dx: m.room, dy: m.room)
    switch KeyGlyph.face(for: key) {
    case .symbol(let symbol):
      HintArt.drawSymbol(symbol, pointSize: m.glyph, weight: .semibold, color: ink, centeredOn: CGPoint(x: face.midX, y: box.midY),
                         appearance: NSAppearance(named: dark ? .darkAqua : .aqua)!, scale: scale)
    case .text(let text):
      let font = textFont(text, m)
      let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
      let size = string.size()
      let lineHeight = font.ascender - font.descender
      // (A bracket sits 1 pt up: `.baselineOffset(1)`.)
      string.draw(at: CGPoint(x: face.midX - size.width / 2, y: box.midY - lineHeight / 2 - (isBracket(text) ? 1 : 0)))
    }
  }
}

// MARK: - Drawing helpers

@MainActor
enum HintArt {
  /// A picture with row 0 at its top, upright in the current flipped context.
  static func drawUpright(_ image: CGImage, in rect: CGRect) {
    NSImage(cgImage: image, size: rect.size).draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
  }

  /// `name` in `color` as `SymbolImages` draws it (AppKit's bitmap at its own size), centered on `center` on whole pixels,
  /// upright in the current flipped context; `turned`: a quarter turn clockwise (the ⋯ upright), a turn of whole pixels.
  /// Not a symbol tinted and then drawn again at a fraction of a pixel, which resampled it soft.
  static func drawSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, centeredOn center: CGPoint,
                         turned: Bool = false, appearance: NSAppearance, scale: CGFloat) {
    guard let symbol = SymbolImages.image(name, pointSize: pointSize, weight: weight, color: color, appearance: appearance, scale: scale),
          let image = turned ? quarterTurn(symbol.image) : symbol.image else { return }
    let shown = turned ? CGSize(width: symbol.size.height, height: symbol.size.width) : symbol.size
    drawUpright(image, in: Pixel.centered(shown, on: center, scale: scale))
  }

  /// `image` turned a quarter clockwise, pixel for pixel.
  private static func quarterTurn(_ image: CGImage) -> CGImage? {
    let w = image.width, h = image.height
    guard let context = CGContext(data: nil, width: h, height: w, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(w))
    context.rotate(by: -.pi / 2)
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return context.makeImage()
  }

  /// The shadow of `path` (top-down points in a canvas of `canvas` size) at `alpha`, moved by `offset` (to the nearest
  /// pixel, as a layer lands on whole pixels), blurred as a Gaussian of `sigma` (SwiftUI's radius as its sigma, as the
  /// app's other shadows), and only outside `path`: premultiplied black, row 0 at the top.
  nonisolated static func outsideShadow(_ path: CGPath, canvas: CGSize, alpha: CGFloat, offset: CGSize, sigma: CGFloat, scale: CGFloat) -> CGImage? {
    let pixelsW = Int((canvas.width * scale).rounded(.up)), pixelsH = Int((canvas.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0 else { return nil }
    let count = pixelsW * pixelsH
    func coverage(_ path: CGPath, alpha: CGFloat, dx: CGFloat, dy: CGFloat) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.translateBy(x: 0, y: CGFloat(pixelsH))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: dx, y: dy)
        context.setAlpha(alpha)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return true
      }
      return drawn ? mask.map { Float($0) / 255 } : nil
    }
    let dx = (offset.width * scale).rounded() / scale, dy = (offset.height * scale).rounded() / scale
    guard var plane = coverage(path, alpha: alpha, dx: dx, dy: dy), let inside = coverage(path, alpha: 1, dx: 0, dy: 0) else { return nil }
    Emboss.gaussianBlur(&plane, width: pixelsW, height: pixelsH, sigma: Float(sigma * scale))
    var rgba = [UInt8](repeating: 0, count: count * 4)
    for i in 0..<count { rgba[i * 4 + 3] = UInt8(max(0, min(255, (plane[i] * (1 - inside[i]) * 255).rounded()))) }
    return rgba.withUnsafeMutableBytes { bytes in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      return context.makeImage()
    }
  }

  private struct SurfaceKey: Hashable {
    var width: CGFloat
    var height: CGFloat
    var shape: String
    var dark: Bool
    var fill: [CGFloat]
    var hairline: [CGFloat]
    var scale: CGFloat
    var darkRim: [CGFloat]
    var outline: [CGFloat]
  }
  private static var surfaces: [SurfaceKey: CGImage] = [:]
  /// How far past the card its surface's picture reaches (the emboss's shadow).
  static let surfaceReach: CGFloat = 8

  /// The card's surface (`HintCardSurface` with `HintEmboss`): the fill in the card's shape, the quiet shadow outside it
  /// (down and a little right), an optional light-mode solid hairline (`lightHairline`), and the thin light just inside
  /// its top edge and right side, the tip left unlit. Drawn `surfaceReach` past the card all round.
  /// A needs-you card (`HintCardSurface(outline:darkOutline:)`): `darkRim` its dark hairline as design rule G7's card
  /// outline (1 pt primary 5 %: 2 pt cut to the shape) instead of the tips' 16 % 1.5 pt, and `lightOutline` that outline
  /// in light glass (2 pt cut to the shape, over the light).
  static func surface(size: CGSize, shape: HintCardShape, fill: CGColor, dark: Bool, scale: CGFloat,
                      lightHairline: CGColor? = nil, darkRim: (opacity: CGFloat, width: CGFloat) = (0.16, 1.5),
                      lightOutline: CGColor? = nil) -> CGImage? {
    let key = SurfaceKey(width: size.width, height: size.height, shape: "\(shape)", dark: dark,
                         fill: fill.components ?? [], hairline: lightHairline?.components ?? [], scale: scale,
                         darkRim: [darkRim.opacity, darkRim.width], outline: lightOutline?.components ?? [])
    if let cached = surfaces[key] { return cached }
    let reach = surfaceReach
    let canvas = CGSize(width: size.width + 2 * reach, height: size.height + 2 * reach)
    let card = CGRect(origin: CGPoint(x: reach, y: reach), size: size)
    let outline = shape.path(in: card)
    let pixelsW = Int((canvas.width * scale).rounded(.up)), pixelsH = Int((canvas.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // The emboss's shadow (drawn before the flip: its rows run top-down already).
    if let shadow = outsideShadow(outline, canvas: canvas, alpha: dark ? 0.45 : 0.115, offset: CGSize(width: 0.75, height: 1.25),
                                  sigma: 1.5, scale: scale) {
      context.draw(shadow, in: CGRect(x: 0, y: 0, width: pixelsW, height: pixelsH))
    }
    context.translateBy(x: 0, y: CGFloat(pixelsH))
    context.scaleBy(x: scale, y: -scale)
    context.addPath(outline)
    context.setFillColor(fill)
    context.fillPath()
    if dark {
      // A crisp hairline round the whole outline, tip included (`HintEmboss`'s dark overlay: 1.5 pt white at 16 % cut to
      // the shape, so 0.75 pt shows inside), so a dark card and its tip stand clear of a dark sidebar.
      context.saveGState()
      context.addPath(outline)
      context.clip()
      context.addPath(outline)
      context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: darkRim.opacity))
      context.setLineWidth(darkRim.width)
      context.strokePath()
      context.restoreGState()
    } else if let lightHairline {
      // 0.5 pt inner hairline in light solid fallback (inner half of a 1 pt stroke clipped to the outline).
      context.saveGState()
      context.addPath(outline)
      context.clip()
      context.addPath(outline)
      context.setStrokeColor(lightHairline)
      context.setLineWidth(1)
      context.strokePath()
      context.restoreGState()
    }
    // The light: a line twice its width on the outline, cut to its inner half, over the top and the right side only
    // (what's above the diagonal from the top left to the bottom right), the tip's part left out.
    let light = CGMutablePath()
    light.move(to: CGPoint(x: card.minX - 20, y: card.minY - 20))
    light.addLine(to: CGPoint(x: card.maxX + 20, y: card.minY - 20))
    light.addLine(to: CGPoint(x: card.maxX + 20, y: card.maxY + 20))
    light.addLine(to: CGPoint(x: card.maxX, y: card.maxY))
    light.addLine(to: CGPoint(x: card.minX, y: card.minY))
    light.closeSubpath()
    var region: CGPath = light
    if let tip = tipRect(shape, size: size) { region = light.subtracting(CGPath(rect: tip.offsetBy(dx: reach, dy: reach), transform: nil)) }
    context.saveGState()
    context.addPath(outline)
    context.clip()
    context.addPath(region)
    context.clip()
    context.addPath(outline)
    context.setLineWidth(1.5)
    context.replacePathWithStrokedPath()
    context.clip()
    let stops = Emboss.lightStops(for: size, peak: dark ? 0.28 : 0.55)
    if let gradient = CGGradient(colorsSpace: space, colors: stops.map { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: CGFloat($0.opacity)) } as CFArray,
                                 locations: stops.map { $0.location }) {
      context.drawLinearGradient(gradient, start: card.origin, end: CGPoint(x: card.maxX, y: card.maxY), options: [])
    }
    context.restoreGState()
    if !dark, let lightOutline {
      // Design rule G7's outline over the glass, 2 pt cut to the shape (1 pt shows inside), as the card's last layer.
      context.saveGState()
      context.addPath(outline)
      context.clip()
      context.addPath(outline)
      context.setStrokeColor(lightOutline)
      context.setLineWidth(2)
      context.strokePath()
      context.restoreGState()
    }
    guard let image = context.makeImage() else { return nil }
    if surfaces.count >= 16 { surfaces.removeAll() }
    surfaces[key] = image
    return image
  }

  /// The tip's part of the card, and a hair of the edge it stands on: left without the light (`HintEmboss.tipRect`).
  private static func tipRect(_ shape: HintCardShape, size: CGSize) -> CGRect? {
    guard let side = shape.side, let tip = shape.tip else { return nil }
    let m = HintCardMetrics.self
    let along = side == .top || side == .bottom ? size.width : size.height
    let span: ClosedRange<CGFloat>
    switch tip {
    case .centered(let c): span = (c - m.tipHalfWidth - 1)...(c + m.tipHalfWidth + 1)
    case .corner(let atEnd): span = atEnd ? (along - m.tailLength - 1)...(along + 1) : -1...(m.tailLength + 1)
    }
    let depth = m.tipLength + 1.5
    switch side {
    case .top: return CGRect(x: span.lowerBound, y: -1, width: span.upperBound - span.lowerBound, height: depth + 1)
    case .bottom: return CGRect(x: span.lowerBound, y: size.height - depth, width: span.upperBound - span.lowerBound, height: depth + 1)
    case .leading: return CGRect(x: -1, y: span.lowerBound, width: depth + 1, height: span.upperBound - span.lowerBound)
    case .trailing: return CGRect(x: size.width - depth, y: span.lowerBound, width: depth + 1, height: span.upperBound - span.lowerBound)
    }
  }

  private struct ShadowKey: Hashable { var width: CGFloat; var height: CGFloat; var shape: String; var dark: Bool; var soft: Bool; var scale: CGFloat }
  private static var shadows: [ShadowKey: CGImage] = [:]

  /// The card's shadow in the window (`HintCardShadow`), outside its outline only: one soft shadow falling down and a
  /// little right; the tour card's in a dark window closer and fainter. `reach` past the card all round.
  static func cardShadow(size: CGSize, shape: HintCardShape, dark: Bool, soft: Bool, scale: CGFloat) -> CGImage? {
    let key = ShadowKey(width: size.width, height: size.height, shape: "\(shape)", dark: dark, soft: soft, scale: scale)
    if let cached = shadows[key] { return cached }
    let reach = HintCardShadowMetrics.reach
    let canvas = CGSize(width: size.width + 2 * reach, height: size.height + 2 * reach)
    let outline = shape.path(in: CGRect(origin: CGPoint(x: reach, y: reach), size: size))
    let image = outsideShadow(outline, canvas: canvas, alpha: soft ? 0.16 : dark ? 0.3 : 0.14,
                              offset: soft ? CGSize(width: 1, height: 3) : CGSize(width: 2, height: 7), sigma: soft ? 10 : 16, scale: scale)
    if let image {
      if shadows.count >= 16 { shadows.removeAll() }
      shadows[key] = image
    }
    return image
  }

  private static var sideTipShadows: [ShadowKey: CGImage] = [:]
  /// Side tip shadows being drawn off the main thread (`preDrawSideTipShadows`).
  private static var sideTipShadowsDrawing: Set<ShadowKey> = []
  /// The looks drawn ahead (`preDrawSideTipShadows`): kept when the cache is cleared, which only tips held lower by
  /// the room's bottom (each its own tip height) fill.
  private static var sideTipShadowsAhead: Set<ShadowKey> = []

  /// A Lazy Search side tip's shadow (`LazySearchSideTip`), outside its outline only: soft and falling straight down,
  /// `reach` past the card all round. Drawn once for each size, shape and scale: the blur is the costly part of the tip,
  /// and a tip comes and goes as the person types.
  static func sideTipShadow(size: CGSize, shape: HintCardShape, scale: CGFloat) -> CGImage? {
    let key = sideTipShadowKey(size: size, shape: shape, scale: scale)
    if let cached = sideTipShadows[key] { return cached }
    let image = drawSideTipShadow(sideTipOutline(size: size, shape: shape), size: size, scale: scale)
    if let image { keepSideTipShadow(image, for: key) }
    return image
  }

  /// Draws the side tip's shadow for each of `looks` off the main thread, kept for the tip's first card: its blur was
  /// most of that card's time. A look already drawn, or being drawn, is skipped; a card wanting one still being drawn
  /// draws it itself.
  static func preDrawSideTipShadows(_ looks: [(size: CGSize, shape: HintCardShape)], scale: CGFloat) {
    for look in looks {
      let key = sideTipShadowKey(size: look.size, shape: look.shape, scale: scale)
      sideTipShadowsAhead.insert(key)
      guard sideTipShadows[key] == nil, !sideTipShadowsDrawing.contains(key) else { continue }
      sideTipShadowsDrawing.insert(key)
      let outline = sideTipOutline(size: look.size, shape: look.shape)
      let size = look.size
      DispatchQueue.global(qos: .utility).async {
        let image = drawSideTipShadow(outline, size: size, scale: scale)
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            sideTipShadowsDrawing.remove(key)
            if let image, sideTipShadows[key] == nil { keepSideTipShadow(image, for: key) }
          }
        }
      }
    }
  }

  private static func sideTipShadowKey(size: CGSize, shape: HintCardShape, scale: CGFloat) -> ShadowKey {
    ShadowKey(width: size.width, height: size.height, shape: "\(shape)", dark: false, soft: false, scale: scale)
  }

  private static func sideTipOutline(size: CGSize, shape: HintCardShape) -> CGPath {
    let reach = HintCardShadowMetrics.reach
    return shape.path(in: CGRect(origin: CGPoint(x: reach, y: reach), size: size))
  }

  /// Any thread: `outline` is the card's outline `reach` in.
  private nonisolated static func drawSideTipShadow(_ outline: CGPath, size: CGSize, scale: CGFloat) -> CGImage? {
    let reach = HintCardShadowMetrics.reach
    let canvas = CGSize(width: size.width + 2 * reach, height: size.height + 2 * reach)
    return outsideShadow(outline, canvas: canvas, alpha: 0.18, offset: CGSize(width: 0, height: 6), sigma: 14, scale: scale)
  }

  private static func keepSideTipShadow(_ image: CGImage, for key: ShadowKey) {
    if sideTipShadows.count >= 16 { sideTipShadows = sideTipShadows.filter { sideTipShadowsAhead.contains($0.key) } }
    sideTipShadows[key] = image
  }
}

enum HintCardShadowMetrics {
  /// How far the shadow reaches past the card (past the blur's tail: radius 18, 7 down).
  static let reach: CGFloat = 48
}

/// Non-hit-testing flipped host for decorative card layers (contrast veil, embossed surface, contrast edge, outside shadow).
@MainActor
final class HintLayerView: NSView {
  override var isFlipped: Bool { true }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
}

/// Foreground content host so `HintCardView` fades words and controls in over an already-whole glass surface on entrance.
@MainActor
private final class HintForegroundView: NSView {
  override var isFlipped: Bool { true }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func isAccessibilityElement() -> Bool { false }
}

// MARK: - The card

/// A Tips card: its glass surface, its words and its buttons, at its own size, and its entrance and exit
/// (`HintStageEffect`): it starts 4 % larger at its tip's point and settles to size as its words come in over the
/// already-whole glass; leaving, it fades a touch smaller; mastered, the ✓ takes the buttons' place, then the card
/// shrinks back to its control. With Reduce Motion or animations off, nothing moves: fades only.
@MainActor
final class HintCardView: NSView {
  let content: HintPresenter.Content
  let side: HintCardSide?
  let tip: HintCardTip?
  private let palette: Palette
  private let actions: HintCardActions
  private let glassClip = HintLayerView()
  private let glassMask = CAShapeLayer()
  private let glass = MaxGlassView()
  private let veilView = HintLayerView()
  private let veil = CAShapeLayer()
  private let surfaceView = HintLayerView()
  private let surface = StillLayer()
  private let edgeView = HintLayerView()
  private let edge = CAShapeLayer()
  private let edgeClip = CAShapeLayer()
  private let foreground = HintForegroundView()
  private let words = HintWordsView()
  private var quiet: HintQuietButton?
  private var quietRight: HintQuietButton?
  private var main: HintMainButton?
  private let check = CALayer()
  /// A hint's strip (its icon, title, ✓ and words).
  private var strip: HintStripView?
  private var plan = HintCardPlan()
  /// The Text size it was laid out at: at another, the presenter makes the card again (`HintPresenter.card(for:)`).
  let textScale = DewType.scale
  private(set) var stage: HintStage = .hidden
  private var increaseContrast = false
  private var reduceTransparency = false
  private var displayFlags: StateObservation?
  /// Where the card is tied to its control, in its unit square.
  var home = CGPoint(x: 0.5, y: 0.5)

  override var isFlipped: Bool { true }

  private var usesGlass: Bool {
    palette.glassFrame && !reduceTransparency && !MaxGlass.drawsFlat
  }

  init(content: HintPresenter.Content, side: HintCardSide?, tip: HintCardTip?, palette: Palette, actions: HintCardActions) {
    self.content = content
    self.side = side
    self.tip = tip
    self.palette = palette
    self.actions = actions
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    let still: [String: CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
                                     "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    for shapeLayer in [glassMask, veil, edge, edgeClip] { shapeLayer.actions = still }
    glass.outline = .rect(radius: 0, continuous: false)
    glassClip.layer?.mask = glassMask
    glassClip.addSubview(glass)
    veil.fillColor = nil
    veilView.layer?.addSublayer(veil)
    surfaceView.layer?.addSublayer(surface)
    edge.fillColor = nil
    edge.mask = edgeClip
    edgeView.layer?.addSublayer(edge)
    for view in [glassClip, veilView, surfaceView, edgeView, foreground] as [NSView] { addSubview(view) }
    foreground.addSubview(words)
    check.isHidden = true
    plan = HintCardPlanner.plan(content, palette: palette, side: side, celebrating: false, actions: actions)
    words.drawn = plan.drawn
    if let (action, row) = plan.quiet {
      let button = HintQuietButton(action: action)
      button.frame = CGRect(x: row.minX - 8, y: row.minY, width: button.fittingWidth, height: row.height)
      foreground.addSubview(button)
      quiet = button
    }
    if let (action, row) = plan.quietRight {
      let button = HintQuietButton(action: action)
      button.frame = CGRect(x: row.maxX - button.fittingWidth + 8, y: row.minY, width: button.fittingWidth, height: row.height)
      foreground.addSubview(button)
      quietRight = button
    }
    if let (action, row, wide) = plan.main {
      let button = HintMainButton(action: action, wide: wide)
      let w = wide ? row.width : button.fittingWidth
      button.frame = CGRect(x: row.maxX - w, y: row.minY, width: w, height: row.height)
      foreground.addSubview(button)
      main = button
    }
    foreground.layer?.addSublayer(check)
    if let frame = plan.strip, case .hint(let model) = content {
      let view = HintStripView(model: model, palette: palette, gotIt: actions.gotIt, turnOffTips: actions.turnOffTips)
      view.frame = frame
      foreground.addSubview(view)
      strip = view
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    if case .hint = content {
      setAccessibilityLabel("Tip")
      setAccessibilityIdentifier("hint.card")
      setAccessibilityCustomActions(strip?.accessibilityTurnOff ?? [])
    } else {
      setAccessibilityLabel("Walkthrough")
      setAccessibilityIdentifier("tour.card")
    }
    // (A hint's title is the strip's own label.)
    words.title = strip == nil ? content.title : ""
    words.titleFrame = plan.title
    words.dots = plan.dots.map { ($0, content.stepText) }
    words.result = plan.result
    words.resultText = content.resultText
    if plan.result != nil { ViewAnchors.tag(words.resultView, "tour.card.result") }
    let flags = MaxGlassDisplay.shared
    increaseContrast = flags.increaseContrast
    reduceTransparency = flags.reduceTransparency
    displayFlags = StateObservation(value: { [flags.increaseContrast, flags.reduceTransparency] }, changed: { [weak self] _ in
      guard let self else { return }
      self.increaseContrast = flags.increaseContrast
      self.reduceTransparency = flags.reduceTransparency
      self.restyle()
    })
    restyle()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The card's size, its tip included.
  var size: CGSize { plan.size }

  /// Measures `content` as it would be drawn (`HintPresenter.bodySize`), without a tip.
  static func measure(_ content: HintPresenter.Content, palette: Palette) -> CGSize {
    HintCardPlanner.plan(content, palette: palette, side: nil, celebrating: false, actions: HintCardActions()).size
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    restyle()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { restyle() }
  }

  /// The card's colors follow its window's light or dark (the panel's appearance).
  func restyle() {
    HintEmphasisInk.increasedContrast = increaseContrast
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let reach = HintArt.surfaceReach
    let shape = HintCardShape(side: side, tip: tip)
    let cardRect = CGRect(origin: .zero, size: plan.size)
    let outlinePath = shape.path(in: cardRect)
    let liveGlass = usesGlass
    let alpha: Double = liveGlass
      ? (palette.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark))
      : 1.0
    let fill = palette.background.opacity(alpha).cgColor(in: appearance)
    let lightHairline: CGColor? = (!liveGlass && !dark) ? NSColor.labelColor.opacity(0.3).cgColor(in: appearance) : nil
    let contrastLook = liveGlass && MaxGlassRimView.drawsNow
      ? MaxGlassContrastLook.make(increase: increaseContrast, dark: dark, reduceTransparency: reduceTransparency)
      : nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    glassClip.isHidden = !liveGlass
    if liveGlass {
      glassClip.frame = cardRect
      glassMask.frame = cardRect
      glassMask.path = outlinePath
      glass.frame = cardRect
      glass.dark = dark
    }
    veilView.frame = cardRect
    veil.frame = cardRect
    veil.path = outlinePath
    veil.fillColor = contrastLook?.veil
    veil.isHidden = contrastLook?.veil == nil
    surfaceView.frame = cardRect
    if let image = HintArt.surface(size: plan.size, shape: shape, fill: fill, dark: dark, scale: scale, lightHairline: lightHairline) {
      surface.contents = image
      surface.contentsScale = scale
    }
    surface.frame = CGRect(x: -reach, y: -reach, width: plan.size.width + 2 * reach, height: plan.size.height + 2 * reach)
    edgeView.frame = cardRect
    edge.frame = cardRect
    edgeClip.frame = cardRect
    edge.path = outlinePath
    edgeClip.path = outlinePath
    edge.isHidden = contrastLook == nil
    if let contrastLook {
      edge.strokeColor = contrastLook.edge
      edge.lineWidth = contrastLook.edgeWidth * 2
    }
    CATransaction.commit()
    foreground.frame = cardRect
    words.frame = cardRect
    words.needsDisplay = true
    quiet?.restyle(palette: palette)
    quietRight?.restyle(palette: palette)
    main?.restyle(palette: palette, color: content.color(palette))
    strip?.restyle()
  }

  override func layout() {
    super.layout()
    let cardRect = CGRect(origin: .zero, size: plan.size)
    foreground.frame = cardRect
    words.frame = cardRect
  }

  /// A click anywhere on the card lands on it: only its buttons act.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // MARK: Stage

  /// The card's entrance or exit to `stage`, on `animation` (`HintStageEffect.animation(to:)`; nil: at once). Under
  /// live glass, glass and tint appear whole on frame 0 while only the foreground words and controls fade in over
  /// `HintStageMotion.appearTime` (0.14 s), so sharp page text never bleeds through a fading glass layer; exits fade
  /// and shrink the whole card together.
  func setStage(_ next: HintStage, animated: Bool) {
    let before = stage
    stage = next
    guard let layer, let fgLayer = foreground.layer else { return }
    let moves = animated && AnimationPolicy.app.enabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var scale: CGFloat = 1
    if moves || !animated {
      switch next {
      case .hidden: scale = AnimationPolicy.app.enabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? HintCardMetrics.settleScale : 1
      case .leaving: scale = moves ? 0.97 : 1
      case .home: scale = moves ? 0.2 : 1
      case .shown, .mastered: scale = 1
      }
    }
    let gone = next == .leaving || next == .home
    let opacity: CGFloat = next == .hidden || gone ? 0 : 1
    let curve = animated ? HintStageMotion.animation(to: next) : nil
    let entering = next == .shown && before == .hidden
    let appearFade: Animation? = animated ? AnimationPolicy.app(.easeOut(duration: HintStageMotion.appearTime)) : nil
    if next == .hidden {
      LayerMotion.set(layer, "opacity", to: 0, animation: nil, gated: false)
      LayerMotion.set(fgLayer, "opacity", to: usesGlass ? 0 : 1, animation: nil, gated: false)
    } else if entering && usesGlass {
      // Live glass + tint appear whole on frame 0; only foreground words and controls fade in over 0.14 s.
      LayerMotion.set(layer, "opacity", to: 1, animation: nil, gated: false)
      // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
      LayerMotion.set(fgLayer, "opacity", to: 1, animation: appearFade, gated: false)
    } else {
      LayerMotion.set(fgLayer, "opacity", to: 1, animation: nil, gated: false)
      let fade: Animation? = animated ? (entering ? appearFade : curve) : nil
      // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
      LayerMotion.set(layer, "opacity", to: opacity, animation: fade, gated: false)
    }
    let about = next == .leaving ? CGPoint(x: 0.5, y: 0.5) : home
    // motion: the tip cards' timing is hand-tuned (card, then circle, then arrow), and paced by the tour's own waits
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: Self.scale(scale, about: about, of: self)), animation: curve, gated: false)
    if next == .mastered, before != .mastered { celebrate(animated: animated) }
  }

  /// A scale of `view`'s layer by `s` about `unit` (in its unit square, from its top left), whatever its anchor and its
  /// layer's orientation.
  static func scale(_ s: CGFloat, about unit: CGPoint, of view: NSView) -> CATransform3D {
    guard let layer = view.layer, s != 1 else { return CATransform3DIdentity }
    let size = view.bounds.size
    // The point from the layer's anchor, in the layer's own coordinates (top-down when its contents are flipped).
    let flipped = layer.contentsAreFlipped()
    let px = unit.x * size.width, py = (flipped ? unit.y : 1 - unit.y) * size.height
    let dx = px - layer.anchorPoint.x * size.width, dy = py - layer.anchorPoint.y * size.height
    var t = CATransform3DMakeTranslation(dx, dy, 0)
    t = CATransform3DScale(t, s, s, 1)
    return CATransform3DTranslate(t, -dx, -dy, 0)
  }

  // MARK: From one tour step to the next

  /// The tour has moved on and the card is about to go to the next step's place, or is on its way (`HintPresenter`'s
  /// `holding` and `gliding`): its buttons fade and take no press meanwhile (`TourCardView(moving:)`).
  private(set) var moving = false

  func setMoving(_ now: Bool, animated: Bool) {
    guard now != moving else { return }
    moving = now
    for button in [quiet, quietRight, main] as [NSView?] {
      guard let button, let layer = button.layer else { continue }
      // motion: the buttons fade while the card waits for the window to settle before it moves to the next step
      LayerMotion.set(layer, "opacity", to: now ? 0.35 : 1, animation: animated ? .easeOut(duration: 0.15) : nil, gated: false)
    }
    quiet?.enabled = !now
    quietRight?.enabled = !now
    main?.enabled = !now
  }

  /// The words before (`old`'s: its title, and its instructions or its result) fade out within this card's words as
  /// these fade in, in the one glass, which has this card's size already (`TourCardView`'s `wordsSerial` crossfade: what
  /// shows lies over the words laid out at their own size, clipped to them). The buttons' row is this card's at once.
  func takeWords(from old: HintCardView) {
    guard case .tour = content, case .tour = old.content else { return }
    let previous = old.words
    previous.removeFromSuperview()
    // (Its drawing stays as it fades; its result's frame for the E2E is this card's now.)
    previous.result = nil
    previous.dots = nil
    previous.title = ""
    let clip = HintWordsClip(frame: CGRect(x: 0, y: 0, width: plan.size.width, height: plan.wordsBottom))
    clip.addSubview(previous)
    foreground.addSubview(clip, positioned: .above, relativeTo: words)
    // The step's words crossfade (`HintPresenter.wordsAnimation`, a raw `withAnimation`: animations off too).
    let fade = Animation.easeInOut(duration: 0.25)
    if let layer = words.layer {
      LayerMotion.set(layer, "opacity", to: 0, animation: nil, gated: false)
      // motion: the tour card's words crossfade in its one glass (the step done, the next step)
      LayerMotion.set(layer, "opacity", to: 1, animation: fade, gated: false)
    }
    if let layer = previous.layer {
      // motion: the same
      LayerMotion.set(layer, "opacity", to: 0, animation: fade, gated: false)
    }
    Task { @MainActor [weak clip] in
      try? await Task.sleep(for: .milliseconds(Int(max(0.25, Motion.duration(0.25)) * 1000) + 50))
      clip?.removeFromSuperview()
    }
  }

  /// Just done: the ✓ stands where "Got it!" was, and the buttons go (a spring, or a fade with Reduce Motion).
  private func celebrate(animated: Bool) {
    // The strip: its ✓'s circle fills with the card's color (`HintA2StripBody(mastered: celebrating)`).
    if let strip {
      strip.check.setMastered(true, animated: animated)
      return
    }
    guard case .hint = content, let row = plan.main?.1 else { return }
    let disc = CGRect(x: row.maxX - 26, y: row.midY - 13, width: 26, height: 26)
    let ink = HintInk.onCard(palette, increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    check.frame = disc
    check.cornerRadius = 13
    check.backgroundColor = ink.mainFill.cgColor(in: appearance)
    if let symbol = SymbolImages.image("checkmark", pointSize: 12, weight: .heavy, color: ink.mainLabel, appearance: appearance, scale: scale) {
      // AppKit's bitmap at its own size, centered in the disc on whole pixels (y up here).
      let at = CGPoint(x: Pixel.round((disc.width - symbol.size.width) / 2, scale: scale), y: Pixel.round((disc.height - symbol.size.height) / 2, scale: scale))
      check.contents = Raster.draw(size: disc.size, scale: scale, appearance: appearance) {
        NSGraphicsContext.current?.cgContext.draw(symbol.image, in: CGRect(origin: at, size: symbol.size))
      }
      check.contentsScale = scale
      check.contentsGravity = .center
    }
    check.isHidden = false
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    // The ✓'s spring (`HintCardView`'s `.animation(... value: celebrating)`), through the policy.
    let spring = animated ? AnimationPolicy.app(reduce ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.62)) : nil
    check.opacity = 0
    if !reduce {
      check.transform = CATransform3DMakeScale(0.4, 0.4, 1)
      LayerMotion.replace(check, "transform", to: NSValue(caTransform3D: CATransform3DIdentity), animation: spring, gated: false)
    }
    LayerMotion.set(check, "opacity", to: 1, animation: spring, gated: false)
    for button in [quiet, quietRight, main] as [NSView?] {
      guard let button, let layer = button.layer else { continue }
      LayerMotion.set(layer, "opacity", to: 0, animation: spring, gated: false)
      button.isHidden = spring == nil
    }
  }

  // Pointer action: tip-menu
  override func menu(for event: NSEvent) -> NSMenu? { strip?.turnOffMenu() }

  // Pointer action: none — a Control-click on a hint card opens its menu, as a right-click; other presses go on
  override func mouseDown(with event: NSEvent) {
    if let strip, strip.popUpTurnOffMenu(event, in: self) { return }
    super.mouseDown(with: event)
  }
}

/// The stage's animations (`HintStageEffect.animation(to:)`): the settle in, the fade out, the shrink home.
@MainActor
enum HintStageMotion {
  /// How long the card takes to settle (about a quarter of a second, the words in before that).
  static let settleTime = 0.26
  /// What comes in over the card at its entrance (`HintAppears.time`).
  static let appearTime = 0.14

  static func animation(to stage: HintStage) -> Animation {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    switch stage {
    case .shown:
      if reduceMotion || HintLook.entrance == .fade { return .easeOut(duration: 0.22) }
      return HintLook.entrance == .rise ? .spring(response: 0.45, dampingFraction: 0.86) : .timingCurve(0.2, 0.8, 0.2, 1, duration: settleTime)
    case .home: return reduceMotion ? .easeOut(duration: 0.2) : .easeIn(duration: 0.3)
    case .hidden, .leaving, .mastered: return .easeOut(duration: 0.16)
    }
  }
}

/// The words a tour card had before, fading out within the new words' frame (`HintCardView.takeWords`): it clips them,
/// and takes no clicks.
@MainActor
private final class HintWordsClip: NSView {
  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
}

/// The card's title, words, dots and result, drawn in one pass (they take no clicks).
@MainActor
private final class HintWordsView: NSView {
  var drawn: [HintDrawn] = [] { didSet { needsDisplay = true } }
  var title = ""
  var titleFrame: CGRect = .zero
  var dots: (CGRect, String)?
  var result: CGRect? { didSet { resultView.frame = result ?? .zero; resultView.isHidden = result == nil } }
  /// The step's result line, as a frame of its own (`tour.card.result`).
  let resultView = NSView()
  /// Its words (the step's result), for VoiceOver.
  var resultText = ""

  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .onSetNeedsDisplay
    resultView.isHidden = true
    addSubview(resultView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    let dark = ColorMath.isDark(effectiveAppearance)
    let scale = window?.backingScaleFactor ?? 2
    for item in drawn {
      switch item {
      case .text(let text, let rect):
        // (A hair wider and taller than measured, so no line wraps or drops where it was measured to fit.)
        text.draw(with: CGRect(x: rect.minX, y: rect.minY, width: rect.width + 1, height: rect.height + 4),
                  options: [.usesLineFragmentOrigin, .usesFontLeading])
      case .key(let key, let rect, let more):
        HintGlassKey.draw(key, in: rect, more: more, dark: dark, scale: scale)
      case .icon(let name, let rect, let ink, let size):
        // The control's own icon, as its button lights on hover: the ⋯ upright and bold, a row's ✓.
        NSGraphicsContext.current?.cgContext.addPath(Shapes.continuousAsSwiftUI(rect, radius: 5))
        NSGraphicsContext.current?.cgContext.setFillColor(ink.opacity(0.1).cgColor)
        NSGraphicsContext.current?.cgContext.fillPath()
        let done = name == "done"
        HintArt.drawSymbol(done ? "checkmark" : "ellipsis", pointSize: size, weight: .bold, color: ink, centeredOn: CGPoint(x: rect.midX, y: rect.midY),
                           turned: !done, appearance: effectiveAppearance, scale: scale)
      case .capsule(let rect, let color):
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
      case .symbol(let name, let rect, let color, let pointSize, let weight):
        HintArt.drawSymbol(name, pointSize: pointSize, weight: weight, color: color, centeredOn: CGPoint(x: rect.midX, y: rect.midY),
                           appearance: effectiveAppearance, scale: scale)
      }
    }
  }

  /// Its elements, kept: an element made afresh on each request and held by no one is freed before an assistive app reads
  /// it (`AXUIElement` calls on it fail), so the heading, the step dots (`tour.card.step`) and the result line never
  /// reached VoiceOver (test run, 26 Nov: the tour card found, none of its words). One per part, updated on each request.
  private var axElements: [String: ViewRectElement] = [:]

  // One heading to VoiceOver, however its lines are set; the words as one text; the dots as "Step 2 of 5".
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? {
    func element(_ part: String, _ rect: CGRect, _ label: String) -> ViewRectElement {
      let element = axElements[part] ?? {
        let made = ViewRectElement()
        made.setAccessibilityRole(.staticText)
        made.setAccessibilityParent(self)
        axElements[part] = made
        return made
      }()
      element.setAccessibilityLabel(label)
      element.setAccessibilityFrameInParentSpace(rect)
      element.rectInParent = rect
      return element
    }
    var children: [Any] = []
    // (The strip's words view has no title of its own: its title is a label beside it.)
    if !title.isEmpty {
      let heading = element("heading", titleFrame, title)
      heading.setAccessibilityRoleDescription("heading")
      children.append(heading)
    }
    // The step's result line (`tour.card.result`), before the dots.
    if let rect = result, !resultText.isEmpty {
      let line = element("result", rect, resultText)
      line.setAccessibilityIdentifier("tour.card.result")
      children.append(line)
    }
    if let (rect, label) = dots {
      let step = element("step", rect, label)
      step.setAccessibilityIdentifier("tour.card.step")
      children.append(step)
    }
    return children
  }
}

private extension HintPresenter.Content {
  var title: String {
    switch self {
    case .hint(let model): model.title
    case .tour(let model): model.title
    }
  }

  var resultText: String {
    if case .tour(let model) = self { return model.result ?? "" }
    return ""
  }

  var stepText: String {
    if case .tour(let model) = self { return "Step \(model.stepIndex) of \(model.stepCount)" }
    return ""
  }
}

/// Increase contrast as the walkthrough card last read it (set on the main thread when it's planned and restyled), for
/// its marked words' ink, which is picked as they're drawn (on the main thread too).
enum HintEmphasisInk {
  nonisolated(unsafe) static var increasedContrast = false
}

private extension NSColor {
  func resolved(in appearance: NSAppearance) -> NSColor {
    var color = self
    appearance.performAsCurrentDrawingAppearance { color = self.usingColorSpace(.extendedSRGB) ?? self }
    return color
  }
}

// MARK: - Buttons

/// A card's main action (`HintButtonStyle`, the setup's main action in small): as wide as its words, flat in the
/// card's color, a touch lighter under the pointer, pressed a touch smaller. Across the card on the last card.
@MainActor
final class HintMainButton: NSView {
  private let action: HintCardAction
  private let wide: Bool
  private let fill = CAShapeLayer()
  private let label = Label(labelWithString: "")
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  override var isFlipped: Bool { true }

  /// Off while the tour's card waits for and goes to the next step (`HintCardView.setMoving`): no hover, no press.
  var enabled = true {
    didSet {
      guard !enabled, hovering || pressed else { return }
      hovering = false
      pressed = false
      look()
      HintPointer.button(false)
    }
  }

  init(action: HintCardAction, wide: Bool) {
    self.action = action
    self.wide = wide
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(fill)
    label.stringValue = action.title
    DewType.track(label, 13, weight: .semibold)
    label.maximumNumberOfLines = 1
    label.alignment = .center
    addSubview(label)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(action.title)
    setAccessibilityIdentifier(action.id)
    ViewAnchors.tag(self, action.id)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var fittingWidth: CGFloat { ceil(label.intrinsicContentSize.width) + 32 }

  func restyle(palette: Palette, color: NSColor) {
    let appearance = effectiveAppearance
    fill.fillColor = color.cgColor(in: appearance)
    label.textColor = HintInk.onAccentFill(palette, on: color, increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    fill.frame = bounds
    fill.path = Shapes.continuousAsSwiftUI(bounds, radius: 12)
    let h = label.intrinsicContentSize.height
    label.frame = CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — a tip card's button lights under the pointer
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — a tip card's button lights under the pointer, with the hand (`HintPointer`)
  override func mouseEntered(with event: NSEvent) { hover(true) }
  // Pointer action: none — a tip card's button lights under the pointer
  override func mouseExited(with event: NSEvent) { hover(false) }

  private func hover(_ now: Bool) {
    guard enabled || !now else { return }
    hovering = now
    look()
    HintPointer.button(now)
    if HintChecks.enabled { HintChecks.buttonHover["main"] = now }
  }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    guard enabled else { return }
    pressed = true
    look()
  }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) {
    guard enabled else { return }
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    if inside != pressed { pressed = inside; look() }
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    pressed = false
    look()
    if inside, enabled { action.perform() }
  }

  override func accessibilityPerformPress() -> Bool {
    guard enabled else { return false }
    action.perform()
    return true
  }

  /// Lighter under the pointer or pressed, and pressed a touch smaller (0.12 s, easing out).
  private func look() {
    guard let layer else { return }
    let curve = Animation.easeOut(duration: Motion.duration(0.12))
    // motion: the setup's button: lighter and smaller pressed, 0.12 s at the app's length
    LayerMotion.set(fill, "opacity", to: hovering || pressed ? 0.9 : 1, animation: curve, gated: false)
    // motion: the same
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: HintCardView.scale(pressed ? 0.97 : 1, about: CGPoint(x: 0.5, y: 0.5), of: self)),
                            animation: curve, gated: false)
  }
}

/// A card's quiet action ("Later", "Skip tour"; `HintLinkStyle`): words, with a faint fill under the pointer that reaches
/// 8 pt past them, the words lined up with the card's text column.
@MainActor
final class HintQuietButton: NSView {
  private let action: HintCardAction
  private let fill = CAShapeLayer()
  private let label = Label(labelWithString: "")
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  override var isFlipped: Bool { true }

  /// Off while the tour's card waits for and goes to the next step (`HintCardView.setMoving`): no hover, no press.
  var enabled = true {
    didSet {
      guard !enabled, hovering || pressed else { return }
      hovering = false
      pressed = false
      look(animated: false)
      HintPointer.button(false)
    }
  }

  init(action: HintCardAction) {
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(fill)
    label.stringValue = action.title
    label.maximumNumberOfLines = 1
    DewType.track(label, 13, weight: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .medium : .regular)
    addSubview(label)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(action.title)
    setAccessibilityIdentifier(action.id)
    ViewAnchors.tag(self, action.id)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var fittingWidth: CGFloat { ceil(label.intrinsicContentSize.width) + 16 }

  /// `HintLink`'s look (`HintLook.quiet`'s default, "light"): 13 pt regular at 60 %; with Increase Contrast, 13 pt medium
  /// in full ink.
  func restyle(palette: Palette) {
    let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    DewType.track(label, 13, weight: more ? .medium : .regular)
    label.textColor = more ? HintInk.onCard(palette, increasedContrast: true).quietLabel : NSColor.labelColor.opacity(0.6)
    look()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    fill.frame = bounds
    fill.path = Shapes.continuousAsSwiftUI(bounds, radius: 12)
    let size = label.intrinsicContentSize
    label.frame = CGRect(x: 8, y: (bounds.height - size.height) / 2, width: bounds.width - 16, height: size.height)
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — a tip card's button lights under the pointer
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — a tip card's button lights under the pointer, with the hand (`HintPointer`)
  override func mouseEntered(with event: NSEvent) { hover(true) }
  // Pointer action: none — a tip card's button lights under the pointer
  override func mouseExited(with event: NSEvent) { hover(false) }

  private func hover(_ now: Bool) {
    guard enabled || !now else { return }
    hovering = now
    look(animated: true)
    HintPointer.button(now)
    if HintChecks.enabled { HintChecks.buttonHover["quiet"] = now }
  }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    guard enabled else { return }
    pressed = true
    look(animated: false)
  }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) {
    guard enabled else { return }
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    if inside != pressed { pressed = inside; look(animated: false) }
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    pressed = false
    look(animated: false)
    if inside, enabled { action.perform() }
  }

  override func accessibilityPerformPress() -> Bool {
    guard enabled else { return false }
    action.perform()
    return true
  }

  private func look(animated: Bool = false) {
    let alpha: Double = pressed ? 0.12 : hovering ? 0.07 : 0
    fill.fillColor = NSColor.labelColor.opacity(max(alpha, 0.0001)).cgColor(in: effectiveAppearance)
    // motion: the setup's quiet button lights under the pointer over 0.12 s at the app's length
    LayerMotion.set(fill, "opacity", to: alpha > 0 ? 1 : 0, animation: animated ? .easeOut(duration: Motion.duration(0.12)) : nil, gated: false)
  }
}

// MARK: - The strip

/// The tips' one interior (Hints/HintSidebarCard.swift's `HintA2StripBody`, in AppKit): shared by the card beside a
/// control, the sidebar's footer strip, the strip in a mini-window and the card beside a Lazy Search row. Its first row,
/// 22 pt tall (the ✓'s circle), is the hint's icon (12 pt semibold, `HintIconView`) in the card's ink, 6 pt on the title
/// (display 13.5 bold, one line, cut at its end), then the ✓ at the right, at least 16 pt past the title (the stack's 6 pt
/// twice and the spacer's 4); 5 pt under it, the words at 12 pt, left-aligned (`HintBodyText`, a lone last word pulled
/// down with the one before it). No "Later": the ✓ is "Got it".
///
/// A tip never times out. With `turnOffTips`, a right-click on the strip opens a menu with one
/// row, "Turn off tips", and its owner gives VoiceOver the action (`accessibilityTurnOff`). Nothing on the strip shows
/// it: right-click only.
@MainActor
final class HintStripView: NSView {
  /// The first row (the icon, the title, the ✓), grown with Text size as the body line does.
  static var headerHeight: CGFloat { DewType.height(22) }
  /// "Turn off tips" on the strip's right-click and VoiceOver's action.
  static let turnOffTitle = "Turn off tips"
  static let turnOffIcon = "lightbulb.slash"
  static let bodySize: CGFloat = 12
  private let model: HintCardModel
  private let palette: Palette
  private let icon = StillLayer()
  private var clutter: ClutterBoxGlyph?
  private let title = Label(labelWithString: "")
  private let words = HintWordsView()
  let check: HintStripCheck
  private let turnOffTips: (() -> Void)?
  private var laidWidth: CGFloat = -1
  private var bodyHeight: CGFloat = 0
  /// Just done (`mastered`): the ✓'s circle fills with the card's color.
  var mastered: Bool {
    get { check.mastered }
    set { check.setMastered(newValue, animated: false) }
  }

  override var isFlipped: Bool { true }

  init(model: HintCardModel, palette: Palette, mastered: Bool = false, gotIt: @escaping () -> Void,
       turnOffTips: (() -> Void)? = nil) {
    self.model = model
    self.palette = palette
    check = HintStripCheck(palette: palette, action: gotIt)
    self.turnOffTips = turnOffTips
    super.init(frame: .zero)
    wantsLayer = true
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    if model.icon == "dew.clutterBox" {
      let glyph = ClutterBoxGlyph()
      layer?.addSublayer(glyph.layer)
      clutter = glyph
    }
    title.stringValue = model.title
    DewType.track(title, 13.5, weight: .bold, design: .display)
    title.maximumNumberOfLines = 1
    title.lineBreakMode = .byTruncatingTail
    title.cell?.truncatesLastVisibleLine = true
    addSubview(title)
    addSubview(words)
    words.title = ""
    addSubview(check)
    check.setMastered(mastered, animated: false)
    restyle()
    // A Text size change: the icon and the words drawn again at the new size (the title is tracked).
    DewType.observe(self) { [weak self] in self?.restyle() }
  }

  /// "Turn off tips" for VoiceOver, on the strip's owner (the group it reads as one tip).
  var accessibilityTurnOff: [NSAccessibilityCustomAction] {
    guard let turnOffTips else { return [] }
    return [NSAccessibilityCustomAction(name: Self.turnOffTitle) { [weak self] in
      guard self?.check.mastered == false else { return false }
      turnOffTips()
      return true
    }]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The strip's height at `width`: the first row, 5 pt, the words.
  static func height(_ model: HintCardModel, width: CGFloat) -> CGFloat {
    var drawn: [HintDrawn] = []
    let words = HintCardPlanner.body(model.bodyParts, ink: .labelColor, emphasis: .labelColor, size: bodySize, width: width, origin: .zero, more: false, into: &drawn)
    return headerHeight + 5 + ceil(words)
  }

  /// The title's frame in the strip (one heading's worth to VoiceOver on the card).
  var titleFrame: CGRect { title.frame }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    restyle()
  }

  private var ink: HintInk { HintInk.onCard(palette, increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast) }

  /// The icon in the card's ink, the title in the label color; the words laid out again.
  func restyle() {
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let ink = self.ink
    title.textColor = ink.title
    let discInk = ink.discInk.resolved(in: appearance)
    if clutter == nil {
      // Dew's own broom (`DewImage.symbol(.tidyBroom)`, 14 pt square, as a template), else the SF Symbol, 12 pt semibold.
      let image: NSImage?
      let size: CGSize
      if model.icon == "dew.tidyBroom", let broom = DewImage.nsImage(named: DewSymbol.tidyBroom.rawValue) {
        image = broom
        size = CGSize(width: 14, height: 14)
      } else if let symbol = SymbolImages.image(model.icon, pointSize: DewType.icon(12), weight: .semibold, color: ink.discInk, appearance: appearance,
                                                scale: scale) {
        // AppKit's bitmap of the symbol at its own size, shown 1:1.
        image = nil
        size = symbol.size
        symbol.apply(to: icon)
      } else {
        image = nil
        size = .zero
        icon.contents = nil
      }
      if let image {
        let tinted = NSImage(size: size, flipped: false) { bounds in
          image.draw(in: bounds)
          discInk.set()
          bounds.fill(using: .sourceAtop)
          return true
        }
        icon.contents = tinted.layerContents(forContentsScale: scale)
        icon.contentsScale = scale
      }
      icon.bounds = CGRect(origin: .zero, size: size)
    }
    check.restyle()
    laidWidth = -1
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    let header = Self.headerHeight
    let iconSize: CGSize
    if let clutter {
      iconSize = CGSize(width: 14, height: 14)
      clutter.place(CGRect(x: 0, y: (header - 14) / 2, width: 14, height: 14), color: ink.discInk, appearance: effectiveAppearance)
    } else {
      iconSize = icon.bounds.size
      // On whole pixels (a half point is half a pixel at 1x).
      icon.frame = CGRect(x: 0, y: Pixel.round((header - iconSize.height) / 2, scale: window?.backingScaleFactor ?? 2), width: iconSize.width,
                          height: iconSize.height)
    }
    check.frame = CGRect(x: width - 22, y: 0, width: 22, height: 22)
    let titleX = iconSize.width + 6
    let titleHeight = ceil(title.intrinsicContentSize.height)
    let titleWidth = min(ceil(title.intrinsicContentSize.width) + 1, max(0, check.frame.minX - 16 - titleX))
    title.frame = CGRect(x: titleX, y: ((header - titleHeight) / 2 * 2).rounded() / 2, width: titleWidth, height: titleHeight)
    if laidWidth != width {
      laidWidth = width
      var drawn: [HintDrawn] = []
      let emphasis = palette.accent.readable(on: palette.background,
                                             minimum: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 7 : Contrast.text)
      bodyHeight = HintCardPlanner.body(model.bodyParts, ink: ink.body, emphasis: emphasis, size: Self.bodySize, width: width, origin: .zero,
                                        more: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast, into: &drawn)
      words.drawn = drawn
    }
    words.frame = CGRect(x: 0, y: header + 5, width: width, height: ceil(bodyHeight) + 4)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    return check.frame.contains(local) ? check : nil
  }

  /// "Turn off tips", one row, for the strip's holder to give on a right-click anywhere on the tip, its padding too
  /// (`menu(for:)` there); nil without `turnOffTips` or once the tip is learned.
  func turnOffMenu() -> NSMenu? {
    guard turnOffTips != nil, !check.mastered else { return nil }
    let menu = NSMenu()
    let item = NSMenuItem(title: Self.turnOffTitle, action: #selector(turnOffFromMenu), keyEquivalent: "")
    item.target = self
    item.image = NSImage(systemSymbolName: Self.turnOffIcon, accessibilityDescription: nil)
    menu.addItem(item)
    return menu
  }

  @objc private func turnOffFromMenu() { turnOffTips?() }

  /// A Control-click on the strip's holder: the same menu as a right-click. False when there's none (the press goes on).
  func popUpTurnOffMenu(_ event: NSEvent, in holder: NSView) -> Bool {
    guard event.modifierFlags.contains(.control), let menu = turnOffMenu() else { return false }
    NSMenu.popUpContextMenu(menu, with: event, for: holder)
    return true
  }
}

/// The strip's ✓ (`HintA2StripBody`'s button, after `UpdateReadyCard`'s restart circle): a 22 pt circle of white (6 %
/// dark / 42 % light; 10 / 56 under the pointer) with the accent over it (22 %; 34 under the pointer), embossed, a 10.5 pt
/// bold ✓ in the card's ink; a touch larger under the pointer (1.05, 0.12 s). Just done, the circle fills with the card's
/// color and the ✓ takes the ink that reads on it. "Got it" to VoiceOver (`hint.card.gotIt`).
@MainActor
final class HintStripCheck: NSView {
  private let palette: Palette
  private let action: () -> Void
  private let base = CAShapeLayer()
  private let wash = CAShapeLayer()
  private let emboss = Emboss()
  private let glyph = StillLayer()
  private var hovering = false
  private var tracking: NSTrackingArea?
  private(set) var mastered = false

  override var isFlipped: Bool { true }

  init(palette: Palette, action: @escaping () -> Void) {
    self.palette = palette
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    for l in [base, wash] { l.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()] }
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(base)
    layer?.addSublayer(wash)
    layer?.addSublayer(emboss.light)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Got it")
    setAccessibilityIdentifier("hint.card.gotIt")
    ViewAnchors.tag(self, "hint.card.gotIt")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Mastered or not; animated: the spring the card's ✓ comes in on (`.spring(response: 0.32, dampingFraction: 0.62)`,
  /// a fade with Reduce Motion), through the policy.
  func setMastered(_ now: Bool, animated: Bool) {
    guard now != mastered else { return }
    mastered = now
    restyle()
    guard animated, now else { return }
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let spring = AnimationPolicy.app(reduce ? .easeOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.62))
    if !reduce {
      glyph.transform = CATransform3DMakeScale(0.4, 0.4, 1)
      // motion: the ✓ of a tip just done springs in (`HintCardView`'s `.animation(... value: celebrating)`)
      LayerMotion.replace(glyph, "transform", to: NSValue(caTransform3D: CATransform3DIdentity), animation: spring, gated: false)
    }
    glyph.opacity = 0
    // motion: the same
    LayerMotion.set(glyph, "opacity", to: 1, animation: spring, gated: false)
  }

  func restyle() {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let ink = HintInk.onCard(palette, increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    if mastered {
      base.fillColor = ink.mainFill.cgColor(in: appearance)
      wash.isHidden = true
    } else {
      base.fillColor = NSColor.white.withAlphaComponent(dark ? (hovering ? 0.10 : 0.06) : (hovering ? 0.56 : 0.42)).cgColor
      wash.isHidden = false
      wash.fillColor = palette.accent.opacity(hovering ? 0.34 : 0.22).cgColor(in: appearance)
    }
    let color = (mastered ? ink.mainLabel : ink.discInk).resolved(in: appearance)
    if let symbol = SymbolImages.image("checkmark", pointSize: 10.5, weight: .bold, color: color, appearance: appearance, scale: scale) {
      symbol.apply(to: glyph)
      glyph.bounds = CGRect(origin: .zero, size: symbol.size)
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let path = CGPath(ellipseIn: bounds, transform: nil)
    base.frame = bounds
    base.path = path
    wash.frame = bounds
    wash.path = path
    // The emboss only on the glass circle; the filled ✓ of a tip just done is flat.
    emboss.update(rect: bounds, cornerRadius: 11, dark: ColorMath.isDark(effectiveAppearance), isOn: !mastered, circle: true)
    // Centered on whole pixels.
    let at = Pixel.centered(glyph.bounds.size, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: window?.backingScaleFactor ?? 2)
    glyph.position = CGPoint(x: at.midX, y: at.midY)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — a tip card's checkmark lights under the pointer
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // Taken away under the pointer (a Lazy Search tip set aside as the person types): no exit comes, so it lets go of its
    // light and the hand here, else it comes back lit.
    if window == nil, hovering { hover(false) }
  }

  // Pointer action: none — a tip card's checkmark lights under the pointer, with the hand (`HintPointer`)
  override func mouseEntered(with event: NSEvent) { hover(true) }
  // Pointer action: none — a tip card's checkmark lights under the pointer
  override func mouseExited(with event: NSEvent) { hover(false) }

  private func hover(_ now: Bool) {
    guard now != hovering else { return }
    hovering = now
    restyle()
    HintPointer.button(now)
    if HintChecks.enabled { HintChecks.buttonHover["main"] = now }
    guard let layer else { return }
    // motion: the ✓ grows a touch under the pointer, 0.12 s at the app's length
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: HintCardView.scale(now ? 1.05 : 1, about: CGPoint(x: 0.5, y: 0.5), of: self)),
                            animation: .easeOut(duration: Motion.duration(0.12)), gated: false)
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }

  override func accessibilityPerformPress() -> Bool {
    action()
    return true
  }
}
