import SceneKit
import UIKit
import simd

/// The game: practice target, spells, health and mana. All of it runs on the main thread.
final class Game {
  let scene = SCNScene()
  let hud = Hud()
  /// the phone camera's position and rotation in the world, set by the view every frame
  var camera = matrix_identity_float4x4
  /// filled in by the view for the small line at the bottom
  var statsText = ""

  // ---------- numbers to tune ----------
  /// practice mana: more than a fight would give, so she can try spells without waiting (asked 12-16)
  static let maxHp: Float = 100, maxMp: Float = 200, mpPerSec: Float = 25
  static let laserStartCost: Float = 4, laserMpPerSec: Float = 12, laserDps: Float = 22
  static let laserGrace: Double = 0.2, laserCooldown: Double = 0.5
  static let fireCost: Float = 10, fireDamage: Float = 15, fireSpeed: Float = 7, fireCooldown: Double = 0.4
  /// fireball: a fist that opens within this long after it was last seen, or a throw
  static let fistOpenWithin: Double = 1.0
  /// ...but only a fist held this long counts: a hand that closes for a moment on its way to opening
  /// is a shield (her 0.1.0 (24) log: a short fist then an open palm gave a fireball, the shield came 0.4 s late)
  static let fistHoldForFire: Double = 0.4
  /// two fist detections further apart than this start a new fist
  static let fistGap: Double = 0.3
  /// a throw: the hand moves at least this far (meters, sideways at arm's length) at this speed (m/s)
  /// within `throwWindow` seconds; a hand that was not a fist just before has to move twice as fast
  static let throwDistance: Float = 0.10, throwSpeed: Float = 0.9, throwWindow: Double = 0.18
  static let shieldCost: Float = 15, shieldSecs: Double = 3, shieldCooldown: Double = 4
  static let targetShot: Float = 8, minTargetDistance: Float = 1.0

  private(set) var hp: Float = Game.maxHp
  private(set) var mp: Float = Game.maxMp
  private var targetHp: Float = Game.maxHp
  private var shieldUntil: Double = 0, shieldCoolUntil: Double = 0

  private let rig = SCNNode() // follows the phone camera, for things that stay in front of you
  private var effects: [(SCNNode, (Float) -> Bool)] = []
  private var msg = "", msgUntil: Double = 0
  private let haptic = UIImpactFeedbackGenerator(style: .medium)

  // practice target
  private let target = SCNNode()
  private let face = SCNNode()
  private let warnOrb: SCNNode
  private var faceRings: [SCNMaterial] = []
  private(set) var targetPlaced = false
  private var targetAlive = true
  private var nextShot: Double = .infinity
  private var charging = false

  // laser
  private let beam = SCNNode()
  private let beamCore = SCNCylinder(radius: 0.006, height: 1)
  private let beamOuter = SCNCylinder(radius: 0.022, height: 1)
  private let beamCoreNode = SCNNode(), beamOuterNode = SCNNode()
  private let beamHit: SCNNode
  private var beamOn = false, beamLastSeen: Double = 0, beamCoolUntil: Double = 0, beamTick: Float = 0
  private var beamFrom = simd_float3(0, 0, 0), beamDir = simd_float3(0, 0, -1)

  private var fireCoolUntil: Double = 0
  private var hudT: Float = 0

  /// the game's clock; the Mac test replaces it to step time by hand
  static var clock: () -> Double = { CACurrentMediaTime() }
  static func now() -> Double { clock() }

  /// counts for test reports and the play log
  private(set) var counts: [String: Int] = [:]
  /// told about every spell cast and every hit, for the play log and its key pictures
  /// the second value is the ms from the gesture's first detection to the cast, when known
  var onCount: ((String, Double?) -> Void)?
  private func count(_ k: String, ms: Double? = nil) {
    counts[k, default: 0] += 1
    onCount?(k, ms)
  }
  /// a snapshot of the game for logs
  var debugState: [String: Any] {
    [
      "hp": Int(hp.rounded()), "mp": Int(mp.rounded()), "targetHp": Int(targetHp.rounded()),
      "targetPlaced": targetPlaced, "beamOn": beamOn, "shieldOn": Game.now() < shieldUntil,
      "counts": counts, "message": Game.now() < msgUntil ? msg : "",
    ]
  }

  init() {
    warnOrb = Game.glow(UIColor(red: 1, green: 0.35, blue: 0.16, alpha: 1), size: 0.12)
    beamHit = Game.glow(UIColor(red: 1, green: 0.23, blue: 0.36, alpha: 1), size: 0.2)
    scene.rootNode.addChildNode(rig)
    buildTarget()
    buildBeam()
    buildCharge()
    haptic.prepare()
    ShieldArt.warm()
    FireArt.warm()
  }

  // ---------- small helpers ----------
  var camPos: simd_float3 { simd_make_float3(camera.columns.3) }
  var camForward: simd_float3 { -simd_normalize(simd_make_float3(camera.columns.2)) }
  var camUp: simd_float3 { simd_normalize(simd_make_float3(camera.columns.1)) }
  var camRight: simd_float3 { simd_normalize(simd_make_float3(camera.columns.0)) }
  /// the target's round face, in meters
  static let faceRadius: Float = 0.1
  /// how far the target stands from the camera, in meters (nil when there is none)
  var targetDistance: Float? { targetPlaced ? simd_distance(camPos, target.simdPosition) : nil }

  private static var glowImages: [String: UIImage] = [:]
  /// a soft round spot of light in one colour
  static func glowImage(_ color: UIColor) -> UIImage {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    color.getRed(&r, green: &g, blue: &b, alpha: &a)
    let key = String(format: "%.2f-%.2f-%.2f", r, g, b)
    if let img = glowImages[key] { return img }
    let size = CGSize(width: 64, height: 64)
    let img = UIGraphicsImageRenderer(size: size).image { ctx in
      let colors = [UIColor(red: r, green: g, blue: b, alpha: 1).cgColor,
                    UIColor(red: r, green: g, blue: b, alpha: 0.45).cgColor,
                    UIColor(red: r, green: g, blue: b, alpha: 0).cgColor] as CFArray
      if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.35, 1]) {
        ctx.cgContext.drawRadialGradient(grad, startCenter: CGPoint(x: 32, y: 32), startRadius: 0,
                                         endCenter: CGPoint(x: 32, y: 32), endRadius: 32, options: [])
      }
    }
    glowImages[key] = img
    return img
  }

  static func flat(_ color: UIColor) -> SCNMaterial {
    let m = SCNMaterial()
    m.lightingModel = .constant
    m.diffuse.contents = color
    return m
  }

  static func additive(_ contents: Any, opacity: CGFloat = 1) -> SCNMaterial {
    let m = SCNMaterial()
    m.lightingModel = .constant
    m.diffuse.contents = contents
    m.blendMode = .add
    m.writesToDepthBuffer = false
    m.isDoubleSided = true
    m.transparency = opacity
    return m
  }

  /// a picture painted over what is behind it (not added as light), so it still reads over a bright hand
  static func painted(_ contents: Any, opacity: CGFloat = 1) -> SCNMaterial {
    let m = additive(contents, opacity: opacity)
    m.blendMode = .alpha
    return m
  }

  /// drawing order of her own spells: after the hand sheet (HandOccluder.order), so her real hand
  /// can cover the target and what flies at her, but never the spells she casts herself
  static let overHandOrder = 70
  static func overHand(_ node: SCNNode) {
    node.enumerateHierarchy { n, _ in
      if n.renderingOrder < overHandOrder { n.renderingOrder += overHandOrder }
    }
  }

  /// a glowing spot that always faces you
  static func glow(_ color: UIColor, size: CGFloat) -> SCNNode {
    let plane = SCNPlane(width: size, height: size)
    plane.materials = [additive(glowImage(color))]
    let n = SCNNode(geometry: plane)
    n.constraints = [SCNBillboardConstraint()]
    n.renderingOrder = 10
    return n
  }

  private func addEffect(_ node: SCNNode, parent: SCNNode? = nil, _ update: @escaping (Float) -> Bool) {
    (parent ?? scene.rootNode).addChildNode(node)
    effects.append((node, update))
  }

  private func burst(_ at: simd_float3, _ color: UIColor, count: CGFloat = 300, mine: Bool = true) {
    let ps = SCNParticleSystem()
    ps.particleImage = Game.glowImage(.white)
    ps.particleColor = color
    ps.blendMode = .additive
    ps.birthRate = count
    ps.emissionDuration = 0.06
    ps.loops = false
    ps.particleLifeSpan = 0.5
    ps.particleLifeSpanVariation = 0.2
    ps.particleVelocity = 1.4
    ps.particleVelocityVariation = 0.8
    ps.spreadingAngle = 180
    ps.particleSize = 0.035
    ps.particleSizeVariation = 0.02
    ps.emitterShape = SCNSphere(radius: 0.02)
    let n = SCNNode()
    n.simdPosition = at
    n.addParticleSystem(ps)
    if mine { Game.overHand(n) }
    scene.rootNode.addChildNode(n)
    n.runAction(.sequence([.wait(duration: 1.2), .removeFromParentNode()]))
  }

  func say(_ text: String, secs: Double = 2) { msg = text; msgUntil = Game.now() + secs }

  // ---------- practice target ----------
  private func buildTarget() {
    let brown = UIColor(red: 0.54, green: 0.35, blue: 0.2, alpha: 1)
    let base = SCNNode(geometry: SCNCylinder(radius: 0.1, height: 0.025))
    base.geometry?.materials = [Game.flat(UIColor(red: 0.36, green: 0.23, blue: 0.13, alpha: 1))]
    base.position = SCNVector3(0, 0.0125, 0)
    let pole = SCNNode(geometry: SCNCylinder(radius: 0.012, height: 0.3))
    pole.geometry?.materials = [Game.flat(brown)]
    pole.position = SCNVector3(0, 0.15, 0)
    target.addChildNode(base)
    target.addChildNode(pole)

    face.position = SCNVector3(0, 0.3, 0)
    let billboard = SCNBillboardConstraint()
    billboard.freeAxes = .Y
    face.constraints = [billboard]
    let red = UIColor(red: 0.85, green: 0.27, blue: 0.17, alpha: 1), cream = UIColor(red: 0.96, green: 0.94, blue: 0.9, alpha: 1)
    for (i, (r, c)) in [(0.1, cream), (0.085, red), (0.065, cream), (0.035, red)].enumerated() {
      let disc = SCNCylinder(radius: CGFloat(r), height: 0.004)
      let m = Game.flat(c)
      disc.materials = [m]
      faceRings.append(m)
      let n = SCNNode(geometry: disc)
      n.eulerAngles.x = .pi / 2 // flat side toward you
      n.position = SCNVector3(0, 0, Float(i) * 0.0015)
      face.addChildNode(n)
    }
    let halo = Game.glow(UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), size: 0.26)
    halo.position = SCNVector3(0, 0, -0.01)
    face.addChildNode(halo)
    warnOrb.position = SCNVector3(0, 0, 0.06)
    warnOrb.isHidden = true
    face.addChildNode(warnOrb)
    target.addChildNode(face)
    target.isHidden = true
    scene.rootNode.addChildNode(target)
  }

  var targetCenter: simd_float3 { face.simdWorldPosition }
  /// where to aim, when there is a target standing
  var aimTarget: simd_float3? { targetPlaced && targetAlive ? targetCenter : nil }

  /// put the target on a surface point, never closer than 1 m
  func placeTarget(at point: simd_float3) {
    var p = point
    let c = camPos
    var flat = simd_float2(p.x - c.x, p.z - c.z)
    let d = simd_length(flat)
    if d < Game.minTargetDistance {
      if d < 0.05 { flat = simd_normalize(simd_float2(camForward.x, camForward.z) + simd_float2(0, -0.0001)) } else { flat /= d }
      p.x = c.x + flat.x * Game.minTargetDistance
      p.z = c.z + flat.y * Game.minTargetDistance
    }
    target.simdPosition = p
    target.isHidden = false
    targetPlaced = true
    targetAlive = true
    targetHp = Game.maxHp
    nextShot = Game.now() + 8
    burst(p + simd_float3(0, 0.05, 0), UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), count: 200)
    say("練習靶放好了。點一下螢幕可以換位置", secs: 3)
  }

  /// no surface found: float the target 2 m ahead, a bit below the eyes
  func placeTargetAhead() {
    let f = simd_normalize(simd_float3(camForward.x, 0, camForward.z) + simd_float3(0, 0, -0.0001))
    placeTarget(at: camPos + f * 2 - simd_float3(0, 0.5, 0))
  }

  private func hitTarget(_ dmg: Float) {
    guard targetPlaced, targetAlive else { return }
    count("hit")
    targetHp = max(0, targetHp - dmg)
    if targetHp <= 0 {
      targetAlive = false
      charging = false
      warnOrb.isHidden = true
      burst(targetCenter, UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), count: 600)
      hud.shout("打倒練習靶！", color: UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1), secs: 1.5)
      target.isHidden = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
        guard let self = self, self.targetPlaced else { return }
        self.targetHp = Game.maxHp
        self.targetAlive = true
        self.target.isHidden = false
        self.nextShot = Game.now() + 8
      }
    }
  }

  private func updateTarget() {
    guard targetPlaced, targetAlive else { return }
    let left = nextShot - Game.now()
    if left < 2 && !charging {
      charging = true
      hud.shout("練習靶要攻擊了！張開手掌開盾", color: UIColor(red: 1, green: 0.48, blue: 0.42, alpha: 1), secs: 1.6)
      say("練習靶在蓄力，快開盾", secs: 2)
    }
    if charging {
      warnOrb.isHidden = false
      let remain: Double = max(0.0, left) / 2.0
      let k = Float(0.4 + 2.2 * (1.0 - remain))
      warnOrb.scale = SCNVector3(k, k, k)
      faceRings[1].diffuse.contents = sin(Game.now() * 20) > 0 ? UIColor.red : UIColor(red: 0.85, green: 0.27, blue: 0.17, alpha: 1)
    }
    if left <= 0 {
      charging = false
      warnOrb.isHidden = true
      faceRings[1].diffuse.contents = UIColor(red: 0.85, green: 0.27, blue: 0.17, alpha: 1)
      nextShot = Game.now() + 10 + Double.random(in: 0...4)
      incomingFireball(from: targetCenter)
    }
  }

  // ---------- spells ----------
  /// a ball of fire: white-hot core, orange glow, flames licking up and a little smoke (FireArt)
  private func fireballNode(_ color: UIColor, mine: Bool) -> SCNNode {
    FireArt.node(radius: 0.09, base: mine ? Game.overHandOrder : 0)
  }

  private func castFireball(from origin: simd_float3?, ms: Double? = nil) {
    if mp < Game.fireCost { say("魔力不夠（火球要 \(Int(Game.fireCost))）"); return }
    mp -= Game.fireCost
    count("fireball", ms: ms)
    let color = UIColor(red: 1, green: 0.42, blue: 0.1, alpha: 1)
    let start = origin ?? (camPos + camForward * 0.4 - camUp * 0.15)
    // thrown forward; if the target is roughly ahead (within 35 degrees) it flies to the target
    var dir = camForward
    if let tc = aimTarget {
      let toT = simd_normalize(tc - start)
      if simd_dot(toT, camForward) > cos(Float(35) * .pi / 180) { dir = toT }
    }
    let node = fireballNode(color, mine: true)
    node.simdPosition = start
    lastFireball = node
    var gone: Float = 0
    haptic.impactOccurred()
    hud.shout("火球", color: color, secs: 0.6)
    addEffect(node) { [weak self] dt in
      guard let self = self else { return false }
      let step = Game.fireSpeed * dt
      gone += step
      node.simdPosition += dir * step
      if self.targetPlaced && self.targetAlive && simd_distance(node.simdPosition, self.targetCenter) < 0.25 {
        self.burst(node.simdPosition, color)
        self.hitTarget(Game.fireDamage)
        self.say("打中練習靶 −\(Int(Game.fireDamage))")
        return false
      }
      if gone > 8 { self.burst(node.simdPosition, color, count: 80); return false }
      return true
    }
  }

  private func incomingFireball(from start: simd_float3) {
    let color = UIColor(red: 1, green: 0.35, blue: 0.16, alpha: 1)
    let node = fireballNode(color, mine: false)
    node.simdPosition = start
    addEffect(node) { [weak self] dt in
      guard let self = self else { return false }
      let goal = self.camPos - self.camUp * 0.1
      let to = goal - node.simdPosition
      let d = simd_length(to)
      // it lands at arm's length, so it never fills the screen
      let k = Float(min(1, max(0.35, (d - 0.6) / 1.0)))
      node.simdScale = simd_float3(repeating: k)
      if d < 0.75 {
        if Game.now() < self.shieldUntil {
          self.burst(node.simdPosition, UIColor(red: 0.8, green: 0.89, blue: 1, alpha: 1), mine: false)
          self.hud.shout("擋住了！", color: UIColor(red: 0.8, green: 0.89, blue: 1, alpha: 1), secs: 0.8)
        } else {
          self.hp = max(0, self.hp - Game.targetShot)
          self.hud.flash(.red)
          self.haptic.impactOccurred(intensity: 1)
          self.say("被打中了 −\(Int(Game.targetShot))")
          if self.hp <= 0 { self.knockedOut() }
        }
        return false
      }
      node.simdPosition += to / d * min(d, 5 * dt)
      return true
    }
  }

  private func knockedOut() {
    hud.shout("你被打倒了", color: UIColor(red: 1, green: 0.42, blue: 0.42, alpha: 1), secs: 2.5)
    stopBeam()
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      self?.hp = Game.maxHp
      self?.mp = Game.maxMp
      self?.hud.shout("再來一局！", color: UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1), secs: 1.2)
    }
  }

  /// where the shield sits, as seen from the head: a direction in the head's own space and how wide it looks
  /// (half its width, as an angle). It follows the open hand while the hand is seen.
  /// The camera picture behind everything is the same in both eyes, so the hand in it looks far away; the shield
  /// is drawn far away too (`shieldFar`), at the size that covers the hand, so in the glasses it sits on the hand
  /// in both eyes instead of floating at arm's length with each eye seeing it somewhere else.
  private var shieldDir = simd_normalize(simd_float3(0, -0.15, -1))
  private var shieldHalf: Float = 0.2
  static let shieldFar: Float = 6, shieldRing: Float = 0.11

  /// the open hand moved: the shield goes over it, centred on it and as wide as the hand
  private func moveShield(center: simd_float3?, edge: simd_float3?) {
    guard let c = center else { return }
    let d = simd_normalize(rig.simdConvertPosition(c, from: nil))
    if d.z > -0.2 { return } // not in front of the head
    shieldDir = d
    if let e = edge {
      let de = simd_normalize(rig.simdConvertPosition(e, from: nil))
      let half = acos(max(-1, min(1, simd_dot(d, de)))) * 1.05
      shieldHalf = min(0.38, max(0.09, half))
    }
  }

  /// the shield's place in the head's space and its scale, from `shieldDir` and `shieldHalf`
  private func shieldPose() -> (at: simd_float3, scale: Float) {
    (shieldDir * Game.shieldFar, Game.shieldFar * tan(shieldHalf) / Game.shieldRing)
  }

  /// for the Mac test: the shield's middle and edge in the world, while it is up
  var shieldWorld: (center: simd_float3, edge: simd_float3)? {
    guard Game.now() < shieldUntil, let n = shieldNode else { return nil }
    let right = simd_normalize(simd_cross(shieldDir, simd_float3(0, 1, 0)))
    return (n.simdWorldPosition, rig.simdConvertPosition(n.simdPosition + right * Game.shieldRing * n.simdScale.x, to: nil))
  }
  private weak var shieldNode: SCNNode?
  static let shieldOrder = 90

  /// for the log and the Mac test: the drawing order of the shield and the last fireball against the hand sheet
  /// (drawn later = in front of her hand)
  var occlusionNote: String {
    func orders(_ n: SCNNode?) -> String {
      guard let n = n else { return "-" }
      var o: [Int] = []
      n.enumerateHierarchy { c, _ in if c.geometry != nil { o.append(c.renderingOrder) } }
      return o.isEmpty ? "-" : "\(o.min()!)...\(o.max()!)"
    }
    return "(hand sheet \(HandOccluder.order), shield \(orders(shieldNode)), fireball \(orders(lastFireball)))"
  }
  private weak var lastFireball: SCNNode?
  /// where her hand was in the last detection, for the occlusion log
  private var lastHandAt: simd_float3?

  /// For the play log, right after a cast: is the spell drawn after the hand sheet (so her hand cannot cover it),
  /// its drawing order, and how far it and her hand are from the camera.
  func occlusionInfo(_ what: String) -> [String: Any]? {
    let node: SCNNode?
    switch what {
    case "fireball": node = lastFireball
    case "shield": node = shieldNode
    case "laser": node = beamOn ? beam : nil
    default: return nil
    }
    guard let n = node else { return nil }
    var o: [Int] = []
    n.enumerateHierarchy { c, _ in if c.geometry != nil || c.particleSystems?.isEmpty == false { o.append(c.renderingOrder) } }
    let lo = o.min() ?? 0, hi = o.max() ?? 0
    func r2(_ x: Float) -> Double { (Double(x) * 100).rounded() / 100 }
    var out: [String: Any] = [
      "what": what, "order": "\(lo)...\(hi)", "handSheetOrder": HandOccluder.order,
      "inFrontOfHand": lo > HandOccluder.order,
    ]
    if what == "shield" {
      // drawn far away so both eyes agree; what counts for her eyes is where the palm is
      out["drawnAt"] = r2(simd_distance(n.simdWorldPosition, camPos))
    } else {
      out["dist"] = r2(simd_distance(n.simdWorldPosition, camPos))
    }
    if let h = lastHandAt { out["handDist"] = r2(simd_distance(h, camPos)) }
    return out
  }

  private func raiseShield(center: simd_float3? = nil, edge: simd_float3? = nil, ms: Double? = nil) {
    let t = Game.now()
    if t < shieldUntil || t < shieldCoolUntil { return }
    if mp < Game.shieldCost { say("魔力不夠（護盾要 \(Int(Game.shieldCost))）"); return }
    mp -= Game.shieldCost
    shieldUntil = t + Game.shieldSecs
    shieldCoolUntil = t + Game.shieldCooldown
    count("shield", ms: ms)
    let blue = UIColor(red: 0.44, green: 0.66, blue: 1, alpha: 1)
    // a round magic circle held up in front of the open palm: a faint glowing disc, a band of runes and an
    // eight-point star that turn opposite ways (ShieldArt draws them, an original pattern)
    moveShield(center: center, edge: edge)
    let shield = SCNNode()
    let spin = SCNNode() // grows open when the shield goes up
    shield.addChildNode(spin)
    let art = ShieldArt.art
    let side = CGFloat(Game.shieldRing * 2)
    func layer(_ img: UIImage, _ op: CGFloat, _ order: Int) -> SCNNode {
      let plane = SCNPlane(width: side, height: side)
      // painted on, not added as light: added light washed out to pale pink on her bright hand (Mac test, 0.1.0 (24))
      let m = Game.painted(img, opacity: op)
      m.diffuse.mipFilter = .linear
      // a little bluer: white lines over skin read as pale lavender
      m.multiply.contents = UIColor(red: 0.62, green: 0.8, blue: 1, alpha: 1)
      plane.materials = [m]
      let n = SCNNode(geometry: plane)
      n.renderingOrder = order
      spin.addChildNode(n)
      return n
    }
    // under the bright lines, the same lines in dark blue: on a bright hand the white-blue lines alone came out
    // pale lavender (Mac test, 7ff1ee5); the dark copy gives them an edge, and on a dark room it hardly shows
    func shade(_ on: SCNNode, _ img: UIImage, _ order: Int) {
      let plane = SCNPlane(width: side, height: side)
      let m = Game.painted(img, opacity: 0.7)
      m.diffuse.mipFilter = .linear
      m.multiply.contents = UIColor(red: 0.05, green: 0.12, blue: 0.45, alpha: 1)
      plane.materials = [m]
      let n = SCNNode(geometry: plane)
      n.renderingOrder = order
      n.simdScale = simd_float3(1.02, 1.02, 1)
      on.addChildNode(n)
    }
    _ = layer(art.disc, 0.55, Game.shieldOrder)
    let band = layer(art.band, 0.95, Game.shieldOrder + 3)
    let star = layer(art.star, 0.9, Game.shieldOrder + 4)
    shade(band, art.band, Game.shieldOrder + 1)
    shade(star, art.star, Game.shieldOrder + 2)
    let raisedAt = t
    // drawn last and over everything: it is far away only so both eyes agree, it is still in front of the target
    shield.enumerateHierarchy { n, _ in
      if n.renderingOrder < Game.shieldOrder { n.renderingOrder = Game.shieldOrder }
      n.geometry?.materials.forEach { $0.readsFromDepthBuffer = false; $0.writesToDepthBuffer = false }
    }
    let place = { [weak self] in
      guard let self = self else { return }
      let pose = self.shieldPose()
      shield.simdPosition = pose.at
      shield.simdScale = simd_float3(repeating: pose.scale)
      shield.simdOrientation = simd_quatf(from: simd_float3(0, 0, 1), to: -self.shieldDir)
    }
    place()
    shieldNode = shield
    hud.shout("護盾", color: blue, secs: 0.6)
    haptic.impactOccurred()
    addEffect(shield, parent: rig) { [weak self] _ in
      guard let self = self else { return false }
      let left = self.shieldUntil - Game.now()
      shield.isHidden = left < 0.5 && sin(Game.now() * 30) < 0 // blinks before it ends
      place()
      let age = Float(Game.now() - raisedAt)
      let open = min(1, age / 0.18)
      spin.simdScale = simd_float3(repeating: 0.55 + 0.45 * (1 - (1 - open) * (1 - open)))
      band.eulerAngles.z += 0.012
      star.eulerAngles.z -= 0.02
      return left > 0
    }
  }

  // ---------- laser from the index finger ----------
  private func buildBeam() {
    let pink = UIColor(red: 1, green: 0.23, blue: 0.36, alpha: 1)
    beamCore.materials = [Game.additive(UIColor.white)]
    beamOuter.materials = [Game.additive(pink, opacity: 0.55)]
    beamCoreNode.geometry = beamCore
    beamOuterNode.geometry = beamOuter
    for n in [beamCoreNode, beamOuterNode] {
      n.eulerAngles.x = -.pi / 2 // the cylinder's length now runs along -z
      beam.addChildNode(n)
    }
    let tip = Game.glow(pink, size: 0.06)
    beam.addChildNode(tip)
    beam.addChildNode(beamHit)
    beam.isHidden = true
    Game.overHand(beam)
    scene.rootNode.addChildNode(beam)
  }

  private func startBeam(from: simd_float3, dir: simd_float3, ms: Double? = nil) {
    let t = Game.now()
    if beamOn || t < beamCoolUntil { return }
    if mp < Game.laserStartCost { say("魔力不夠，雷射射不出來"); return }
    mp -= Game.laserStartCost
    beamOn = true
    count("laser", ms: ms)
    beamTick = 0
    beamFrom = from
    beamDir = dir
    beam.isHidden = false
    hud.shout("雷射光", color: UIColor(red: 1, green: 0.55, blue: 0.64, alpha: 1), secs: 0.6)
    haptic.impactOccurred()
  }

  private func stopBeam() {
    if !beamOn { return }
    beamOn = false
    beamCoolUntil = Game.now() + Game.laserCooldown
    beam.isHidden = true
  }

  /// distance along the beam to the target's ball, or nil when it misses
  private func beamHitDistance() -> Float? {
    guard targetPlaced, targetAlive else { return nil }
    let r = Game.faceRadius * 1.2 // the face, plus a little for the beam's own width
    let oc = targetCenter - beamFrom
    let along = simd_dot(oc, beamDir)
    if along < 0 { return nil }
    let miss2 = simd_length_squared(oc) - along * along
    if miss2 > r * r { return nil }
    return along - sqrt(r * r - miss2)
  }

  private func updateBeam(_ dt: Float) {
    guard beamOn else { return }
    if Game.now() - beamLastSeen > Game.laserGrace { stopBeam(); return }
    mp -= Game.laserMpPerSec * dt
    if mp <= 0 { mp = 0; stopBeam(); say("魔力用完了，雷射停了"); return }
    let hitD = beamHitDistance()
    let len = hitD ?? 8
    beam.simdPosition = beamFrom
    beam.simdLook(at: beamFrom + beamDir) // -z toward the aim
    beamCoreNode.simdPosition = simd_float3(0, 0, -len / 2)
    beamOuterNode.simdPosition = simd_float3(0, 0, -len / 2)
    let flick = Float.random(in: 0.75...1.25)
    beamCoreNode.simdScale = simd_float3(1, len, 1) // the cylinder is 1 m long; its length is its y
    beamOuterNode.simdScale = simd_float3(flick, len, flick)
    beamHit.isHidden = hitD == nil
    beamHit.simdPosition = simd_float3(0, 0, -len)
    beamHit.simdScale = simd_float3(repeating: flick)
    beamTick += dt
    if beamTick >= 0.25 { // damage in small steps while it stays on the target
      let dmg = (Game.laserDps * beamTick).rounded()
      beamTick = 0
      if let d = hitD {
        hitTarget(dmg)
        burst(beamFrom + beamDir * d, UIColor(red: 1, green: 0.23, blue: 0.36, alpha: 1), count: 60)
        say("雷射打中練習靶 −\(Int(dmg))", secs: 0.6)
      }
    }
  }

  // ---------- hands -> spells ----------
  /// A gesture counts when it is in 3 of the last 4 detections, so one misread picture neither starts
  /// nor breaks it. At 60 detections a second that is about 50 ms, instead of holding it for a set time.
  static let voteOf = 4, voteNeed = 3
  /// laser and shield start on 2 of the last 4: pointing and open hands flicker in play (her 0.1.0 (15) log)
  static let quickNeed = 2
  private var recent: [String] = []
  /// when the gesture of the current run was first seen, for the cast latency in the log
  private var firstSeen: [String: Double] = [:]
  /// a small light where the spell is about to come from, shown from the first detection (costs nothing)
  private var chargeGlows: [String: SCNNode] = [:]
  private var chargeShown = ""
  /// last time a fist counted (2 of the last 4 detections), and where
  private var fistSeenAt: Double = -10
  private var fistSeenPos: simd_float3?
  /// when the fist now held first counted
  private var fistSince: Double = -10
  /// a fist held long enough to fire when it opens, and seen recently enough
  private func fistReady(_ t: Double) -> Bool {
    t - fistSeenAt <= Game.fistOpenWithin && fistSeenAt - fistSince >= Game.fistHoldForFire
  }
  /// open palm detections in a row
  private var palmRun = 0
  /// the palm that just threw a fireball raises no shield at once; kept open `shieldAfterFire` longer, it does
  /// (her 0.1.0 (22) log: fist then open, the shield never came while the hand stayed open)
  private var palmUsed = false
  private var palmUsedAt: Double = -10
  static let shieldAfterFire: Double = 0.35
  /// where the main hand was over the last moments, for throws
  private var trail: [(t: Double, at: simd_float3, size: CGFloat)] = []
  /// how the last fireball was cast: "open" or "throw", for the log
  private(set) var lastFireWay = ""

  private func buildCharge() {
    for (k, c) in [("point", UIColor(red: 1, green: 0.4, blue: 0.55, alpha: 1)),
                   ("fist", UIColor(red: 1, green: 0.6, blue: 0.2, alpha: 1)),
                   ("palm", UIColor(red: 0.44, green: 0.66, blue: 1, alpha: 1))] {
      let g = Game.glow(c, size: 0.07)
      Game.overHand(g)
      g.isHidden = true
      scene.rootNode.addChildNode(g)
      chargeGlows[k] = g
    }
  }

  /// show the charge light for `kind` at `at`, growing with how many of the last detections agree
  private func showCharge(_ kind: String, at: simd_float3?, votes: Int) {
    for (k, g) in chargeGlows where k != kind { g.isHidden = true }
    if chargeShown != kind, let ms = castMs(kind) { onCharge?(kind, ms) }
    chargeShown = kind
    guard let g = chargeGlows[kind] else { return }
    g.simdPosition = at ?? (camPos + camForward * 0.6)
    g.simdScale = simd_float3(repeating: 0.6 + 0.25 * Float(votes))
    g.isHidden = false
  }

  private func hideCharge() {
    if chargeShown.isEmpty { return }
    chargeShown = ""
    for g in chargeGlows.values { g.isHidden = true }
  }

  /// ms from when the camera took the first picture of this gesture's run to now, for the log
  private func castMs(_ kind: String) -> Double? {
    firstSeen[kind].map { ((Game.now() - $0) * 1000).rounded() }
  }
  /// told when the charge light first shows for a gesture, with ms since the camera first saw it
  var onCharge: ((String, Double) -> Void)?

  /// one hand detection. `pictureT` is when the camera took its picture (CACurrentMediaTime clock), if known.
  func hands(_ h: HandIntent, pictureT: Double? = nil) {
    let t = Game.now()
    if hp <= 0 { hideCharge(); return }
    let kind = h.aim != nil ? "point" : h.fist ? "fist" : h.palm ? "palm" : "other"
    recent.append(kind)
    if recent.count > Game.voteOf { recent.removeFirst(recent.count - Game.voteOf) }
    for k in ["point", "fist", "palm"] {
      if !recent.contains(k) { firstSeen[k] = nil } else if firstSeen[k] == nil { firstSeen[k] = pictureT ?? t }
    }
    let votes = recent.filter { $0 == kind }.count
    let agreed = votes >= Game.voteNeed
    palmRun = h.palm && h.aim == nil ? palmRun + 1 : 0
    if let at = h.palmAt ?? h.fistAt ?? h.handAt { lastHandAt = at }
    if !recent.contains("palm") { palmUsed = false }
    if h.aim != nil {
      trail.removeAll() // a pointing hand aims the laser; its moves are not throws
    } else if let at = h.handAt, h.handSize > 0 {
      trail.append((t, at, h.handSize)) // a picture where the hand is lost (blur in a fast throw) just adds nothing
    }
    trail.removeAll { t - $0.t > Game.throwWindow }

    if let aim = h.aim {
      beamLastSeen = t
      if beamOn {
        // smooth so the beam does not shake
        beamFrom = simd_mix(beamFrom, aim.from, simd_float3(repeating: 0.5))
        beamDir = simd_normalize(simd_mix(beamDir, aim.dir, simd_float3(repeating: 0.45)))
        hideCharge()
      } else if votes >= Game.quickNeed {
        let ms = castMs("point")
        hideCharge()
        startBeam(from: aim.from, dir: aim.dir, ms: ms)
      } else {
        showCharge("point", at: aim.from, votes: votes)
      }
      return
    }
    // fireball, way 1: a throw (fast hand move; easier right after a fist)
    if t >= fireCoolUntil, let thrown = throwMove(t) {
      fireCoolUntil = t + Game.fireCooldown
      fistSeenAt = -10
      hideCharge()
      lastFireWay = "throw"
      castFireball(from: thrown.at, ms: (thrown.secs * 1000).rounded())
      return
    }
    if h.fist {
      // a fist only gets ready: the fireball goes when the hand opens or throws
      if recent.filter({ $0 == "fist" }).count >= 2 {
        if t - fistSeenAt > Game.fistGap { fistSince = t }
        fistSeenAt = t
        fistSeenPos = h.fistAt ?? h.handAt
      }
      showCharge("fist", at: h.fistAt, votes: votes)
      return
    }
    // fireball, way 2: the fist opens (2 open palm detections in a row, within a second of the fist)
    if h.palm && palmRun >= 2 && fistReady(t) && t >= fireCoolUntil {
      fireCoolUntil = t + Game.fireCooldown
      let ms = castMs("palm")
      let from = fistSeenPos ?? h.handAt
      fistSeenAt = -10
      palmUsed = true
      palmUsedAt = t
      hideCharge()
      lastFireWay = "open"
      castFireball(from: from, ms: ms)
      return
    }
    if h.palm && fistReady(t) {
      // opening: one more detection decides it is a fireball, not a shield
      showCharge("fist", at: fistSeenPos ?? h.handAt, votes: 3)
      return
    }
    if h.palm && t < shieldUntil { moveShield(center: h.palmAt, edge: h.palmEdgeAt) }
    if h.palm {
      if palmUsed && t - palmUsedAt >= Game.shieldAfterFire { palmUsed = false }
      if votes >= Game.quickNeed && !palmUsed && t >= shieldUntil && t >= shieldCoolUntil {
        let ms = castMs("palm")
        hideCharge()
        raiseShield(center: h.palmAt, edge: h.palmEdgeAt, ms: ms)
      } else if t < shieldUntil || t < shieldCoolUntil || palmUsed {
        hideCharge()
      } else {
        showCharge("palm", at: nil, votes: votes)
      }
      return
    }
    if fistReady(t) {
      // between fist and open hand the picture is often unclear: keep the fireball ready
      showCharge("fist", at: fistSeenPos, votes: 2)
      return
    }
    hideCharge()
  }

  /// A throw in the hand's recent path: from some earlier point to now it moved at least `throwDistance`
  /// at `throwSpeed` or more (twice that if no fist was seen in the last second), and the hand kept
  /// about its size all along (so it is the same hand, not a jump to another one).
  private func throwMove(_ t: Double) -> (at: simd_float3, secs: Double)? {
    guard let last = trail.last, trail.count >= 3 else { return nil }
    let sizes = trail.map { $0.size }
    guard let lo = sizes.min(), let hi = sizes.max(), lo > 0, hi / lo < 1.6 else { return nil }
    let need = t - fistSeenAt <= Game.fistOpenWithin ? Game.throwSpeed : Game.throwSpeed * 2
    for (i, p) in trail.dropLast().enumerated() {
      let secs = last.t - p.t
      guard secs >= 0.05, i + 2 <= trail.count - 1 else { continue }
      let d = simd_distance(last.at, p.at)
      guard d >= Game.throwDistance && d / Float(secs) >= need else { continue }
      // a real move is spread over the pictures: no single step is most of it (a jump to the other hand is)
      let path = Array(trail[i...])
      let steps = zip(path, path.dropFirst()).map { simd_distance($0.at, $1.at) }
      if let big = steps.max(), big < 0.7 * d, steps.reduce(0, +) < 1.4 * d {
        trail.removeAll()
        return (last.at, secs)
      }
    }
    return nil
  }

  // ---------- every frame ----------
  func update(dt: Float) {
    rig.simdTransform = camera
    if mp < Game.maxMp && !beamOn { mp = min(Game.maxMp, mp + Game.mpPerSec * dt) }
    updateTarget()
    updateBeam(dt)
    var keep: [(SCNNode, (Float) -> Bool)] = []
    for e in effects {
      if e.1(dt) { keep.append(e) } else { e.0.removeFromParentNode() }
    }
    effects = keep
    hudT += dt
    if hudT > 0.12 { hudT = 0; drawHud() }
  }

  private func drawHud() {
    let t = Game.now()
    var bars = "我 \(Int(hp.rounded()))　魔力 \(Int(mp))"
    if targetPlaced { bars += "　練習靶 \(targetAlive ? Int(targetHp.rounded()) : 0)" }
    if t < shieldUntil { bars = "🛡 " + bars }
    let line: String
    let color: UIColor
    if t < msgUntil { line = msg; color = UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1) }
    else if beamOn { line = "雷射中　手放下就停（每秒 −\(Int(Game.laserMpPerSec)) 魔力）"; color = UIColor(red: 1, green: 0.56, blue: 0.64, alpha: 1) }
    else if !targetPlaced { line = "看看四周的地板或桌面，畫面穩定後練習靶會自己出現"; color = UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1) }
    else { line = "食指指著＝雷射　握拳再張開或丟出去＝火球　張開手掌＝護盾"; color = UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1) }
    hud.set(bars: bars, line: line, lineColor: color, stats: statsText)
  }
}
