import AppKit
import DewCore

/// Dew Agent's rows and favicons at the person's Text size (`DewType`, F3 and F6): the sidebar's pill and a favicon's
/// side, grown as the sidebar's own rows and favicons grow.
enum AgentTextSize {
  /// A page row's pill (36 at Default), taller by the body line's growth.
  // text-size: the sidebar's base pill height, grown through DewType.height
  static var pillHeight: CGFloat { DewType.height(Metrics.tabPillHeight) }

  /// A favicon's side (15 at Default), at the icons' half rate.
  // text-size: the base favicon side, grown through DewType.icon
  static var favicon: CGFloat { DewType.icon(Metrics.faviconSize) }
}

extension NSView {
  /// After a Text size change, this view and every view holding it lay out again (each measures what it holds), in the
  /// same frame: for views whose own text an observer rebuilt (tracked labels do this themselves).
  func agentTextSizeRelayout() {
    var view: NSView? = self
    while let v = view {
      v.invalidateIntrinsicContentSize()
      v.needsLayout = true
      view = v.superview
    }
    needsDisplay = true
  }
}

extension NSTextField {
  /// Its attributed words, all in one font, take `font()` again at each Text size (their colors, strike and paragraph
  /// style kept): for a label whose words carry attributes of their own (never `track`ed, which would flatten them).
  func agentRefontOnTextSize(_ font: @escaping @MainActor () -> NSFont) {
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      let words = NSMutableAttributedString(attributedString: self.attributedStringValue)
      words.addAttribute(.font, value: font(), range: NSRange(location: 0, length: words.length))
      self.attributedStringValue = words
      self.agentTextSizeRelayout()
    }
  }
}

extension NSTextView {
  /// Its words, all in one font, take `font()` again at each Text size, in place: the same characters, so the selection
  /// and links stay.
  func agentRefontOnTextSize(_ font: @escaping @MainActor () -> NSFont) {
    DewType.observe(self) { [weak self] in
      guard let self, let storage = self.textStorage else { return }
      let selected = self.selectedRanges
      storage.addAttribute(.font, value: font(), range: NSRange(location: 0, length: storage.length))
      self.selectedRanges = selected
      self.agentTextSizeRelayout()
    }
  }
}
