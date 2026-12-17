import Foundation

/// A curated SF Symbols set for workspace icons.
public enum SymbolCatalog {
  public static let all = [
    "house.fill", "briefcase.fill", "book.fill", "graduationcap.fill", "cart.fill", "creditcard.fill", "gamecontroller.fill",
    "music.note", "film.fill", "tv.fill", "camera.fill", "photo.fill", "paintbrush.fill", "pencil", "hammer.fill",
    "wrench.and.screwdriver.fill", "gearshape.fill", "cpu.fill", "terminal.fill", "chevron.left.forwardslash.chevron.right",
    "globe", "airplane", "car.fill", "bicycle", "map.fill", "leaf.fill", "flame.fill", "drop.fill", "bolt.fill", "sun.max.fill",
    "moon.fill", "cloud.fill", "snowflake", "heart.fill", "star.fill", "flag.fill", "bell.fill", "tag.fill", "bookmark.fill",
    "folder.fill", "tray.full.fill", "archivebox.fill", "doc.text.fill", "calendar", "clock.fill", "alarm.fill", "timer",
    "chart.bar.fill", "chart.pie.fill", "dollarsign.circle.fill", "building.2.fill", "person.fill", "person.2.fill",
    "person.3.fill", "bubble.left.fill", "envelope.fill", "phone.fill", "video.fill", "mic.fill", "headphones", "lightbulb.fill",
    "brain.head.profile", "stethoscope", "cross.case.fill", "pills.fill", "dumbbell.fill", "sportscourt.fill", "trophy.fill",
    "gift.fill", "fork.knife", "cup.and.saucer.fill", "pawprint.fill", "tortoise.fill", "hare.fill", "ant.fill", "ladybug.fill",
    "sparkles", "wand.and.stars", "puzzlepiece.fill", "lock.fill", "key.fill", "shield.fill", "atom", "function", "sum",
    "number", "at", "link", "paperplane.fill", "tray.fill", "shippingbox.fill", "hammer.circle.fill", "scissors"
  ]

  public static func symbols(matching query: String) -> [String] {
    let q = query.lowercased().trimmingCharacters(in: .whitespaces)
    return q.isEmpty ? all : all.filter { $0.contains(q) }
  }
}
