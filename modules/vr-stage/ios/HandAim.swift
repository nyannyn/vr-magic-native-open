import CoreGraphics
import simd

/// What the hands are doing in one camera picture, already turned into world positions by the view.
struct HandIntent {
  /// pointing index finger: from the fingertip, along the finger
  var aim: (from: simd_float3, dir: simd_float3)?
  /// the finger points at the target as it looks on screen, so `aim.dir` goes straight to it
  var lockedOn = false
  /// the fingertip and the finger's direction in the picture (direction in picture heights), for the test and the log
  var fingerPic: (tip: CGPoint, dir: CGPoint)?
  var fist = false
  var fistAt: simd_float3?
  var palm = false
  /// the main hand (not a pointing one): middle of the palm in the picture (picture heights across, 0...1 down),
  /// its size (wrist to middle knuckle, picture heights) and where it is in the world at arm's length; for throws
  var handPic: CGPoint?
  var handSize: CGFloat = 0
  var handAt: simd_float3?
  /// the open hand: middle of all its points (wrist to fingertips) in the picture (0...1, top left), that point
  /// in the world at arm's length, and a point at the hand's edge (as far out as its farthest point), for the shield
  var palmPic: CGPoint?
  var palmAt: simd_float3?
  var palmEdgeAt: simd_float3?

  /// the same hand moved along with the camera: `m` takes the camera of the picture to the camera now
  /// (the hand is held still in front of her face, so it moves with her head)
  func moved(by m: simd_float4x4) -> HandIntent {
    func p(_ v: simd_float3?) -> simd_float3? { v.map { simd_make_float3(m * simd_float4($0, 1)) } }
    var h = self
    if let a = aim { h.aim = (p(a.from)!, simd_normalize(simd_make_float3(m * simd_float4(a.dir, 0)))) }
    h.fistAt = p(fistAt); h.handAt = p(handAt); h.palmAt = p(palmAt); h.palmEdgeAt = p(palmEdgeAt)
    return h
  }

  /// When the camera of the picture and the camera now disagree a lot (ARKit's tracking jumped, or she turned
  /// fast), the hand's world points from the picture are put where the hand is now, in front of the camera.
  /// A laser aimed more than `aimMaxDeg` away from where she looks is dropped: it can only come from a bad picture
  /// (her 0.1.0 (24) log: the beam started 3 m away and went backwards into the sky after the floor jumped).
  static let jumpMeters: Float = 0.2, jumpDeg: Float = 25, aimMaxDeg: Float = 75
  static func settle(_ h: HandIntent, pictureCam: simd_float4x4, cam: simd_float4x4, tracked: Bool)
    -> (intent: HandIntent, moved: Float, turned: Float, reanchored: Bool, aimDropped: Float?) {
    let m = cam * pictureCam.inverse
    let moved = simd_length(simd_make_float3(m.columns.3))
    let f0 = -simd_normalize(simd_make_float3(pictureCam.columns.2)), f1 = -simd_normalize(simd_make_float3(cam.columns.2))
    let turned = acos(max(-1, min(1, simd_dot(f0, f1)))) * 180 / .pi
    var out = h
    let re = !tracked || moved > jumpMeters || turned > jumpDeg
    if re { out = h.moved(by: m) }
    var dropped: Float?
    if let a = out.aim {
      let deg = acos(max(-1, min(1, simd_dot(simd_normalize(a.dir), f1)))) * 180 / .pi
      // a fingertip is always within arm's length of the camera
      let far = simd_distance(a.from, simd_make_float3(cam.columns.3)) > 1.2
      if deg > aimMaxDeg || far { out.aim = nil; out.lockedOn = false; dropped = far ? -1 : deg }
    }
    return (out, moved, turned, re, dropped)
  }
}

/// Turns hands seen in the camera picture into what the game needs, in world positions.
/// `world(p, depth)` gives the point `depth` meters from the camera, seen at picture point `p` (0...1, top left).
/// Shared by the app and the Mac test.
enum HandAim {
  /// The finger's direction in depth cannot be read from a flat picture, so the beam is aimed the way it looks:
  /// it always lies on the line of the finger as seen in the picture (that is what you see through the lenses).
  /// It snaps to the target only when that line already passes over the target, give or take a little:
  /// within `lockAngle`, or closer to the line than `lockSlack` times the target's size on screen.
  static let lockAngle: CGFloat = 8 * .pi / 180
  static let lockSlack: CGFloat = 1.4
  /// also locked when the target is seen right behind the fingertip (within this many target radii)
  static let tipSlack: CGFloat = 2.5
  /// the beam starts at the fingertip, this far from the camera (an arm's length in a headset)
  static let tipDepth: Float = 0.45

  /// `target`: the target's centre in picture points and in the world, and its radius in picture height units.
  /// `eye`: the camera position. A finger pointing at something ahead is seen end on and looks as if it points
  /// up, so its picture line alone sent the beam up and to the side (0.1.0 (15)). The beam now goes the way
  /// you aim over your finger, from the eye through the fingertip, turned toward the finger's line only as
  /// much as the finger is seen side on (a finger pointing sideways shows its full length).
  static func intent(_ found: [Hand], forward f: simd_float3, eye: simd_float3? = nil,
                     target: (pic: CGPoint, world: simd_float3, picRadius: CGFloat)? = nil,
                     world: (CGPoint, Float) -> simd_float3) -> HandIntent {
    var intent = HandIntent()
    if let h = found.first(where: { $0.isPointing }), let tip = h.p(.indexTip), let mcp = h.p(.indexMCP), let wrist = h.p(.wrist) {
      let a = h.aspect
      // the finger's line in the picture, measured in picture heights so x and y count the same
      let pip = h.p(.indexPIP) ?? mcp
      let base = CGPoint(x: (mcp.x + pip.x) / 2, y: (mcp.y + pip.y) / 2)
      let vx = (tip.x - base.x) * a, vy = tip.y - base.y
      let len = hypot(vx, vy)
      let mid = h.p(.middleMCP) ?? mcp
      let palm = max(0.02, hypot((mid.x - wrist.x) * a, mid.y - wrist.y))
      guard len > 0.004 else { return rest(found, world: world) }
      let ux = vx / len, uy = vy / len
      // a short finger in the picture points away from you, so the far point goes deeper
      let flat = min(1, len / (palm * 0.65))
      let away = Float(sqrt(max(0, 1 - flat * flat)))
      let reach = max(0.06, palm * 1.5)
      let ext = CGPoint(x: tip.x + ux * reach / a, y: tip.y + uy * reach)
      let from = world(tip, tipDepth)
      // every point of the beam is seen on the finger's line, because both ends are on camera rays through it.
      // To keep it going away from you, the far end is pushed deeper along its own ray, never bent toward the middle.
      var depth: Float = tipDepth + 0.25 + 1.2 * away
      var dir = simd_normalize(world(ext, depth) - from)
      var tries = 0
      while simd_dot(dir, f) < 0.35 && tries < 8 {
        depth *= 1.8
        dir = simd_normalize(world(ext, depth) - from)
        tries += 1
      }
      if let eye = eye {
        // over the finger: straight away from the eye through the tip; side on: along the finger's line
        let over = simd_normalize(from - eye)
        let side = Float(max(0, (flat - 0.6) / 0.4))
        let w = max(0.08, side * side)
        dir = simd_normalize(over * (1 - w) + dir * w)
      }
      if let tg = target {
        let wx = (tg.pic.x - tip.x) * a, wy = tg.pic.y - tip.y
        let along = wx * ux + wy * uy
        let side = abs(wx * uy - wy * ux)
        let wl = hypot(wx, wy)
        let angle = wl > 0 ? acos(max(-1, min(1, along / wl))) : 0
        if (along > 0 && (angle < lockAngle || side < tg.picRadius * lockSlack)) || (eye != nil && wl < tg.picRadius * tipSlack) {
          dir = simd_normalize(tg.world - from)
          intent.lockedOn = true
        }
      }
      intent.aim = (from: from, dir: dir)
      intent.fingerPic = (tip: tip, dir: CGPoint(x: ux, y: uy))
    }
    let r = rest(found, world: world)
    intent.fist = r.fist
    intent.fistAt = r.fistAt
    intent.palm = r.palm
    intent.handPic = r.handPic
    intent.handSize = r.handSize
    intent.handAt = r.handAt
    intent.palmPic = r.palmPic
    intent.palmAt = r.palmAt
    intent.palmEdgeAt = r.palmEdgeAt
    return intent
  }

  private static func rest(_ found: [Hand], world: (CGPoint, Float) -> simd_float3) -> HandIntent {
    var intent = HandIntent()
    if let h = found.first(where: { $0.isFist }) {
      intent.fist = true
      if let w = h.p(.middleMCP) ?? h.p(.wrist) { intent.fistAt = world(w, tipDepth) }
    }
    intent.palm = found.contains(where: { $0.isOpenPalm })
    if let h = found.first(where: { $0.isFist }) ?? found.first(where: { !$0.isPointing }),
       let w = h.p(.wrist), let m = h.p(.middleMCP) {
      let a = h.aspect
      let mid = CGPoint(x: (w.x + m.x) / 2, y: (w.y + m.y) / 2)
      intent.handPic = CGPoint(x: mid.x * a, y: mid.y)
      intent.handSize = hypot((m.x - w.x) * a, m.y - w.y)
      intent.handAt = world(mid, tipDepth)
    }
    if let h = found.first(where: { $0.isOpenPalm }), !h.pts.isEmpty {
      let xs = h.pts.values.map { $0.x }, ys = h.pts.values.map { $0.y }
      let box = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
      // the shield is held up by the palm, so centre it on the palm (wrist and knuckles), leaning a little
      // towards the fingers so it still covers the whole hand
      let base = [Hand.Joint.wrist, .indexMCP, .middleMCP, .ringMCP, .littleMCP].compactMap { h.p($0) }
      var c = box
      if base.count >= 3 {
        let px = base.map { $0.x }.reduce(0, +) / CGFloat(base.count)
        let py = base.map { $0.y }.reduce(0, +) / CGFloat(base.count)
        c = CGPoint(x: px + (box.x - px) * 0.35, y: py + (box.y - py) * 0.35)
      }
      let a = h.aspect
      let r = h.pts.values.map { hypot(($0.x - c.x) * a, $0.y - c.y) }.max() ?? 0
      intent.palmPic = c
      intent.palmAt = world(c, tipDepth)
      intent.palmEdgeAt = world(CGPoint(x: c.x + r / max(a, 0.01), y: c.y), tipDepth)
    }
    return intent
  }
}
