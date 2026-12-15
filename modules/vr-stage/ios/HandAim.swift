import CoreGraphics
import simd

/// What the hands are doing in one camera picture, already turned into world positions by the view.
struct HandIntent {
  /// pointing index finger: from the fingertip, along the finger
  var aim: (from: simd_float3, dir: simd_float3)?
  var fist = false
  var fistAt: simd_float3?
  var palm = false
}

/// Turns hands seen in the camera picture into what the game needs, in world positions.
/// `world(p, depth)` gives the point `depth` meters from the camera, seen at picture point `p` (0...1, top left).
/// Shared by the app and the Mac test.
enum HandAim {
  static func intent(_ found: [Hand], forward f: simd_float3, world: (CGPoint, Float) -> simd_float3) -> HandIntent {
    var intent = HandIntent()
    if let h = found.first(where: { $0.isPointing }), let tip = h.p(.indexTip), let mcp = h.p(.indexMCP), let wrist = h.p(.wrist) {
      // the picture is flat, so the finger's direction is estimated: a short finger in the picture points away from you
      let a = h.aspect
      let mid = h.p(.middleMCP) ?? mcp
      let vx = (tip.x - mcp.x) * a, vy = tip.y - mcp.y
      let len = hypot(vx, vy)
      let palm = max(0.02, hypot((mid.x - wrist.x) * a, mid.y - wrist.y))
      let flat = min(1, len / (palm * 0.85))
      let ux = len > 0 ? vx / len : 0, uy = len > 0 ? vy / len : 0
      let reach = flat * palm * 1.5
      let ext = CGPoint(x: tip.x + ux * reach / a, y: tip.y + uy * reach)
      let from = world(tip, 0.45)
      let away = Float(sqrt(max(0, 1 - flat * flat)))
      let farDepth: Float = 0.6 + 1.2 * away
      let to = world(ext, farDepth)
      var dir = simd_normalize(to - from)
      let ahead = simd_dot(dir, f)
      if ahead < 0.25 { dir = simd_normalize(dir + f * (0.25 - ahead)) } // never back toward you
      intent.aim = (from: from, dir: dir)
    }
    if let h = found.first(where: { $0.isFist }) {
      intent.fist = true
      if let w = h.p(.middleMCP) ?? h.p(.wrist) { intent.fistAt = world(w, 0.45) }
    }
    intent.palm = found.contains(where: { $0.isOpenPalm })
    return intent
  }
}
