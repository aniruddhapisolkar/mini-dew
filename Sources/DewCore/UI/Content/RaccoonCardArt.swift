import CoreGraphics
import Foundation

/// The raccoon on the "No internet!" card: the game's own pixel art, the same rows and colors Catch the Raccoon draws
/// (`Sources/DewApp/Resources/CatchTheRaccoon.html`: its `SRC` parts put together by its `compose` calls into `SPR`, in
/// its `PAL` colors), lit as the game's title draws it (`spr(name, 'lit')`: an eye's `e` is dark, `0` its glint).
/// `RaccoonCardArtTests` runs the game's own sprite code and checks every row and color here equals it, so a change to
/// the game's raccoon fails that test until this file is made again from it.
public enum RaccoonCardArt {
  /// The game's frames the card uses, by the game's names: the run (three), the rummage (two) and up on its hind legs.
  public enum Frame: String, CaseIterable, Sendable {
    case run0 = "rac_run0", run1 = "rac_run1", run2 = "rac_run2"
    case dig0 = "rac_dig0", dig1 = "rac_dig1"
    case up0 = "rac_up0"
  }

  /// A frame's size in the game's pixels.
  public static func size(_ frame: Frame) -> (width: Int, height: Int) {
    let lines = rows[frame.rawValue] ?? []
    return (lines.map(\.count).max() ?? 0, lines.count)
  }

  /// A frame as an image, one image pixel a game pixel, clear where the game draws nothing (`.`); nil if its rows name a
  /// color the palette lacks. Scaled up with no smoothing (`magnificationFilter = .nearest`), as the game draws it.
  public static func image(_ frame: Frame) -> CGImage? {
    let lines = (rows[frame.rawValue] ?? []).map(Array.init)
    let (width, height) = size(frame)
    guard width > 0, height > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for (y, line) in lines.enumerated() {
      for (x, character) in line.enumerated() where character != "." {
        // Lit: the eye's shine is the dark of its pupil (the game's `spr`, `v === 'lit'`).
        guard let rgb = palette[character == "e" ? "k" : character] else { return nil }
        let i = (y * width + x) * 4
        bytes[i] = UInt8((rgb >> 16) & 0xFF)
        bytes[i + 1] = UInt8((rgb >> 8) & 0xFF)
        bytes[i + 2] = UInt8(rgb & 0xFF)
        bytes[i + 3] = 0xFF
      }
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                   decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  // Made from the game (its `PAL` and its composed `SPR` rows); `RaccoonCardArtTests` checks they still are its.

  /// The game's colors the frames use, `0xRRGGBB` (sRGB, as its `#rrggbb`).
  public static let palette: [Character: UInt32] = [
    "!": 0x1B1622,
    "&": 0xF4F2FA,
    "0": 0xF4FFF0,
    ":": 0x120D10,
    ";": 0x5E5B72,
    "?": 0x26202E,
    "I": 0x8A879E,
    "J": 0xC9C6D8,
    "^": 0xF28CA0,
    "k": 0x0F0C1D,
    "|": 0x3C3848,
  ]

  /// Each frame's rows, top to bottom: one character a pixel, a palette key or `.` for none.
  public static let rows: [String: [String]] = [
    "rac_run0": [
      "...............!!.....!!..",
      "..............!J;!!!!!;J!.",
      "..............!IJJJJJJJI!.",
      ".!!!!!!!!!!!!!JI&&&I&&&IJ!",
      "!&J||!IJJJJJJ!I????I????I!",
      "!JJ||!JJIIIII!??0e?I?0e??!",
      ".!!||!IIIIIII!J?::?&?::?J!",
      "...!!!IIIIIII!JJ&&:::&&JJ!",
      ".....!IIIIIIII!J&&&^&&&J!.",
      ".....!;;IIIIII;!!!!!!!!!..",
      ".....!!;;;;;;;;!!.........",
      "......!II!.....!II!.......",
      ".....!||!.......!||!......",
      ".....!!!.........!!!......",
    ],
    "rac_run1": [
      ".!!!!.....................",
      "!&JJJ!.........!!.....!!..",
      "!JJJJJ!.......!J;!!!!!;J!.",
      "!|||||!.......!IJJJJJJJI!.",
      "!|||||!!!!!!!!JI&&&I&&&IJ!",
      ".!JJJ!IJJJJJJ!I????I????I!",
      "..!JJ!JJIIIII!??0e?I?0e??!",
      "...!|!IIIIIII!J?::?&?::?J!",
      "....!!IIIIIII!JJ&&:::&&JJ!",
      ".....!IIIIIIII!J&&&^&&&J!.",
      ".....!;;IIIIII;!!!!!!!!!..",
      ".....!!;;;;;;;;!!.........",
      ".........!II!!II!.........",
      ".........!||!!||!.........",
      ".........!!!..!!!.........",
    ],
    "rac_run2": [
      "!&JJJ!.........!!.....!!..",
      "!JJJJJ!.......!J;!!!!!;J!.",
      "!|||||!.......!IJJJJJJJI!.",
      "!|||||!!!!!!!!JI&&&I&&&IJ!",
      ".!JJJ!IJJJJJJ!I????I????I!",
      "..!JJ!JJIIIII!??0e?I?0e??!",
      "...!|!IIIIIII!J?::?&?::?J!",
      "....!!IIIIIII!JJ&&:::&&JJ!",
      ".....!IIIIIIII!J&&&^&&&J!.",
      ".....!;;IIIIII;!!!!!!!!!..",
      ".....!!;;;;;;;;!!.........",
      "........!I!....!I!........",
      "........!|!....!|!........",
      "........!!!....!!!........",
    ],
    "rac_dig0": [
      "!&JJJ!.....................",
      "!JJJJJ!....................",
      "!|||||!....................",
      "!|||||!!!!!!!!!............",
      ".!JJJ!IJJJJJJII!!!.....!!..",
      "..!JJ!JJIIIIIII!J;!!!!!;J!.",
      "...!|!IIIIIIIII!IJJJJJJJI!.",
      "....!!IIIIIIII!JI&&&I&&&IJ!",
      ".....!IIIIIIII!I????I????I!",
      ".....!;;IIIIII!?????I?????!",
      ".....!!;;;;;;;!J?JJ?&?JJ?J!",
      "........!I!...!JJ&&:::&&JJ!",
      "........!|!....!J&&&&&&&J!.",
      "........!!!....!!!!!!!!!!..",
    ],
    "rac_dig1": [
      ".!!!!......................",
      "!&JJJ!.....................",
      "!JJJJJ!.........!!.....!!..",
      "!|||||!!!!!!!!!!J;!!!!!;J!.",
      "!||||!IJJJJJJII!IJJJJJJJI!.",
      ".!JJJ!JJIIIIII!JI&&&I&&&IJ!",
      "..!JJ!IIIIIIII!I????I????I!",
      "...!|!IIIIIIII!??0e?I?0e??!",
      "....!!IIIIIIII!J?::?&?::?J!",
      ".....!;;IIIIII!JJ&&:::&&JJ!",
      ".....!!;;;;;;;;!J&&&^&&&J!.",
      "........!I!....!!!!!!!!!!..",
      "........!|!....!|!.........",
      "........!!!....!!!.........",
    ],
    "rac_up0": [
      "!.!.!.............!.!.!",
      "!|||!.............!|||!",
      ".!|!...!!.....!!...!|!.",
      ".!I!..!J;!!!!!;J!..!I!.",
      ".!I!..!IJJJJJJJI!..!I!.",
      ".!I!.!JI&&&I&&&IJ!.!I!.",
      ".!I!.!I????I????I!.!I!.",
      ".!I!.!??0e?I?0e??!.!I!.",
      ".!I!.!J?::?&?::?J!.!I!.",
      ".!I!.!JJ&&:::&&JJ!.!I!.",
      ".!I!!.!J&&&^&&&J!.!!I!.",
      ".!II!!!!!!!!!!!!!!!II!.",
      "..!IIIIIJJJJJJJIIIII!..",
      "...!!!!IJJ&&&JJI!!!!...",
      "......!IJ&&&&&JI!......",
      "......!IJ&&&&&JI!......",
      ".!!!!!!IIJJJJJII!......",
      "!JJ||JJ!II!!!II!.......",
      "!JJ||JJ!||!.!||!.......",
      ".!!!!!!!!!!.!!!!.......",
    ],
  ]
}
