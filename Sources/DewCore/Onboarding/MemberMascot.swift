import CryptoKit
import Foundation

/// The member card's look: a mascot, a landscape behind it and a window shape, each a pure function of the account's
/// user id, so the same person always gets the same card, on every Mac. Three independent picks, each SHA-256 of a
/// salt + id (UTF-8), its first eight bytes read big-endian, modulo the pool's size: `"member-mascot-v4:"` over the
/// 162 mascots (81 raccoons, then 81 space things), `"member-landscape-v4:"` over the landscapes the mascot's kind may
/// use (space things only the six night and space ones, so they always sit on a sky or space background; raccoons all
/// eight), and `"member-window-v4:"` over the two window shapes (both, taking turns). No id (signed out, an old profile
/// without one) gets Nibbles on a starry night in the arch; never the email or the name.
///
/// v4's lists are frozen: reordering, removing or adding one would hand people a different card. New art joins under a
/// v5 with its own salts and lists. (v3, 94 mascots and no landscape, never reached users.) Each key is an asset,
/// `mascot.<key>` in `DesignSystem.xcassets/Mascots`.
public enum MemberMascot {
  /// v4's raccoons, in assignment order: each one's pet name (the tag on the card's window) and what it shows (its
  /// accessibility words). Never reorder, add or remove.
  public static let raccoons: [(key: String, name: String, description: String)] = [
    ("raccoon-cookie", "Nibbles", "Raccoon with a cookie"),
    ("raccoon-coffee", "Cedar", "Raccoon with a coffee"),
    ("raccoon-reading", "Vega", "Raccoon reading a book"),
    ("raccoon-guitar", "Jellybean", "Raccoon with a guitar"),
    ("raccoon-box", "Orbit", "Raccoon in a box"),
    ("raccoon-umbrella", "Wally", "Raccoon with an umbrella"),
    ("raccoon-skateboard", "Mochi", "Raccoon on a skateboard"),
    ("raccoon-sleepy", "Rascal", "Raccoon taking a nap"),
    ("raccoon-laptop", "Bean", "Raccoon on a laptop"),
    ("raccoon-balloon", "Fudge", "Raccoon with a balloon"),
    ("raccoon-astronaut", "Basil", "Raccoon astronaut"),
    ("raccoon-telescope", "Quill", "Raccoon stargazing"),
    ("raccoon-ice-cream", "Dumpling", "Raccoon with ice cream"),
    ("raccoon-pizza", "Clover", "Raccoon with pizza"),
    ("raccoon-headphones", "Ollie", "Raccoon with headphones"),
    ("raccoon-camera", "Marlow", "Raccoon with a camera"),
    ("raccoon-painting", "Bobbin", "Raccoon painting"),
    ("raccoon-gardening", "Atlas", "Raccoon gardening"),
    ("raccoon-fishing", "Puddle", "Raccoon fishing"),
    ("raccoon-lantern", "Cosmo", "Raccoon with a lantern"),
    ("raccoon-backpack", "Bingo", "Raccoon with a backpack"),
    ("raccoon-map", "Cricket", "Raccoon with a map"),
    ("raccoon-trash-lid", "Nova", "Raccoon with a lid"),
    ("raccoon-donut", "Tater", "Raccoon with a donut"),
    ("raccoon-tea", "Nimbus", "Raccoon with tea"),
    ("raccoon-marshmallow", "Doodle", "Raccoon toasting"),
    ("raccoon-kite", "Toffee", "Raccoon with a kite"),
    ("raccoon-paper-plane", "Clementine", "Raccoon with a paper plane"),
    ("raccoon-snowball", "Lumen", "Raccoon with a snowball"),
    ("raccoon-apple", "Pudding", "Raccoon with an apple"),
    ("raccoon-honey", "Tango", "Raccoon with honey"),
    ("raccoon-yarn", "Sesame", "Raccoon with yarn"),
    ("raccoon-gift", "Ferris", "Raccoon with a gift"),
    ("raccoon-cake", "Turnip", "Raccoon with cake"),
    ("raccoon-party", "Gizmo", "Raccoon party hat"),
    ("raccoon-crown", "Gus", "Raccoon with a crown"),
    ("raccoon-sunglasses", "Winnie", "Raccoon with sunglasses"),
    ("raccoon-bow-tie", "Juniper", "Raccoon in a bow tie"),
    ("raccoon-flower", "Rosie", "Raccoon with a flower"),
    ("raccoon-broom", "Olive", "Raccoon tidying"),
    ("raccoon-magnifier", "Pretzel", "Raccoon detective"),
    ("raccoon-pencil", "Truffle", "Raccoon with a pencil"),
    ("raccoon-books", "Wren", "Raccoon with books"),
    ("raccoon-bubble-tea", "Zephyr", "Raccoon with bubble tea"),
    ("raccoon-popcorn", "Sunny", "Raccoon with popcorn"),
    ("raccoon-taco", "Nugget", "Raccoon with a taco"),
    ("raccoon-noodles", "Socks", "Raccoon with noodles"),
    ("raccoon-sushi", "Crumpet", "Raccoon with sushi"),
    ("raccoon-dumpling", "Pepper", "Raccoon with a dumpling"),
    ("raccoon-burger", "Chester", "Raccoon with a burger"),
    ("raccoon-lollipop", "Taffy", "Raccoon with a lollipop"),
    ("raccoon-pumpkin", "Echo", "Raccoon with a pumpkin"),
    ("raccoon-leaves", "Waffles", "Raccoon in the leaves"),
    ("raccoon-mushroom", "Bubbles", "Raccoon with a mushroom"),
    ("raccoon-acorn", "Mabel", "Raccoon with an acorn"),
    ("raccoon-fish", "Ripley", "Raccoon with a fish"),
    ("raccoon-shell", "Bramble", "Raccoon with a shell"),
    ("raccoon-rubber-duck", "Remy", "Raccoon with a duck"),
    ("raccoon-bath", "Tilly", "Raccoon in a bath"),
    ("raccoon-scooter", "Ziggy", "Raccoon on a scooter"),
    ("raccoon-bike", "Scout", "Raccoon on a bike"),
    ("raccoon-cocoa", "Archie", "Raccoon with cocoa"),
    ("raccoon-wand", "Pumpkin", "Raccoon with a wand"),
    ("raccoon-dice", "Sprout", "Raccoon with dice"),
    ("raccoon-controller", "Mango", "Raccoon gaming"),
    ("raccoon-heart", "Pippin", "Raccoon with a heart"),
    ("raccoon-letter", "Pixel", "Raccoon with a letter"),
    ("raccoon-key", "Sage", "Raccoon with a key"),
    ("raccoon-lightbulb", "Poppy", "Raccoon with an idea"),
    ("raccoon-clock", "Noodle", "Raccoon with a clock"),
    ("raccoon-trophy", "Dot", "Raccoon with a trophy"),
    ("raccoon-medal", "Sorrel", "Raccoon with a medal"),
    ("raccoon-scarf", "Biscuit", "Raccoon in a scarf"),
    ("raccoon-watermelon", "Fennel", "Raccoon with watermelon"),
    ("raccoon-banana", "Fig", "Raccoon with a banana"),
    ("raccoon-bread", "Peanut", "Raccoon with bread"),
    ("raccoon-cheese", "Tumble", "Raccoon with cheese"),
    ("raccoon-candle", "Bodhi", "Raccoon with a candle"),
    ("raccoon-moon", "Barnaby", "Raccoon with the moon"),
    ("raccoon-star", "Muffin", "Raccoon with a star"),
    ("raccoon-plant", "Pip", "Raccoon with a plant"),
  ]

  /// v4's space things, as many as the raccoons, in assignment order, after the raccoons. Never reorder, add or remove.
  public static let space: [(key: String, name: String, description: String)] = [
    ("ringed-planet", "Bonbon", "Ringed planet"),
    ("flying-saucer", "Hazel", "Flying saucer"),
    ("satellite", "Otto", "Satellite"),
    ("space-helmet", "Maple", "Space helmet"),
    ("little-earth", "Kiwi", "Little Earth"),
    ("eclipse", "Lulu", "Eclipse"),
    ("night-mountain", "Marbles", "Moon over a mountain"),
    ("red-planet", "Pickles", "Red planet"),
    ("crescent-star", "Tofu", "Crescent moon with a glow"),
    ("galaxy", "Nacho", "Galaxy"),
    ("meteor", "Pebble", "Meteor"),
    ("orbits", "Pogo", "Little solar system"),
    ("ice-world", "Frosty", "Ice world"),
    ("lava-world", "Cinder", "Lava world"),
    ("banded-giant", "Jupe", "Banded giant"),
    ("planet-and-moon", "Tidbit", "Planet and its moon"),
    ("tilted-rings", "Halo", "Planet with upright rings"),
    ("desert-planet", "Dune", "Desert planet"),
    ("ocean-planet", "Splash", "Ocean planet"),
    ("jungle-planet", "Fern", "Jungle planet"),
    ("crystal-planet", "Gem", "Crystal planet"),
    ("cloudy-planet", "Puff", "Cloudy planet"),
    ("crossed-rings", "Loopy", "Planet with crossed rings"),
    ("ice-giant", "Teal", "Ice giant"),
    ("gray-moon", "Pumice", "Gray moon"),
    ("three-moons", "Trio", "Planet with three moons"),
    ("moon-flag", "Claim", "Moon with a flag"),
    ("blood-moon", "Ruby", "Blood moon"),
    ("volcano-moon", "Io", "Volcano moon"),
    ("dwarf-planet", "Plu", "Dwarf planet"),
    ("dust-storm", "Rusty", "Planet in a dust storm"),
    ("aurora-planet", "Glimmer", "Planet with auroras"),
    ("rogue-planet", "Shade", "Rogue planet"),
    ("planet-rise", "Dawnie", "Planet rising"),
    ("mars-hills", "Phobos", "Mars hill with two moons"),
    ("twin-planets", "Duo", "Twin planets"),
    ("tiny-system", "Cog", "Tiny planet system"),
    ("deep-blue-giant", "Nep", "Deep blue giant"),
    ("ringed-ice-dwarf", "Sleet", "Ringed ice dwarf"),
    ("black-hole", "Void", "Black hole"),
    ("violet-black-hole", "Plum", "Violet black hole"),
    ("snacking-black-hole", "Muncher", "Black hole eating a star"),
    ("nebula", "Wisp", "Nebula"),
    ("pink-galaxy", "Swirl", "Pink galaxy"),
    ("barred-galaxy", "Bar", "Barred galaxy"),
    ("star-map", "Atlasy", "Star map"),
    ("crescent-cloud", "Snooze", "Crescent moon and cloud"),
    ("quasar", "Zap", "Quasar"),
    ("wormhole", "Warp", "Wormhole"),
    ("supernova", "Blaze", "Supernova"),
    ("gas-pillars", "Spire", "Pillars of space gas"),
    ("space-station", "Dock", "Space station"),
    ("lunar-lander", "Eagle", "Lunar lander"),
    ("moon-buggy", "Rover", "Moon buggy"),
    ("space-capsule", "Pod", "Space capsule"),
    ("space-probe", "Probe", "Space probe"),
    ("radio-dish", "Ping", "Radio dish"),
    ("space-beacon", "Blinky", "Space beacon"),
    ("asteroid", "Rocky", "Asteroid"),
    ("mars-helicopter", "Whirly", "Mars helicopter"),
    ("moon-crater", "Dent", "Moon crater"),
    ("moon-base", "Igloo", "Moon base"),
    ("solar-sail", "Kite", "Solar sail"),
    ("wheel-station", "Spoke", "Wheel space station"),
    ("astronaut-tether", "Drift", "Astronaut on a tether"),
    ("astronaut", "Major", "Astronaut"),
    ("astronaut-waving", "Hiya", "Astronaut waving"),
    ("astronaut-flag", "Buzz", "Astronaut with a flag"),
    ("astronaut-jetpack", "Zoom", "Astronaut with a jetpack"),
    ("astronaut-upside-down", "Flip", "Astronaut upside down"),
    ("jetpack", "Thrust", "Jetpack"),
    ("mission-patch", "Patch", "Mission patch"),
    ("astronaut-moon", "Perch", "Astronaut on the moon"),
    ("astronaut-plant", "Sprig", "Astronaut with a plant"),
    ("astronaut-camera", "Snap", "Astronaut with a camera"),
    ("starry-helmet", "Starry", "Helmet with a starry visor"),
    ("earth-helmet", "Globe", "Helmet with Earth in its visor"),
    ("antenna-helmet", "Beep", "Helmet with an antenna"),
    ("sticker-helmet", "Solara", "Helmet with a sun sticker"),
    ("sunset-helmet", "Ember", "Helmet with a sunset visor"),
    ("moon-helmet", "Luno", "Helmet with a moon visor"),
  ]

  /// Every mascot, in assignment order: the raccoons, then the space things.
  public static let all = raccoons + space

  /// The keys of `all`, in its order.
  public static let keys: [String] = all.map(\.key)

  /// The fallback, and the first key ("Nibbles").
  public static let fallback = "raccoon-cookie"

  /// Whether `key` is one of the space things (they only get the night and space landscapes).
  public static func isSpace(_ key: String) -> Bool { space.contains { $0.key == key } }

  /// The key for `userID`.
  public static func key(for userID: String?) -> String { look(for: userID).mascot }

  /// The whole card for `userID`: its mascot, the landscape behind it, and the window's shape.
  public static func look(for userID: String?) -> MemberLook {
    guard let userID, !userID.isEmpty else { return MemberLook(mascot: fallback, landscape: .night, window: .arch) }
    let mascot = keys[pick("member-mascot-v4:", userID, keys.count)]
    let pool = MemberLandscape.pool(space: isSpace(mascot))
    return MemberLook(mascot: mascot, landscape: pool[pick("member-landscape-v4:", userID, pool.count)],
                      window: MemberWindow.allCases[pick("member-window-v4:", userID, MemberWindow.allCases.count)])
  }

  /// SHA-256 of `salt + id`, its first eight bytes big-endian, modulo `count`.
  private static func pick(_ salt: String, _ userID: String, _ count: Int) -> Int {
    let digest = SHA256.hash(data: Data((salt + userID).utf8))
    let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    return Int(value % UInt64(count))
  }

  /// The pet name for `key` ("Nibbles"); the key itself for one not in the list.
  public static func name(_ key: String) -> String { all.first { $0.key == key }?.name ?? key }

  /// The image's accessibility words for `key`: its name, then what it shows ("Nibbles, raccoon with a cookie").
  public static func accessibilityLabel(_ key: String) -> String {
    guard let mascot = all.first(where: { $0.key == key }) else { return key }
    return "\(mascot.name), \(mascot.description.prefix(1).lowercased())\(mascot.description.dropFirst())"
  }

  /// The asset name for `key` (`mascot.raccoon-cookie`).
  public static func assetName(_ key: String) -> String { "mascot.\(key)" }
}

/// One member card's look (`MemberMascot.look(for:)`): the same on Welcome, in Settings and in its picture.
public struct MemberLook: Hashable, Sendable {
  public var mascot: String
  public var landscape: MemberLandscape
  public var window: MemberWindow

  public init(mascot: String, landscape: MemberLandscape, window: MemberWindow) {
    self.mascot = mascot
    self.landscape = landscape
    self.window = window
  }
}

/// The 8-bit landscape behind the mascot, one of eight scenes, each a 108 × 97 picture drawn on a 2 pt grid without
/// smoothing (`Landscapes/landscape.<key>.imageset`). Never reorder: the order is v4's.
public enum MemberLandscape: String, CaseIterable, Sendable {
  case night, aurora, nebula, moon, deep, galaxy, sunset, dawn

  /// The ones a mascot may get: space things only the six night and space ones, raccoons all eight.
  public static func pool(space: Bool) -> [MemberLandscape] {
    space ? [.night, .aurora, .nebula, .moon, .deep, .galaxy] : allCases
  }

  /// The asset name (`landscape.night`).
  public var assetName: String { "landscape.\(rawValue)" }
}

/// The window's shape: an 8-bit arch drawn in 8 pt steps, or a ticket with notched corners. Never reorder: the order
/// is v4's.
public enum MemberWindow: String, CaseIterable, Sendable {
  case arch, ticket
}
