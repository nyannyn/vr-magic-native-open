import UIKit

/// Pictures for the practice monster (asked 12-17): a big fried chicken cutlet with coarse golden breading and a
/// little pepper, and a plain white paper bag for its lower half. Drawn here in code, an original design: the bag
/// carries only a simple pattern of our own, no shop's logo or writing.
enum CutletArt {
  /// the cutlet's golden brown on screen, for the phone's "can the eyes see it" check and the Mac test
  static func isGold(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
    r > 150 && g >= 80 && g <= 200 && b < 110 && Int(r) - Int(b) > 90
  }

  /// picture size; the cutlet fills most of it with an uneven outline
  static let size = CGSize(width: 512, height: 420)
  static let bagSize = CGSize(width: 512, height: 300)

  private static var made: (front: UIImage, back: UIImage, bag: UIImage)?
  private static let lock = NSLock()
  static var art: (front: UIImage, back: UIImage, bag: UIImage) {
    lock.lock(); defer { lock.unlock() }
    if let m = made { return m }
    let m = (draw(back: false), draw(back: true), drawBag())
    made = m
    return m
  }
  /// build the pictures off the main thread, so the first monster does not stall the game
  static func warm() { DispatchQueue.global(qos: .utility).async { _ = art } }

  /// a small fixed random sequence, so the cutlet looks the same every time
  private struct Rand {
    var s: UInt64
    mutating func next() -> CGFloat {
      s = s &* 6364136223846793005 &+ 1442695040888963407
      return CGFloat((s >> 33) & 0xFFFFFF) / CGFloat(0xFFFFFF)
    }
    mutating func range(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * next() }
  }

  /// the cutlet's uneven outline, around the middle of the picture
  static func outline(in r: CGRect) -> UIBezierPath {
    var rnd = Rand(s: 20261217)
    let n = 22
    var pts: [CGPoint] = []
    for i in 0..<n {
      let a = CGFloat(i) / CGFloat(n) * 2 * .pi
      // a bit wider on one side and a dent near the top, like a real piece of meat
      var k = rnd.range(0.88, 1.04)
      if i == 4 || i == 5 { k *= 0.9 }
      if i == 14 { k *= 1.06 }
      let rx: CGFloat = r.width / 2 * k
      var ry: CGFloat = r.height / 2 * k
      if a > .pi { ry *= 0.95 }
      pts.append(CGPoint(x: r.midX + cos(a) * rx, y: r.midY + sin(a) * ry))
    }
    let p = UIBezierPath()
    func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
    p.move(to: mid(pts[n - 1], pts[0]))
    for i in 0..<n { p.addQuadCurve(to: mid(pts[i], pts[(i + 1) % n]), controlPoint: pts[i]) }
    p.close()
    return p
  }

  private static func draw(back: Bool) -> UIImage {
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = false
    return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
      let c = ctx.cgContext
      let body = outline(in: CGRect(x: 18, y: 18, width: size.width - 36, height: size.height - 36))
      c.saveGState()
      body.addClip()
      // golden fried colour, lighter in the middle
      let cs = CGColorSpaceCreateDeviceRGB()
      let mid = back ? UIColor(red: 0.72, green: 0.45, blue: 0.16, alpha: 1) : UIColor(red: 0.95, green: 0.69, blue: 0.3, alpha: 1)
      let edge = back ? UIColor(red: 0.5, green: 0.28, blue: 0.09, alpha: 1) : UIColor(red: 0.78, green: 0.47, blue: 0.15, alpha: 1)
      let g = CGGradient(colorsSpace: cs, colors: [mid.cgColor, edge.cgColor] as CFArray, locations: [0, 1])!
      c.drawRadialGradient(g, startCenter: CGPoint(x: size.width * 0.45, y: size.height * 0.42), startRadius: 0,
                           endCenter: CGPoint(x: size.width / 2, y: size.height / 2), endRadius: size.width * 0.52, options: [.drawsAfterEndLocation])
      // coarse breading: many small lumps, each with a light top and a dark underside
      var rnd = Rand(s: back ? 77 : 1217)
      for _ in 0..<(back ? 260 : 900) {
        let x = rnd.range(0, size.width), y = rnd.range(0, size.height)
        let r = rnd.range(3, 11)
        let shade = rnd.next()
        let lump = CGRect(x: x - r, y: y - r * 0.8, width: r * 2, height: r * 1.6)
        c.setFillColor(UIColor(red: 0.45, green: 0.24, blue: 0.06, alpha: back ? 0.35 : 0.45).cgColor)
        c.fillEllipse(in: lump.offsetBy(dx: 1.5, dy: 2.5))
        let light = 0.8 + shade * 0.2
        let gr: CGFloat = (0.55 + shade * 0.25) * light, bl: CGFloat = 0.2 + shade * 0.15
        c.setFillColor(UIColor(red: light, green: gr, blue: bl, alpha: back ? 0.6 : 0.9).cgColor)
        c.fillEllipse(in: lump)
        if !back && shade > 0.75 {
          c.setFillColor(UIColor(red: 1, green: 0.93, blue: 0.7, alpha: 0.7).cgColor)
          c.fillEllipse(in: CGRect(x: x - r * 0.4, y: y - r * 0.55, width: r * 0.6, height: r * 0.45))
        }
      }
      if !back {
        // a light dusting of red-brown pepper
        for _ in 0..<170 {
          let x = rnd.range(30, size.width - 30), y = rnd.range(30, size.height - 30)
          let r = rnd.range(1.2, 3)
          c.setFillColor(UIColor(red: rnd.range(0.55, 0.75), green: 0.16, blue: 0.08, alpha: 0.85).cgColor)
          c.fillEllipse(in: CGRect(x: x, y: y, width: r, height: r))
        }
      }
      c.restoreGState()
      // a darker crisp rim
      c.addPath(body.cgPath)
      c.setStrokeColor(UIColor(red: 0.55, green: 0.3, blue: 0.08, alpha: 0.9).cgColor)
      c.setLineWidth(7)
      c.strokePath()
    }
  }

  /// a plain white paper bag, crumpled at the top edge, with a simple pattern of our own (a dotted band and a small
  /// steam swirl) and a grease spot; no logo, no writing
  private static func drawBag() -> UIImage {
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    fmt.opaque = false
    let s = bagSize
    return UIGraphicsImageRenderer(size: s, format: fmt).image { ctx in
      let c = ctx.cgContext
      var rnd = Rand(s: 905)
      // the bag's outline: a jagged torn top, slightly wider at the bottom
      let p = UIBezierPath()
      let top: CGFloat = 26
      p.move(to: CGPoint(x: 20, y: top))
      var x: CGFloat = 20
      var up = true
      while x < s.width - 20 {
        x = min(s.width - 20, x + rnd.range(18, 34))
        p.addLine(to: CGPoint(x: x, y: up ? top - rnd.range(8, 22) : top + rnd.range(0, 8)))
        up.toggle()
      }
      p.addLine(to: CGPoint(x: s.width - 8, y: s.height - 6))
      p.addLine(to: CGPoint(x: 8, y: s.height - 6))
      p.close()
      c.saveGState()
      p.addClip()
      let cs = CGColorSpaceCreateDeviceRGB()
      let g = CGGradient(colorsSpace: cs, colors: [UIColor(white: 0.99, alpha: 1).cgColor, UIColor(red: 0.9, green: 0.89, blue: 0.86, alpha: 1).cgColor] as CFArray,
                         locations: [0, 1])!
      c.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: s.height), options: [])
      // soft folds and creases
      for i in 0..<7 {
        let fx = 40 + CGFloat(i) * 68 + rnd.range(-10, 10)
        c.setStrokeColor(UIColor(white: 0.7, alpha: 0.35).cgColor)
        c.setLineWidth(rnd.range(2, 5))
        c.move(to: CGPoint(x: fx, y: top))
        c.addLine(to: CGPoint(x: fx + rnd.range(-14, 14), y: s.height))
        c.strokePath()
      }
      // our own simple pattern: a band of small pale blue dots and a little steam swirl
      c.setFillColor(UIColor(red: 0.55, green: 0.7, blue: 0.86, alpha: 0.8).cgColor)
      var dx: CGFloat = 36
      while dx < s.width - 30 {
        c.fillEllipse(in: CGRect(x: dx, y: s.height * 0.62, width: 10, height: 10))
        dx += 26
      }
      c.setStrokeColor(UIColor(red: 0.55, green: 0.7, blue: 0.86, alpha: 0.8).cgColor)
      c.setLineWidth(5)
      c.setLineCap(.round)
      for k in 0..<3 {
        let bx = s.width / 2 - 36 + CGFloat(k) * 36
        c.move(to: CGPoint(x: bx, y: s.height * 0.5))
        c.addCurve(to: CGPoint(x: bx, y: s.height * 0.3), control1: CGPoint(x: bx + 14, y: s.height * 0.44), control2: CGPoint(x: bx - 14, y: s.height * 0.36))
        c.strokePath()
      }
      // a grease spot
      c.setFillColor(UIColor(red: 0.85, green: 0.72, blue: 0.45, alpha: 0.35).cgColor)
      c.fillEllipse(in: CGRect(x: s.width * 0.68, y: s.height * 0.72, width: 52, height: 38))
      c.restoreGState()
      c.addPath(p.cgPath)
      c.setStrokeColor(UIColor(white: 0.72, alpha: 1).cgColor)
      c.setLineWidth(4)
      c.strokePath()
    }
  }
}
