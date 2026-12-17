import AppKit
import Foundation

/// What the browser shows when Apple's sign-in (in Safari) or Google's comes back to this Mac (`LoopbackSignIn`): the signed-out card's column (`SignInCard`: the logo,
/// a display line with the brand's three strokes, the card's text) on the card's color, with the intro's sunrise low in
/// the window. It's the listener's only answer (the listener stops right after), so the font and logo are in the page.
enum AppleReturnPage {
  /// The browser's tab, while the app finishes signing in. Not "you're in": the server hasn't seen the token yet.
  static var finishing: String { html(title: "Back to Dew", heading: "almost<br>home", spark: true, text: "Dew is finishing your sign-in.<br>You can close this tab.") }
  static var stopped: String { html(title: "Sign-in didn't finish", heading: "sign-in<br>stopped", spark: false, text: "Go back to Dew to try again,<br>or continue with email.") }

  private static let brandFontFace: String = {
    // The brand font when the build has it; without it the page's own stack falls back to the system font.
    guard let url = DewFont.fontURL(DewFont.brandFontResource),
          let data = try? Data(contentsOf: url) else { return "" }
    return "@font-face{font-family:BrandDisplay;font-weight:100 900;src:url(data:font/ttf;base64,\(data.base64EncodedString()))}"
  }()

  /// The logo's Light or Dark picture as a PNG data address: the app icon picked in Settings › App icon, as on the Dock
  /// (both follow the Mac's mode, as Safari's page does).
  static func logo(dark: Bool) -> String {
    guard let image = Bundle.dewCore.image(forResource: DewImage.logoName(DewImage.logoChoice)),
          let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return "" }
    var png: Data?
    appearance.performAsCurrentDrawingAppearance {
      png = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        .flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
    return png.map { "data:image/png;base64," + $0.base64EncodedString() } ?? ""
  }

  /// A catalog color for CSS, in the light or dark appearance: `color(display-p3 …)` for the P3 brand colors (as the app
  /// draws them), else `#RRGGBB`.
  static func css(_ color: BrandColor, dark: Bool = false) -> String {
    let c = color.rgba(dark: dark)
    guard color.isDisplayP3 else { return "#" + c.hex }
    func n(_ v: Double) -> String { String(format: "%.3f", v) }
    return "color(display-p3 \(n(c.r)) \(n(c.g)) \(n(c.b)))"
  }

  /// A spark stroke's fill: the sRGB numbers first, for a browser without `color(display-p3 …)` (Google's sign-in comes
  /// back in the default browser, which may be an old one), then the catalog color.
  static func cssFill(_ color: BrandColor) -> String {
    "background:#\(color.rgba(dark: false).hex);background:\(css(color));"
  }

  /// The script takes the token out of the address Safari remembers.
  private static func html(title: String, heading: String, spark: Bool, text: String) -> String {
    let light = logo(dark: false), dark = logo(dark: true)
    return """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>\(title)</title><link rel="icon" href="\(light)" media="(prefers-color-scheme:light)">
    <link rel="icon" href="\(dark)" media="(prefers-color-scheme:dark)"><script>history.replaceState(null, '', '/')</script>
    <style>\(brandFontFace)
    :root{color-scheme:light dark;--paper:\(css(.zero));--ink:rgba(0,0,0,.85);--soft:rgba(0,0,0,.6);
      --sun:radial-gradient(ellipse 62vmax 36vmax at 50% 112%,rgba(255,158,77,.95),rgba(255,115,102,.34) 50%,transparent)}
    @media (prefers-color-scheme:dark){:root{--paper:\(css(.zero, dark: true));--ink:rgba(255,255,255,.92);--soft:rgba(255,255,255,.6);
      --sun:radial-gradient(ellipse 62vmax 36vmax at 50% 112%,rgba(255,150,80,.82),rgba(255,77,112,.2) 50%,transparent)}}
    *{box-sizing:border-box;margin:0}
    body{min-height:100vh;display:grid;place-items:center;padding:34px;background:var(--paper);color:var(--ink);
      font:14px/1.45 -apple-system,BlinkMacSystemFont,sans-serif;-webkit-font-smoothing:antialiased}
    body::before{content:"";position:fixed;inset:0;background:var(--sun);pointer-events:none}
    main{position:relative;width:min(310px,100%)}
    .logo{display:flex;align-items:center;gap:7px;margin-bottom:44px;font:617 18px BrandDisplay,-apple-system,sans-serif}
    .logo picture{display:flex}.logo img{width:22px;height:22px}
    h1{position:relative;width:fit-content;margin-bottom:14px;font:767 50px/1.03 BrandDisplay,-apple-system,sans-serif}
    p{color:var(--soft)}
    .spark{position:absolute;top:0;right:0;width:.06em;height:.22em;translate:.22em -.08em}
    .spark i{position:absolute;left:50%;top:50%;width:.06em;border-radius:1em}
    .spark i:nth-child(1){height:.22em;\(cssFill(.fig))transform:translate(calc(-50% - .06em),calc(-50% - .04em)) rotate(10deg)}
    .spark i:nth-child(2){height:.2em;\(cssFill(.raspberry))transform:translate(calc(-50% + .06em),calc(-50% + .04em)) rotate(55deg)}
    .spark i:nth-child(3){height:.16em;\(cssFill(.mandarin))transform:translate(calc(-50% + .1em),calc(-50% + .2em)) rotate(95deg)}
    @media (prefers-reduced-motion:no-preference){
      /* motion: as designed — Safari's page after Sign in with Apple: the intro's sunrise */
      body::before{animation:rise 1.5s cubic-bezier(.2,.7,.2,1) both}
      .spark i{animation:pop .4s cubic-bezier(.3,1.5,.5,1) both}
      .spark i:nth-child(1){animation-delay:.45s}
      .spark i:nth-child(2){animation-delay:.57s}
      .spark i:nth-child(3){animation-delay:.69s}
    }
    @keyframes rise{from{opacity:0;transform:translateY(12vh)}}
    @keyframes pop{from{opacity:0;scale:.2}}
    </style></head>
    <body><main>
    <div class="logo"><picture><source srcset="\(dark)" media="(prefers-color-scheme:dark)"><img src="\(light)" alt=""></picture>Dew</div>
    <h1>\(heading)\(spark ? #"<span class="spark" aria-hidden="true"><i></i><i></i><i></i></span>"# : "")</h1>
    <p>\(text)</p>
    </main></body></html>
    """
  }
}
