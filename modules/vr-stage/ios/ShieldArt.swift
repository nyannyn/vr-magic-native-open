import UIKit

/// The shield's magic circle, drawn once in code: an original pattern of rings, an eight-point star and a band
/// of made-up runes, glowing blue and white. It comes in three layers so the rune band and the star can turn
/// opposite ways over a faint glowing disc.
enum ShieldArt {
  static let side: CGFloat = 768
  static let core = UIColor(red: 0.88, green: 0.95, blue: 1, alpha: 1)
  static let haze = UIColor(red: 0.44, green: 0.66, blue: 1, alpha: 1)

  /// built on first use; `warm()` builds it ahead of time off the main thread so the first shield doesn't stall
  static let art: (disc: UIImage, band: UIImage, star: UIImage) = (disc(), band(), star())
  static func warm() { DispatchQueue.global(qos: .utility).async { _ = art } }

  private static var c: CGPoint { CGPoint(x: side / 2, y: side / 2) }
  private static var R: CGFloat { side / 2 * 0.97 }

  private static func draw(_ body: (CGContext) -> Void) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { body($0.cgContext) }
  }

  /// strokes `path` as a white line with a blue glow around it
  private static func glowStroke(_ g: CGContext, _ path: CGPath, width: CGFloat) {
    g.saveGState()
    g.addPath(path)
    g.setLineWidth(width)
    g.setLineCap(.round)
    g.setLineJoin(.round)
    g.setStrokeColor(core.cgColor)
    g.setShadow(offset: .zero, blur: width * 3 + 6, color: haze.cgColor)
    g.strokePath()
    g.restoreGState()
  }

  private static func circle(_ r: CGFloat, at p: CGPoint? = nil) -> CGPath {
    let p = p ?? c
    return CGPath(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r), transform: nil)
  }

  private static func at(_ r: CGFloat, _ a: CGFloat) -> CGPoint { CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)) }

  /// the faint glowing surface, so it reads as a shield and not only lines
  private static func disc() -> UIImage {
    draw { g in
      let cols = [haze.withAlphaComponent(0.22).cgColor, haze.withAlphaComponent(0.12).cgColor,
                  haze.withAlphaComponent(0.3).cgColor, haze.withAlphaComponent(0).cgColor] as CFArray
      if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cols, locations: [0, 0.75, 0.95, 1]) {
        g.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: side / 2, options: [])
      }
    }
  }

  /// outer rings with a band of runes between them
  private static func band() -> UIImage {
    draw { g in
      glowStroke(g, circle(R), width: 6)
      glowStroke(g, circle(R * 0.93), width: 2.5)
      glowStroke(g, circle(R * 0.77), width: 2.5)
      // small ticks just inside the band
      let ticks = CGMutablePath()
      for i in 0..<72 {
        let a = CGFloat(i) / 72 * 2 * .pi
        ticks.move(to: at(R * 0.735, a)); ticks.addLine(to: at(R * (i % 6 == 0 ? 0.69 : 0.715), a))
      }
      glowStroke(g, ticks, width: 2)
      // the runes, standing on the inner ring and leaning out
      var seed: UInt32 = 2_718
      let count = 26
      let h = R * 0.115
      for i in 0..<count {
        let a = CGFloat(i) / CGFloat(count) * 2 * .pi
        g.saveGState()
        let p = at(R * 0.85, a)
        g.translateBy(x: p.x, y: p.y)
        g.rotate(by: a + .pi / 2)
        glowStroke(g, rune(&seed, height: h), width: 2.6)
        g.restoreGState()
      }
    }
  }

  /// an eight-point star with small circles on its points and an inner ring with a big rune in the middle
  private static func star() -> UIImage {
    draw { g in
      let r = R * 0.64
      for turn in [0, CGFloat.pi / 4] {
        let sq = CGMutablePath()
        for k in 0..<4 {
          let p = at(r, turn + CGFloat(k) * .pi / 2 - .pi / 2)
          if k == 0 { sq.move(to: p) } else { sq.addLine(to: p) }
        }
        sq.closeSubpath()
        glowStroke(g, sq, width: 3)
      }
      for k in 0..<8 { glowStroke(g, circle(R * 0.045, at: at(r, CGFloat(k) * .pi / 4 - .pi / 2)), width: 2) }
      glowStroke(g, circle(R * 0.47), width: 3)
      glowStroke(g, circle(R * 0.42), width: 1.5)
      // a triangle inside, pointing up, with three small rings at its corners
      let tri = CGMutablePath()
      for k in 0..<3 {
        let p = at(R * 0.42, CGFloat(k) * 2 * .pi / 3 - .pi / 2)
        if k == 0 { tri.move(to: p) } else { tri.addLine(to: p) }
      }
      tri.closeSubpath()
      glowStroke(g, tri, width: 2)
      glowStroke(g, circle(R * 0.13), width: 2.5)
      var seed: UInt32 = 1_618
      g.saveGState()
      g.translateBy(x: c.x, y: c.y + R * 0.09)
      glowStroke(g, rune(&seed, height: R * 0.18), width: 3)
      g.restoreGState()
    }
  }

  /// a made-up rune: three or four strokes between points of a small grid, sometimes with a dot.
  /// The origin is at the middle of its foot, and it grows upwards (negative y).
  private static func rune(_ seed: inout UInt32, height h: CGFloat) -> CGPath {
    func next(_ n: UInt32) -> Int {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      return Int((seed >> 16) % n)
    }
    let w = h * 0.62
    let pt = { (i: Int, j: Int) in CGPoint(x: (CGFloat(i) - 1) * w / 2, y: -CGFloat(j) * h / 2) }
    let path = CGMutablePath()
    // a spine on one side or in the middle, so each rune has a clear upright
    let sx = [0, 1, 2][next(3)]
    path.move(to: pt(sx, 0)); path.addLine(to: pt(sx, 2))
    var made = 0, tries = 0
    let want = 2 + next(2)
    while made < want && tries < 40 {
      tries += 1
      let a = (next(3), next(3))
      let b = (a.0 + [-1, 0, 1][next(3)], a.1 + [-1, 0, 1][next(3)])
      guard (0...2).contains(b.0), (0...2).contains(b.1), a != b else { continue }
      if a.0 == sx && b.0 == sx { continue } // already on the spine
      path.move(to: pt(a.0, a.1)); path.addLine(to: pt(b.0, b.1))
      made += 1
    }
    if next(3) == 0 {
      let d = pt(sx == 0 ? 2 : 0, 2)
      path.addEllipse(in: CGRect(x: d.x - h * 0.07, y: d.y - h * 0.07, width: h * 0.14, height: h * 0.14))
    }
    return path
  }
}
