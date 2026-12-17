import AppKit
import QuartzCore

/// A perf run's proof of what it drew: with `--dew-glass-census=<file>`, every
/// backdrop layer in every Dew window (its filters, sample scale, size in pixels, group, whether it's on) and the arm, written as one JSON line
/// 3, 8 and 15 s after launch and every 30 s after, so a perf result can show its arm is what its name says and how many pixels
/// WindowServer was asked to sample. The lab's only (`make build GLASS=lab`, with `--dew-glass-census=<file>` or
/// `DEW_GLASS_CENSUS`): the product reads no switch.
///
/// For a per-move census a line is also written on `SIGUSR1`, labeled with the text in
/// `<file>.label` if there is one, and each backdrop says whether it can be seen: hidden (itself or a layer above it),
/// its opacity down the tree, its frame in the window cut by every clipping layer above it, the share of it inside the
/// window, and the first opaque layer drawn over all of it (class names and numbers only).
@MainActor
public enum MaxGlassCensus {
  private static var signalSource: DispatchSourceSignal?

  /// Started by the lab only (AppDelegate); its switch is read through `MaxGlass.value`, so the product, which reads no
  /// switch, never starts it even if asked.
  public static func startIfAsked() {
    guard let path = MaxGlass.value("--dew-glass-census="), !path.isEmpty else { return }
    let url = URL(fileURLWithPath: String(path))
    for delay in [3.0, 8.0, 15.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { write(to: url) } }
    Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in MainActor.assumeIsolated { write(to: url) } }
    signal(SIGUSR1, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    source.setEventHandler {
      MainActor.assumeIsolated {
        let label = (try? String(contentsOf: url.appendingPathExtension("label"), encoding: .utf8))?
          .trimmingCharacters(in: .whitespacesAndNewlines)
        write(to: url, label: label)
      }
    }
    source.resume()
    signalSource = source
  }

  /// One layer of the walk, in drawing order (a layer's sublayers draw over it, later siblings over earlier ones).
  private struct Seen {
    let layer: CALayer
    let depth: Int
    /// Its frame in the window's top layer, cut by every `masksToBounds` layer above it (nil: nothing left).
    let visibleFrame: CGRect?
    let hidden: Bool
    let opacity: Float
    /// The index in drawing order where its own subtree ends (exclusive).
    var subtreeEnd = 0
  }

  static func write(to url: URL, label: String? = nil) {
    var layers: [[String: Any]] = []
    var sampled = 0.0
    var visibleSampled = 0.0
    var walked = 0
    var kinds: [String: Int] = [:]   // glass-like layer classes seen (backdrop, SDF, portal), to check the walk sees them
    var windowInfo: [[String: Any]] = []
    for window in NSApp.windows where window.isVisible {
      guard let top = window.contentView?.superview?.layer ?? window.contentView?.layer else { continue }
      let backing = window.backingScaleFactor
      let onScreen = window.occlusionState.contains(.visible)
      windowInfo.append(["window": window.windowNumber, "class": String(describing: type(of: window)),
                         "points": [Double(window.frame.width), Double(window.frame.height)],
                         "opaque": window.isOpaque, "alpha": Double(window.alphaValue), "occlusionVisible": onScreen,
                         "level": window.level.rawValue])
      var order: [Seen] = []
      collect(top, top: top, depth: 0, clip: top.bounds, hidden: false, opacity: 1, into: &order, walked: &walked, kinds: &kinds)
      for (index, seen) in order.enumerated() where seen.layer.responds(to: NSSelectorFromString("setWindowServerAware:")) {
        let layer = seen.layer
        let scale = (layer.value(forKey: "scale") as? Double) ?? 1
        let enabled = (layer.value(forKey: "enabled") as? Bool) ?? true
        let size = layer.bounds.size
        let pixels = Double(size.width * size.height * backing * backing) * scale * scale
        if enabled { sampled += pixels }
        let area = Double(size.width * size.height)
        let inside = seen.visibleFrame.map { Double($0.width * $0.height) } ?? 0
        let share = area > 0 ? min(1, inside / area) : 0
        let cover = seen.visibleFrame.flatMap { frame in coveredBy(index, frame: frame, order: order) }
        let visible = enabled && !seen.hidden && seen.opacity > 0.001 && share > 0 && cover == nil && onScreen
        if visible { visibleSampled += pixels * share }
        var entry: [String: Any] = [
          "window": window.windowNumber,
          "filters": (layer.filters ?? []).map { String(describing: $0) },
          "scale": scale,
          "points": [Double(size.width), Double(size.height)],
          "sampledPixels": Int(pixels),
          "group": (layer.value(forKey: "groupName") as? String) ?? "",
          "enabled": enabled,
          "windowServerAware": (layer.value(forKey: "windowServerAware") as? Bool) ?? false,
          "owner": owner(of: layer),
          "hidden": seen.hidden,
          "opacity": Double(seen.opacity),
          "onScreenShare": (share * 1000).rounded() / 1000,
          "visible": visible,
        ]
        if let frame = seen.visibleFrame {
          entry["frameInWindow"] = [frame.minX, frame.minY, frame.width, frame.height].map { Double(Int($0)) }
        }
        if let cover { entry["coveredBy"] = cover }
        layers.append(entry)
      }
    }
    var line: [String: Any] = ["time": Date().timeIntervalSince1970, "arm": arm, "backdrops": layers.count,
                               "sampledPixels": Int(sampled), "visibleSampledPixels": Int(visibleSampled),
                               "walkedLayers": walked, "kinds": kinds,
                               "windows": NSApp.windows.filter(\.isVisible).map { "\($0.windowNumber) \(Int($0.frame.width))x\(Int($0.frame.height)) \(type(of: $0))" },
                               "windowInfo": windowInfo, "layers": layers]
    if let label { line["label"] = label }
    guard let data = try? JSONSerialization.data(withJSONObject: line) else { return }
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    handle.seekToEndOfFile()
    handle.write(data + Data("\n".utf8))
    try? handle.close()
  }

  private static var arm: String {
    MaxGlass.arm
  }

  private static func collect(_ layer: CALayer, top: CALayer, depth: Int, clip: CGRect?, hidden: Bool, opacity: Float,
                              into order: inout [Seen], walked: inout Int, kinds: inout [String: Int]) {
    walked += 1
    let name = NSStringFromClass(type(of: layer))
    if name.contains("Backdrop") || name.contains("SDF") || name.contains("Portal") || name.contains("Glass") { kinds[name, default: 0] += 1 }
    let isHidden = hidden || layer.isHidden
    let alpha = opacity * layer.opacity
    let frame = layer === top ? layer.bounds : layer.convert(layer.bounds, to: top)
    let cut = clip.flatMap { c -> CGRect? in let r = c.intersection(frame); return r.isNull || r.isEmpty ? nil : r }
    let index = order.count
    order.append(Seen(layer: layer, depth: depth, visibleFrame: cut, hidden: isHidden, opacity: alpha))
    let childClip = layer.masksToBounds ? cut : clip
    for sublayer in layer.sublayers ?? [] {
      collect(sublayer, top: top, depth: depth + 1, clip: childClip, hidden: isHidden, opacity: alpha,
              into: &order, walked: &walked, kinds: &kinds)
    }
    order[index].subtreeEnd = order.count
    if let mask = layer.mask { walked += 1; _ = mask }
  }

  /// The first layer drawn after `index` (outside its own subtree), opaque, fully shown and covering all of `frame`.
  private static func coveredBy(_ index: Int, frame: CGRect, order: [Seen]) -> String? {
    let end = order[index].subtreeEnd
    guard end < order.count else { return nil }
    for later in order[end...] where !later.hidden && later.opacity >= 0.999 {
      guard let over = later.visibleFrame, over.contains(frame.insetBy(dx: 0.5, dy: 0.5)) else { continue }
      let layer = later.layer
      let solidColor = layer.backgroundColor.map { $0.alpha >= 0.999 } ?? false
      guard layer.isOpaque || solidColor, layer.cornerRadius == 0 || !layer.masksToBounds, layer.mask == nil else { continue }
      return "\(NSStringFromClass(type(of: layer))) \(owner(of: layer))"
    }
    return nil
  }

  /// The nearest view drawing this layer (its class, and its superviews' up to three).
  private static func owner(of layer: CALayer) -> String {
    var current: CALayer? = layer
    while let l = current {
      if let view = l.delegate as? NSView {
        var names = [String(describing: type(of: view))]
        var up = view.superview
        while let v = up, names.count < 4 { names.append(String(describing: type(of: v))); up = v.superview }
        return names.joined(separator: "<")
      }
      current = l.superlayer
    }
    return "?"
  }
}
