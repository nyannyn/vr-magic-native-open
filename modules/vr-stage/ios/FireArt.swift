import SceneKit
import UIKit

/// The fireball's look, drawn once in code: a near-white yellow core, a soft orange glow, red-orange flame
/// tongues licking upwards (tallest in the middle) and a faint grey smoke round the edge. An original effect;
/// the flames flicker by stretching a little every frame.
enum FireArt {
  static let art: (flame: UIImage, glow: UIImage, core: UIImage, smoke: UIImage) = (flame(), glow(), core(), smoke())
  static func warm() { DispatchQueue.global(qos: .utility).async { _ = art } }

  private static func draw(_ w: CGFloat, _ h: CGFloat, _ body: (CGContext) -> Void) -> UIImage {
    let f = UIGraphicsImageRendererFormat()
    f.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: f).image { body($0.cgContext) }
  }

  private static func radial(_ g: CGContext, _ c: CGPoint, _ r: CGFloat, _ stops: [(UIColor, CGFloat)]) {
    guard let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { $0.0.cgColor } as CFArray,
                                locations: stops.map { $0.1 }) else { return }
    g.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
  }

  /// flame tongues over a round base, in a 256 x 384 picture; the ball's middle is at (128, 270)
  static let size = CGSize(width: 256, height: 384)
  static let ballY: CGFloat = 270

  /// one flame outline: a round base with tongues rising from it, scaled by `k` around the ball's middle
  private static func flamePath(_ k: CGFloat) -> CGPath {
    let cx: CGFloat = 128, cy = ballY, r: CGFloat = 84 * k
    let p = CGMutablePath()
    // tongues: (x offset of the tip, tip height above the middle, width at the root)
    let tongues: [(CGFloat, CGFloat, CGFloat)] = [(-58, 125, 56), (-22, 210, 70), (18, 250, 74), (52, 165, 60), (78, 100, 44)]
    p.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: 0, endAngle: .pi, clockwise: false)
    // up the left side, then each tongue from left to right, then down to the start
    var x = cx - r
    for (dx, up, wide) in tongues {
      let tip = CGPoint(x: cx + dx * k, y: cy - up * k)
      let root = min(cx + r, cx + (dx + wide / 2) * k)
      p.addQuadCurve(to: tip, control: CGPoint(x: x + (tip.x - x) * 0.2, y: cy - up * k * 0.55))
      p.addQuadCurve(to: CGPoint(x: root, y: cy - r * 0.35), control: CGPoint(x: tip.x + 6 * k, y: cy - up * k * 0.45))
      x = root
    }
    p.addLine(to: CGPoint(x: cx + r, y: cy))
    p.closeSubpath()
    return p
  }

  private static func flame() -> UIImage {
    draw(size.width, size.height) { g in
      let layers: [(CGFloat, UIColor, CGFloat)] = [
        (1.0, UIColor(red: 0.95, green: 0.22, blue: 0.05, alpha: 0.8), 14),
        (0.82, UIColor(red: 1, green: 0.5, blue: 0.08, alpha: 0.95), 12),
        (0.6, UIColor(red: 1, green: 0.8, blue: 0.3, alpha: 1), 10),
        (0.38, UIColor(red: 1, green: 0.97, blue: 0.82, alpha: 1), 9),
      ]
      // each layer is drawn only as its blurred shadow (the shape itself lands off the picture), so the
      // flames are soft all over instead of hard bands
      let away: CGFloat = 2000
      for (k, col, blur) in layers + layers.prefix(2) { // the outer flames twice, so the tongues stay strong
        g.saveGState()
        g.setShadow(offset: CGSize(width: -away, height: 0), blur: blur, color: col.cgColor)
        g.translateBy(x: away, y: 0)
        g.setFillColor(col.cgColor)
        g.addPath(flamePath(k))
        g.fillPath()
        g.restoreGState()
      }
    }
  }

  private static func glow() -> UIImage {
    draw(256, 256) { g in
      radial(g, CGPoint(x: 128, y: 128), 128, [
        (UIColor(red: 1, green: 0.75, blue: 0.3, alpha: 0.7), 0), (UIColor(red: 1, green: 0.45, blue: 0.1, alpha: 0.35), 0.45),
        (UIColor(red: 1, green: 0.3, blue: 0.05, alpha: 0), 1)])
    }
  }

  private static func core() -> UIImage {
    draw(128, 128) { g in
      radial(g, CGPoint(x: 64, y: 64), 64, [
        (UIColor(white: 1, alpha: 1), 0), (UIColor(red: 1, green: 0.96, blue: 0.7, alpha: 1), 0.35),
        (UIColor(red: 1, green: 0.75, blue: 0.25, alpha: 0.5), 0.7), (UIColor(red: 1, green: 0.6, blue: 0.1, alpha: 0), 1)])
    }
  }

  private static func smoke() -> UIImage {
    draw(256, 256) { g in
      radial(g, CGPoint(x: 128, y: 128), 128, [
        (UIColor(white: 0.4, alpha: 0), 0), (UIColor(white: 0.4, alpha: 0), 0.5),
        (UIColor(white: 0.45, alpha: 0.28), 0.75), (UIColor(white: 0.45, alpha: 0), 1)])
    }
  }

  /// a fireball about `radius` meters round (its flames reach about 1.5 times higher), always facing you.
  /// `base` lifts its drawing order: her own fireballs are drawn after the hand sheet so her hand never covers them.
  /// The ball and the big flame are painted on (not added as light), so they still read over a bright hand.
  static func node(radius r: CGFloat = 0.09, base: Int = 0) -> SCNNode {
    let a = art
    let n = SCNNode()
    let face = SCNNode() // turns to face you, so the flames always rise up the view
    face.constraints = [SCNBillboardConstraint()]
    n.addChildNode(face)
    func plane(_ img: UIImage, w: CGFloat, h: CGFloat, y: CGFloat, add: Bool, order: Int) -> SCNNode {
      let p = SCNPlane(width: w, height: h)
      let m = SCNMaterial()
      m.lightingModel = .constant
      m.diffuse.contents = img
      m.blendMode = add ? .add : .alpha
      m.writesToDepthBuffer = false
      m.isDoubleSided = true
      p.materials = [m]
      let q = SCNNode(geometry: p)
      q.simdPosition = simd_float3(0, Float(y), 0)
      q.renderingOrder = base + order
      face.addChildNode(q)
      return q
    }
    // flame picture: the ball's middle sits ballY down a picture size.height tall, `fw` wide covers the ball
    let fw = r * 2 * 256 / 168, fh = fw * size.height / size.width
    let up = fh * (0.5 - ballY / size.height) * -1
    _ = plane(a.smoke, w: r * 4, h: r * 4, y: r * 0.6, add: false, order: 8)
    _ = plane(a.glow, w: r * 3.2, h: r * 3.2, y: 0, add: true, order: 9)
    let big = plane(a.flame, w: fw, h: fh, y: up, add: false, order: 10)
    let small = plane(a.flame, w: fw * 0.8, h: fh * 0.8, y: up * 0.8, add: true, order: 11)
    small.simdScale.x = -1 // mirrored, so the two sets of tongues don't line up
    _ = plane(a.core, w: r * 1.5, h: r * 1.5, y: 0, add: false, order: 12)
    // flicker: the flames stretch and sway a little, out of step with each other
    let t0 = Double.random(in: 0...10)
    n.runAction(.repeatForever(.customAction(duration: 1) { _, _ in
      let t = CACurrentMediaTime() + t0
      big.simdScale = simd_float3(Float(1 + 0.06 * sin(t * 13)), Float(1 + 0.12 * sin(t * 17 + 1)), 1)
      big.eulerAngles.z = Float(0.06 * sin(t * 9))
      small.simdScale = simd_float3(Float(-(1 + 0.08 * sin(t * 19 + 2))), Float(1 + 0.16 * sin(t * 23)), 1)
      small.eulerAngles.z = Float(0.08 * sin(t * 11 + 3))
    }))
    return n
  }
}
