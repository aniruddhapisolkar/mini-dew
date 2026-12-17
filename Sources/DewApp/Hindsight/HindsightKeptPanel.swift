import AppKit
import DewCore

/// "What Hindsight kept" (Hindsight/HindsightKeptPanel.swift, in AppKit): a 560 × 620 utility panel, centered, with the
/// page's title (15 pt semibold), its site and when it was read (12 pt, secondary), a warning in orange when passages
/// read like instructions to an AI, the kept text (13 pt, selectable) scrolling in a faint 8 pt rounded box, and "Only
/// this Mac has it." with Forget this page and Close (↩). 16 pt in, 10 pt apart; at least 420 × 360.
@MainActor
enum HindsightKeptPanel {
  private static var panel: NSPanel?

  static func show(_ page: HindsightPage, forget: @escaping @MainActor () -> Void) {
    panel?.close()
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620), styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
    panel.title = "What Hindsight kept"
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 420, height: 360)
    panel.contentView = KeptView(page: page, forget: { [weak panel] in
      forget()
      panel?.close()
    }, close: { [weak panel] in panel?.close() })
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    Self.panel = panel
  }

  private final class KeptView: NSView {
    private let title = Label(labelWithString: "")
    private let site = Label(labelWithString: "")
    private let warning: NSTextField?
    private let box = NSView()
    private let scroll = NSScrollView()
    private let text = NSTextView()
    /// What happens to what it kept (`HindsightExtras.keptNote`), wrapping in the room the buttons leave.
    private let note = WrapLabel(wrappingLabelWithString: AppExtras.hindsight?.keptNote ?? "Kept on this Mac.")
    private let forgetButton = NSButton(title: "Forget this page", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private let forget: () -> Void
    private let close: () -> Void

    init(page: HindsightPage, forget: @escaping () -> Void, close: @escaping () -> Void) {
      self.forget = forget
      self.close = close
      warning = page.flags > 0
        ? WrapLabel(wrappingLabelWithString: "\(page.flags) \(page.flags == 1 ? "passage reads" : "passages read") like instructions to an AI. They're the page's words, not yours.")
        : nil
      super.init(frame: .zero)
      let host = page.url.host ?? page.url.absoluteString
      title.stringValue = page.title.isEmpty ? host : page.title
      DewType.track(title, 15, weight: .semibold)
      title.lineBreakMode = .byTruncatingTail
      site.stringValue = "\(host) · read \(page.capturedAt.formatted(date: .abbreviated, time: .shortened))"
      DewType.track(site, 12)
      site.textColor = .secondaryLabelColor
      if let warning { DewType.track(warning, 12) }
      warning?.textColor = .systemOrange
      box.wantsLayer = true
      box.layer?.cornerRadius = 8
      text.string = page.text
      DewType.track(text, 13)
      text.isEditable = false
      text.isSelectable = true
      text.drawsBackground = false
      text.textContainerInset = .zero
      text.textContainer?.lineFragmentPadding = 0
      text.isVerticallyResizable = true
      text.autoresizingMask = [.width]
      scroll.documentView = text
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      box.addSubview(scroll)
      DewType.track(note, 12)
      note.textColor = .secondaryLabelColor
      forgetButton.bezelStyle = .push
      forgetButton.hasDestructiveAction = true
      forgetButton.target = self
      forgetButton.action = #selector(doForget)
      closeButton.bezelStyle = .push
      closeButton.keyEquivalent = "\r"
      closeButton.target = self
      closeButton.action = #selector(doClose)
      for view in [title, site, warning, box, note, forgetButton, closeButton].compactMap({ $0 }) as [NSView] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    @objc private func doForget() { forget() }
    @objc private func doClose() { close() }

    override func layout() {
      super.layout()
      box.layer?.backgroundColor = NSColor.labelColor.opacity(0.04).cgColor(in: effectiveAppearance)
      let width = max(0, bounds.width - 32)
      var y: CGFloat = 16
      let th = ceil(title.intrinsicContentSize.height)
      title.frame = CGRect(x: 16 - 2, y: y, width: width + 4, height: th)
      y += th + 10
      let sh = ceil(site.intrinsicContentSize.height)
      site.frame = CGRect(x: 16 - 2, y: y, width: width + 4, height: sh)
      y += sh + 10
      if let warning {
        let wh = ceil(warning.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height)
        warning.frame = CGRect(x: 16 - 2, y: y, width: width + 4, height: wh)
        y += wh + 10
      }
      let fs = forgetButton.fittingSize, cs = closeButton.fittingSize
      // The HStack's 8 pt between the note, the buttons and each other.
      let noteWidth = max(0, width - cs.width - 8 - fs.width - 8)
      let nh = ceil(note.sizeThatFits(NSSize(width: noteWidth + 4, height: .greatestFiniteMagnitude)).height)
      let rowHeight = max(fs.height, cs.height, nh)
      let rowTop = bounds.height - 16 - rowHeight
      box.frame = CGRect(x: 16, y: y, width: width, height: max(0, rowTop - 10 - y))
      scroll.frame = box.bounds.insetBy(dx: 10, dy: 10)
      text.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(scroll.contentSize.height, text.frame.height))
      text.sizeToFit()
      note.frame = CGRect(x: 16 - 2, y: rowTop + (rowHeight - nh) / 2, width: noteWidth + 4, height: nh)
      closeButton.frame = CGRect(x: bounds.width - 16 - cs.width, y: rowTop + (rowHeight - cs.height) / 2, width: cs.width, height: cs.height)
      forgetButton.frame = CGRect(x: closeButton.frame.minX - 8 - fs.width, y: rowTop + (rowHeight - fs.height) / 2, width: fs.width, height: fs.height)
    }
  }
}
