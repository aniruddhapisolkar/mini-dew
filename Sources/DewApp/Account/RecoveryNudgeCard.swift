import AppKit
import DewCore

/// `key.fill` "Keep your synced data safe if you lose this Mac" / [Make a recovery code] / ✕ under the pages (Account/
/// RecoveryCodePage.swift's `RecoveryNudgeCard`, in AppKit; `RecoveryCodeNudge`), on the crash note's card with its
/// parts (`CrashNoteCard`'s button and ✕): 12 pt in on every side (design rule S2); the symbol (13 pt, secondary) in a
/// 20 pt slot and 6 pt before the words (13 pt, primary 85 %, wrapping), ✕ at the end; the button 8 pt under them,
/// trailing. The encryption nudge (`Kind.encryption`, `EncryptionOffer`) is the same card: `lock.fill` "Encrypt your
/// synced data so only your Macs can read it" / [Turn on] / ✕.
@MainActor
final class RecoveryNudgeCard: NSView {
  enum Kind {
    case recoveryCode
    case encryption

    var symbol: String { self == .recoveryCode ? "key.fill" : "lock.fill" }
    var words: String { self == .recoveryCode ? "Keep your synced data safe if you lose this Mac" : EncryptionOffer.nudgeWords }
    var button: String { self == .recoveryCode ? "Make a recovery code" : EncryptionOffer.turnOn }
    /// Accessibility ids and anchors: `sidebar.recoveryNudge`, `sidebar.encryptionNudge`.
    var id: String { self == .recoveryCode ? "sidebar.recoveryNudge" : "sidebar.encryptionNudge" }
  }

  let kind: Kind
  private let background: EmbossedCard
  private let emoji: SymbolGlyph
  private let words: WrapLabel
  private let close = CrashNoteCard.CloseButton()
  private let make: CrashNoteCard.NoteButton

  init(app: AppState, kind: Kind = .recoveryCode) {
    self.kind = kind
    background = EmbossedCard(app: app)
    emoji = SymbolGlyph(name: kind.symbol, pointSize: 13, color: .secondaryLabelColor)
    words = WrapLabel(wrappingLabelWithString: kind.words)
    make = CrashNoteCard.NoteButton(app: app, title: kind.button, id: "\(kind.id).\(kind == .recoveryCode ? "make" : "turnOn")",
                                    main: true) { [weak app] in
      switch kind {
      case .recoveryCode: app?.openRecoveryCodePage()
      case .encryption: app?.askTurnOnEncryption(from: "nudge")
      }
    }
    super.init(frame: .zero)
    wantsLayer = true
    for view in [background, emoji, words, close, make] as [NSView] { addSubview(view) }
    DewType.track(words, 13)
    words.textColor = NSColor.labelColor.opacity(0.85)
    close.action = { [weak app] in
      switch kind {
      case .recoveryCode: app?.recoveryNudgeNotNow()
      case .encryption: app?.encryptionNudgeNotNow()
      }
    }
    close.setAccessibilityLabel("Not now")
    close.setAccessibilityIdentifier("\(kind.id).close")
    ViewAnchors.tag(close, "\(kind.id).close")
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier(kind.id)
    ViewAnchors.tag(self, kind.id)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(for width: CGFloat) -> CGFloat { layout(width: width, apply: false) }

  override func layout() {
    super.layout()
    background.frame = bounds
    _ = layout(width: bounds.width, apply: true)
  }

  @discardableResult
  private func layout(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = CGRect(x: 12, y: 12, width: max(0, width - 24), height: 0)
    let lead = inner.minX + 20 + 6
    let room = max(0, inner.maxX - 18 - 4 - lead)
    let ws = words.sizeThatFits(NSSize(width: room, height: .greatestFiniteMagnitude))
    let y = inner.minY
    if apply {
      emoji.frame = CGRect(x: inner.minX, y: y, width: 20, height: 16)
      words.frame = CGRect(x: lead - 2, y: y, width: room + 2, height: ceil(ws.height))
      close.frame = CGRect(x: inner.maxX - 18, y: y, width: 18, height: 18)
    }
    let buttonY = y + max(ceil(ws.height), 18) + 8
    let bw = make.fittingSize.width
    if apply { make.frame = CGRect(x: inner.maxX - bw, y: buttonY, width: bw, height: 24) }
    return buttonY + 24 + 12
  }
}
