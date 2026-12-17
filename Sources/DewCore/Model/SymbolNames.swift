import Foundation

/// Common SF Symbols' names, for the close ones a mistyped or made-up icon name gets (`CommandIcons.closeSymbols`):
/// `SymbolCatalog`'s workspace icons and the glyphs people ask for on buttons. Only a list to match against: a pick is
/// kept only if this Mac has it, and any symbol this Mac has can be chosen, listed here or not.
public enum SymbolNames {
  public static let common: [String] = SymbolCatalog.all + [
    // Pages and the web
    "globe", "network", "link", "link.circle", "safari", "doc", "doc.fill", "doc.text", "doc.on.doc", "doc.on.clipboard",
    "doc.richtext", "newspaper", "newspaper.fill", "book", "book.closed", "books.vertical", "text.book.closed",
    "bookmark", "bookmark.circle", "magazine", "list.bullet", "list.number", "list.bullet.rectangle", "text.alignleft",
    "square.and.arrow.up", "square.and.arrow.down", "square.and.pencil", "rectangle.portrait.and.arrow.right",
    "arrow.up.right.square", "arrow.clockwise", "arrow.counterclockwise", "arrow.left", "arrow.right", "arrow.up", "arrow.down",
    "arrow.down.circle", "arrow.down.to.line", "arrow.up.to.line", "arrow.triangle.2.circlepath", "arrow.uturn.backward",
    "arrow.up.arrow.down", "arrow.left.arrow.right", "arrow.up.left.and.arrow.down.right", "arrow.down.right.and.arrow.up.left",
    "chevron.left", "chevron.right", "chevron.up", "chevron.down", "xmark", "xmark.circle", "plus", "plus.circle",
    "plus.square", "minus", "minus.circle", "checkmark", "checkmark.circle", "checkmark.seal", "ellipsis", "ellipsis.circle",
    // Windows, panes and layout
    "sidebar.left", "sidebar.right", "sidebar.leading", "sidebar.trailing", "rectangle.split.2x1", "rectangle.split.3x1",
    "square.split.2x1", "macwindow", "macwindow.on.rectangle", "rectangle.on.rectangle", "rectangle.stack", "square.stack",
    "square.stack.3d.up", "square.grid.2x2", "square.grid.3x3", "rectangle.grid.2x2", "uiwindow.split.2x1", "pip",
    "pip.enter", "pip.exit", "dock.rectangle", "menubar.rectangle", "rectangle.inset.filled", "inset.filled.square",
    "square.dashed", "rectangle.dashed", "viewfinder", "scope", "target", "circle.circle", "circle", "square",
    // Tools and actions
    "magnifyingglass", "magnifyingglass.circle", "command", "option", "keyboard", "printer", "paperclip", "pin", "pin.fill",
    "pin.slash", "lock", "lock.fill", "lock.open", "lock.shield", "key", "eye", "eye.slash", "eye.fill", "hand.raised",
    "hand.thumbsup", "hand.thumbsdown", "hand.point.up.left", "trash", "trash.fill", "archivebox", "tray", "tray.and.arrow.down",
    "folder", "folder.badge.plus", "externaldrive", "internaldrive", "icloud", "icloud.and.arrow.down", "cloud.sun",
    "square.and.arrow.up.on.square", "pencil.circle", "highlighter", "eraser", "paintpalette", "paintbrush.pointed",
    "wand.and.rays", "slider.horizontal.3", "gearshape", "gearshape.2", "gear", "switch.2", "power", "restart",
    "tornado", "wind", "broom", "bubble.left", "bubble.right", "bubble.left.and.bubble.right", "text.bubble", "quote.bubble",
    "exclamationmark.bubble", "questionmark.circle", "info.circle", "exclamationmark.triangle", "bell", "bell.slash",
    "speaker.wave.2", "speaker.slash", "music.note.list", "play", "play.circle", "pause", "pause.circle", "stop",
    "stop.circle", "forward", "backward", "record.circle", "mic", "mic.slash", "camera", "video", "photo", "photo.on.rectangle",
    "film", "tv", "display", "desktopcomputer", "laptopcomputer", "iphone", "ipad", "applewatch", "airpods", "headphones",
    "printer.fill", "scanner", "qrcode", "barcode", "creditcard", "cart", "bag", "basket", "giftcard", "tag", "ticket",
    "calendar", "calendar.badge.plus", "clock", "alarm", "timer", "stopwatch", "hourglass", "moon", "moon.zzz", "sun.max",
    "sunrise", "sunset", "lightbulb", "bolt", "flame", "drop", "leaf", "tree", "mountain.2",
    "map", "mappin", "location", "location.fill", "airplane", "car", "bus", "tram", "bicycle", "figure.walk", "house",
    "building", "building.columns", "briefcase", "graduationcap", "studentdesk", "person", "person.crop.circle",
    "person.2", "person.3", "envelope", "envelope.open", "paperplane", "phone", "message", "at", "number", "percent",
    "dollarsign", "eurosign", "chart.bar", "chart.line.uptrend.xyaxis", "chart.pie", "function", "sum", "x.squareroot",
    "terminal", "chevron.left.forwardslash.chevron.right", "curlybraces", "hammer", "wrench", "wrench.and.screwdriver",
    "screwdriver", "cpu", "memorychip", "server.rack", "ladybug", "ant", "puzzlepiece", "puzzlepiece.extension",
    "shield", "checkmark.shield", "heart", "heart.fill", "star", "star.fill", "flag", "flag.fill", "crown", "trophy",
    "rosette", "medal", "gift", "birthday.cake", "fork.knife", "cup.and.saucer", "mug", "wineglass", "cart.fill",
    "gamecontroller", "dice", "die.face.5", "suit.heart", "pawprint", "hare", "tortoise", "bird", "fish", "cat", "dog",
    "teddybear", "atom", "globe.americas", "globe.europe.africa", "globe.asia.australia", "translate", "character.book.closed",
    "textformat", "textformat.size", "bold", "italic", "underline", "strikethrough", "character.cursor.ibeam", "cursorarrow",
    "cursorarrow.rays", "hand.tap", "hand.draw", "scribble", "lasso", "rectangle.and.pencil.and.ellipsis", "rocket",
  ]
}
