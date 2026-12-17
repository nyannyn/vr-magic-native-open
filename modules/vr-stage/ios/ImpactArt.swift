import UIKit

/// Pictures for where her fireball hits the floor, a wall or a thing (asked 12-17): a charred burn mark with an
/// uneven edge and soot spray, cracks running out from the middle, and glowing embers along the cracks that cool
/// down over a few seconds. Our own design, drawn in code.
enum ImpactArt {
  static let size = CGSize(width: 384, height: 384)

  private static var made: (char: UIImage, embers: UIImage)?
  private static let lock = NSLock()
  static var art: (char: UIImage, embers: UIImage) {
    lock.lock(); defer { lock.unlock() }
    if let m = made { return m }
    let m = (drawChar(), drawEmbers())
    made = m
    return m
  }
  static func warm() { DispatchQueue.global(qos: .utility).async { _ = art } }

  private struct Rand {
    var s: UInt64
    mutating func next() -> CGFloat {
      s = s &* 6364136223846793005 &+ 1442695040888963407
      return CGFloat((s >> 33) & 0xFFFFFF) / CGFloat(0xFFFFFF)
    }
    mutating func range(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * next() }
  }

  /// the cracks: crooked lines from near the middle out to about the mark's edge, with a few side branches
  private static func cracks() -> [[CGPoint]] {
    var rnd = Rand(s: 1712)
    let c = CGPoint(x: size.width / 2, y: size.height / 2)
    var out: [[CGPoint]] = []
    let n = 9
    for i in 0..<n {
      var a = CGFloat(i) / CGFloat(n) * 2 * .pi + rnd.range(-0.2, 0.2)
      var p = CGPoint(x: c.x + cos(a) * 14, y: c.y + sin(a) * 14)
      var line = [p]
      let len = rnd.range(90, 160)
      var gone: CGFloat = 0
      while gone < len {
        let step = rnd.range(10, 22)
        a += rnd.range(-0.45, 0.45)
        p = CGPoint(x: p.x + cos(a) * step, y: p.y + sin(a) * step)
        line.append(p)
        gone += step
        if rnd.next() > 0.8 {
          // a short side branch
          var q = p
          var b = a + (rnd.next() > 0.5 ? 0.9 : -0.9)
          var branch = [q]
          for _ in 0..<3 {
            b += rnd.range(-0.3, 0.3)
            let st = rnd.range(8, 14)
            q = CGPoint(x: q.x + cos(b) * st, y: q.y + sin(b) * st)
            branch.append(q)
          }
          out.append(branch)
        }
      }
      out.append(line)
    }
    return out
  }

  private static func stroke(_ c: CGContext, _ lines: [[CGPoint]], width: CGFloat) {
    for l in lines {
      guard let f = l.first else { continue }
      c.move(to: f)
      for (i, p) in l.enumerated() where i > 0 { c.addLine(to: p) }
      c.setLineWidth(width)
      c.strokePath()
    }
  }

  private static func drawChar() -> UIImage {
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = false
    return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
      let c = ctx.cgContext
      let mid = CGPoint(x: size.width / 2, y: size.height / 2)
      let cs = CGColorSpaceCreateDeviceRGB()
      // a soft sooty halo, darkest in the middle
      let soot = CGGradient(colorsSpace: cs, colors: [UIColor(white: 0.03, alpha: 0.97).cgColor, UIColor(white: 0.06, alpha: 0.88).cgColor,
                                                      UIColor(white: 0.1, alpha: 0.5).cgColor, UIColor(white: 0.12, alpha: 0).cgColor] as CFArray,
                                locations: [0, 0.4, 0.7, 1])!
      c.drawRadialGradient(soot, startCenter: mid, startRadius: 0, endCenter: mid, endRadius: size.width * 0.48, options: [])
      // uneven blobs of soot spray around the edge
      var rnd = Rand(s: 99)
      for _ in 0..<70 {
        let a = rnd.range(0, 2 * .pi), r = rnd.range(60, 175)
        let s = rnd.range(4, 18)
        c.setFillColor(UIColor(white: 0.06, alpha: rnd.range(0.25, 0.6)).cgColor)
        c.fillEllipse(in: CGRect(x: mid.x + cos(a) * r - s / 2, y: mid.y + sin(a) * r - s / 2, width: s, height: s))
      }
      // a brownish scorched ring between the black middle and the soot
      c.setStrokeColor(UIColor(red: 0.35, green: 0.18, blue: 0.06, alpha: 0.45).cgColor)
      c.setLineWidth(14)
      c.strokeEllipse(in: CGRect(x: mid.x - 70, y: mid.y - 66, width: 140, height: 132))
      // the cracks, dark
      c.setStrokeColor(UIColor(white: 0.0, alpha: 0.95).cgColor)
      c.setLineCap(.round)
      c.setLineJoin(.round)
      stroke(c, cracks(), width: 5)
    }
  }

  /// glowing orange embers along the cracks and in the middle; drawn added on top of the char, fading as it cools
  private static func drawEmbers() -> UIImage {
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = false
    return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
      let c = ctx.cgContext
      let mid = CGPoint(x: size.width / 2, y: size.height / 2)
      let cs = CGColorSpaceCreateDeviceRGB()
      let hot = CGGradient(colorsSpace: cs, colors: [UIColor(red: 1, green: 0.85, blue: 0.4, alpha: 1).cgColor, UIColor(red: 1, green: 0.35, blue: 0.05, alpha: 0.7).cgColor,
                                                     UIColor(red: 0.8, green: 0.1, blue: 0, alpha: 0).cgColor] as CFArray, locations: [0, 0.35, 1])!
      c.drawRadialGradient(hot, startCenter: mid, startRadius: 0, endCenter: mid, endRadius: 60, options: [])
      c.setLineCap(.round)
      c.setLineJoin(.round)
      c.setStrokeColor(UIColor(red: 1, green: 0.4, blue: 0.05, alpha: 0.55).cgColor)
      stroke(c, cracks(), width: 9)
      c.setStrokeColor(UIColor(red: 1, green: 0.78, blue: 0.3, alpha: 0.95).cgColor)
      stroke(c, cracks(), width: 3)
      var rnd = Rand(s: 7)
      for _ in 0..<26 {
        let a = rnd.range(0, 2 * .pi), r = rnd.range(10, 80)
        let s = rnd.range(3, 7)
        c.setFillColor(UIColor(red: 1, green: rnd.range(0.5, 0.85), blue: 0.2, alpha: 0.9).cgColor)
        c.fillEllipse(in: CGRect(x: mid.x + cos(a) * r - s / 2, y: mid.y + sin(a) * r - s / 2, width: s, height: s))
      }
    }
  }
}
