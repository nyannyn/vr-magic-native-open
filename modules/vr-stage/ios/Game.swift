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
      "counts": counts, "bagsCollected": bagsCollected, "message": Game.now() < msgUntil ? msg : "",
    ]
  }

  init() {
    warnOrb = Game.glow(UIColor(red: 1, green: 0.35, blue: 0.16, alpha: 1), size: 0.12)
    beamHit = Game.glow(UIColor(red: 1, green: 0.23, blue: 0.36, alpha: 1), size: 0.2)
    scene.rootNode.addChildNode(rig)
    buildTarget()
    ImpactArt.warm()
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

  // ---------- practice monster: the fried chicken cutlet (asked 12-17) ----------
  /// A big golden fried chicken cutlet of our own design, with two big eyes, a small mouth and thin black arms and
  /// legs, arms raised. It first comes in a plain white paper bag (lower half inside); once half its strength is
  /// gone the bag is knocked off and it runs about faster without it. It hops around the spot where it appeared,
  /// always turned toward her, and throws a fireball at her now and then. `face` is the middle of its body (what
  /// spells aim at).
  private let turn = SCNNode() // turns to face her; holds the hopping body
  private let bag = SCNNode()
  private var arms: [SCNNode] = []
  private var mouth: SCNNode?
  private var bodyMats: [SCNMaterial] = []
  private(set) var monsterBagged = true
  static let monsterLight = 1 << 3
  static let bodyY: Float = 0.2 // height of the body's middle above the floor
  private func buildTarget() {
    func mat(_ c: Any) -> SCNMaterial {
      let m = SCNMaterial()
      m.lightingModel = .lambert
      m.diffuse.contents = c
      return m
    }
    func part(_ g: SCNGeometry, _ m: SCNMaterial, at p: simd_float3, scale: simd_float3 = simd_float3(1, 1, 1), on parent: SCNNode) -> SCNNode {
      g.materials = [m]
      let n = SCNNode(geometry: g)
      n.simdPosition = p
      n.simdScale = scale
      n.categoryBitMask |= Game.monsterLight
      parent.addChildNode(n)
      return n
    }
    let black = mat(UIColor(red: 0.07, green: 0.05, blue: 0.05, alpha: 1))
    // a thin black stick between two points
    func stick(_ a: simd_float3, _ b: simd_float3, on parent: SCNNode) {
      let d = b - a, len = simd_length(d)
      let n = part(SCNCylinder(radius: 0.0055, height: CGFloat(len)), black, at: (a + b) / 2, on: parent)
      n.simdOrientation = simd_quatf(from: simd_float3(0, 1, 0), to: d / len)
    }
    let art = CutletArt.art
    let front = mat(art.front), back = mat(art.back), paper = mat(art.bag)
    // flat pictures with see-through edges: drawn back to front by order, without writing depth (so a clear corner
    // never hides the piece behind it); the eyes, arms and legs still write depth, so the pictures stay behind them
    for m in [front, back, paper] { m.diffuse.intensity = 0.85; m.isDoubleSided = false; m.writesToDepthBuffer = false }
    let white = mat(UIColor(white: 0.98, alpha: 1))
    bodyMats = [front, back, paper]
    let billboard = SCNBillboardConstraint()
    billboard.freeAxes = .Y
    turn.constraints = [billboard]
    target.addChildNode(turn)
    face.position = SCNVector3(0, Game.bodyY, 0)
    turn.addChildNode(face)
    // the cutlet: a flat golden piece, with a darker back a touch larger behind it so the edge looks thick
    let w: CGFloat = 0.27, h = w * CutletArt.size.height / CutletArt.size.width
    let backNode = part(SCNPlane(width: w * 1.03, height: h * 1.03), back, at: simd_float3(0, -0.002, -0.006), on: face)
    backNode.eulerAngles.y = .pi
    // a second copy of the darker piece facing forward, just behind the front one, as the crisp side edge
    part(SCNPlane(width: w * 1.035, height: h * 1.035), back, at: simd_float3(0, -0.003, 0.0), on: face).renderingOrder = 1
    part(SCNPlane(width: w, height: h), front, at: simd_float3(0, 0, 0.006), on: face).renderingOrder = 2
    // eyes: big and white, with black pupils looking at her and a small shine
    for x in [-0.046, 0.046] as [Float] {
      let eye = part(SCNSphere(radius: 0.031), white, at: simd_float3(x, 0.048, 0.022), scale: simd_float3(1, 1.08, 0.6), on: face)
      _ = part(SCNSphere(radius: 0.016), black, at: simd_float3(x > 0 ? -0.004 : 0.004, -0.004, 0.026), scale: simd_float3(1, 1, 0.6), on: eye)
      let shine = SCNSphere(radius: 0.0055)
      shine.materials = [Game.flat(.white)]
      let sn = SCNNode(geometry: shine)
      sn.simdPosition = simd_float3(0.007, 0.01, 0.033)
      eye.addChildNode(sn)
    }
    // a small open mouth
    mouth = part(SCNSphere(radius: 0.012), black, at: simd_float3(0, 0.022, 0.02), scale: simd_float3(1.2, 0.7, 0.3), on: face)
    // thin black arms raised out to the sides, each with a small round hand (they wave while it hops)
    for s in [-1, 1] as [Float] {
      let arm = SCNNode()
      arm.simdPosition = simd_float3(s * 0.118, 0.0, 0.004)
      face.addChildNode(arm)
      let elbow = simd_float3(s * 0.06, 0.035, 0), hand = simd_float3(s * 0.085, 0.1, 0)
      stick(.zero, elbow, on: arm)
      stick(elbow, hand, on: arm)
      _ = part(SCNSphere(radius: 0.012), black, at: hand, on: arm)
      arms.append(arm)
    }
    // thin black legs down to the floor, with small flat feet
    for s in [-1, 1] as [Float] {
      let hip = simd_float3(s * 0.045, -Float(h) / 2 + 0.01, 0), foot = simd_float3(s * 0.055, -Game.bodyY + 0.012, 0.01)
      stick(hip, foot, on: face)
      _ = part(SCNSphere(radius: 0.017), black, at: foot + simd_float3(s * 0.008, 0, 0.012), scale: simd_float3(1.1, 0.45, 1.5), on: face)
    }
    // the paper bag over the lower half, a little wider than the cutlet
    bag.simdPosition = simd_float3(0, -0.075, 0.016)
    face.addChildNode(bag)
    let bw: CGFloat = 0.3, bh = bw * CutletArt.bagSize.height / CutletArt.bagSize.width
    part(SCNPlane(width: bw, height: bh), paper, at: .zero, on: bag).renderingOrder = 3
    // its own soft light, so it looks round (only the monster takes this light)
    let amb = SCNLight(); amb.type = .ambient; amb.intensity = 600; amb.categoryBitMask = Game.monsterLight
    let key = SCNLight(); key.type = .directional; key.intensity = 600; key.categoryBitMask = Game.monsterLight
    let an = SCNNode(); an.light = amb
    let kn = SCNNode(); kn.light = key; kn.eulerAngles = SCNVector3(-0.5, 0, 0)
    target.addChildNode(an); turn.addChildNode(kn)
    warnOrb.position = SCNVector3(0, 0, 0.12)
    warnOrb.isHidden = true
    face.addChildNode(warnOrb)
    target.isHidden = true
    scene.rootNode.addChildNode(target)
  }

  /// put the bag back on (a new monster, or after it was knocked out)
  private func bagOn() {
    monsterBagged = true
    bag.isHidden = false
  }

  /// half its strength gone: the bag flies off, and it runs about faster without it
  func knockBagOff() {
    guard monsterBagged else { return }
    monsterBagged = false
    count("bagOff")
    let fly = bag.clone()
    fly.simdTransform = bag.simdWorldTransform
    bag.isHidden = true
    let away = simd_normalize(simd_float3(target.simdWorldPosition.x - camPos.x, 0, target.simdWorldPosition.z - camPos.z) + simd_float3(0, 0, -0.0001))
    let side: Float = Bool.random() ? 1 : -1
    var age: Float = 0
    // its own copy of the paper, so fading it does not fade the bag the monster wears next time
    fly.enumerateHierarchy { n, _ in
      guard let g = n.geometry?.copy() as? SCNGeometry else { return }
      g.materials = g.materials.compactMap { $0.copy() as? SCNMaterial }
      g.materials.forEach { $0.emission.contents = UIColor.black }
      n.geometry = g
    }
    // it flies up and lands floating at hand height, a little toward her and to one side, where she can pick it up
    // (asked 12-17: 「我可以拿雞排怪獸掉下來的紙袋嗎」, only to collect it)
    let start = fly.simdPosition
    let floorY = target.simdWorldPosition.y
    var rest = target.simdWorldPosition - away * 0.35 + simd_float3(-away.z, 0, away.x) * side * 0.3
    rest.y = floorY + Game.bagHover
    // not right in her face
    let flat = simd_float2(rest.x - camPos.x, rest.z - camPos.z)
    if simd_length(flat) < 0.55 { let f = simd_normalize(flat + simd_float2(0.0001, 0)) * 0.55; rest.x = camPos.x + f.x; rest.z = camPos.z + f.y }
    let startQ = fly.simdOrientation
    addEffect(fly) { [weak self] dt in
      guard let self = self else { return false }
      age += dt
      let s = min(1, age / 0.8)
      fly.simdPosition = start + (rest - start) * s + simd_float3(0, 0.5 * 4 * s * (1 - s), 0)
      fly.simdOrientation = simd_slerp(startQ * simd_quatf(angle: 2 * .pi * side * s, axis: simd_float3(0, 0, 1)), startQ, s * s)
      if s >= 1 { self.dropBag(fly, at: rest); return false }
      return true
    }
    burst(bag.simdWorldPosition, UIColor(white: 1, alpha: 1), count: 160, mine: false)
    hud.shout("紙袋被打飛了！雞排怪變快了", color: UIColor(red: 1, green: 0.85, blue: 0.5, alpha: 1), secs: 1.5)
    say("紙袋被打飛了！", secs: 1.5)
  }

  // ---------- paper bags to pick up ----------
  /// height the dropped bag floats at above the floor, about where a hand reaches
  static let bagHover: Float = 0.75
  /// she picks a bag up by reaching for it with any hand: her head within `bagReach` of it and her hand (as the
  /// phone sees it) pointing at it within `bagAimDeg`. Any hand works and nothing needs to be held, so a fist never
  /// gets the chance to become a fireball.
  static let bagReach: Float = 0.9, bagAimDeg: Float = 22
  private var droppedBags: [(node: SCNNode, at: simd_float3, since: Double)] = []
  private(set) var bagsCollected = 0
  private var lastHandTime: Double = -10
  private var bagHintAt: Double = -100
  var droppedBagSpots: [simd_float3] { droppedBags.map { $0.at } }

  private func dropBag(_ fly: SCNNode, at p: simd_float3) {
    let n = SCNNode()
    n.simdPosition = p
    scene.rootNode.addChildNode(n)
    // a copy of the flying paper (the flying one is removed when its flight effect ends)
    let paper = fly.clone()
    paper.simdTransform = matrix_identity_float4x4
    n.addChildNode(paper)
    let bb = SCNBillboardConstraint(); bb.freeAxes = .Y
    n.constraints = [bb]
    // a soft white glow behind it, so it reads as something to pick up
    let g = Game.glow(UIColor(white: 1, alpha: 1), size: 0.34)
    g.opacity = 0.5
    g.simdPosition = simd_float3(0, 0, -0.02)
    g.name = "bagGlow"
    n.addChildNode(g)
    droppedBags.append((n, p, Game.now()))
    if droppedBags.count > 3 { droppedBags.removeFirst().node.removeFromParentNode() }
    count("bagDropped")
  }

  private func updateBags() {
    guard !droppedBags.isEmpty else { return }
    let t = Game.now()
    for (i, b) in droppedBags.enumerated() {
      b.node.simdPosition = b.at + simd_float3(0, 0.03 * Float(sin((t - b.since) * 2.2)), 0)
      b.node.childNodes.first?.simdOrientation = simd_quatf(angle: 0.12 * Float(sin((t - b.since) * 1.7 + Double(i))), axis: simd_float3(0, 0, 1))
    }
    var near = false
    var take: Int?
    for (i, b) in droppedBags.enumerated() {
      let toBag = b.node.simdWorldPosition - camPos
      let d = simd_length(toBag)
      if d < 1.6 { near = true }
      guard d < Game.bagReach, t - lastHandTime < 0.3, let h = lastHandAt else { continue }
      let toHand = h - camPos
      guard simd_length(toHand) > 0.05 else { continue }
      let cosA = simd_dot(simd_normalize(toHand), toBag / d)
      if cosA > cos(Game.bagAimDeg * .pi / 180) { take = i; break }
    }
    if let i = take { collectBag(i) } else if near && t - bagHintAt > 8 {
      bagHintAt = t
      say("走近紙袋，伸手碰它就能收起來", secs: 2.5)
    }
  }

  private func collectBag(_ i: Int) {
    let b = droppedBags.remove(at: i)
    bagsCollected += 1
    count("bagCollected")
    haptic.impactOccurred(intensity: 0.6)
    burst(b.node.simdWorldPosition, UIColor(red: 1, green: 0.95, blue: 0.75, alpha: 1), count: 140, mine: false)
    hud.shout("收集到紙袋！共 \(bagsCollected) 個", color: UIColor(red: 1, green: 0.92, blue: 0.7, alpha: 1), secs: 1.3)
    let n = b.node
    let from = n.simdWorldPosition
    var age: Float = 0
    n.constraints = []
    // it shrinks into her hand
    addEffect(n, parent: n.parent) { [weak self] dt in
      guard let self = self else { return false }
      age += dt
      let s = min(1, age / 0.3)
      let to = self.lastHandAt ?? (self.camPos - self.camUp * 0.2)
      n.simdPosition = from + (to - from) * s
      n.simdScale = simd_float3(repeating: 1 - 0.9 * s)
      return s < 1
    }
  }

  // how it moves: calm for a moment after it appears, then hops between spots around where it appeared
  static let monsterSpeed: Float = 0.35, monsterFastSpeed: Float = 0.5, monsterRoam: Float = 0.7, monsterCalmSecs: Double = 2
  private var home = simd_float3(0, 0, 0)
  private var goal: simd_float3?
  private var restUntil: Double = 0
  private var hopPhase: Float = 0
  private var flashUntil: Double = 0

  /// a spot to hop to near where it appeared, on the same surface it stands on: on a table it stays on the table
  /// instead of walking off the edge and hanging in the air (seen in (31), 12-21)
  private func pickGoal() -> simd_float3 {
    let y = target.simdPosition.y
    for _ in 0..<12 {
      let a = Float.random(in: 0..<(2 * .pi)), r = Float.random(in: 0.2...Game.monsterRoam)
      var p = home + simd_float3(cos(a) * r, 0, sin(a) * r)
      p.y = y
      if simd_length(simd_float2(p.x - camPos.x, p.z - camPos.z)) < Game.minTargetDistance { continue }
      if standsOnSurface, let f = surfaceBelow {
        // the spot and the middle of the way there must both be on the same surface
        guard let gy = f(p), abs(gy - y) < Game.sameSurface,
              let my = f((p + target.simdPosition) / 2), abs(my - y) < Game.sameSurface else { continue }
        p.y = gy
      }
      return p
    }
    return target.simdPosition
  }
  /// placed on a surface ARKit found (not floated ahead for want of one), so it keeps to surfaces
  private var standsOnSurface = false
  static let sameSurface: Float = 0.06
  private var lastGroundCheck: Double = 0
  /// keep its feet on the surface under it as ARKit refines that surface's height (checked twice a second)
  private func followGround(_ t: Double) {
    guard let f = surfaceBelow, t - lastGroundCheck >= 0.5 else { return }
    lastGroundCheck = t
    let p = target.simdPosition
    if !standsOnSurface {
      // put down without a surface under it (she looked straight ahead): once ARKit finds the floor or a table
      // under it, it steps down onto it ((33) 12-21: it hung in the air)
      guard let y = f(p + simd_float3(0, 0.15, 0)) else { return }
      target.simdPosition.y = y
      home.y = y
      goal?.y = y
      standsOnSurface = true
      count("landed")
      return
    }
    guard let y = f(p), abs(y - p.y) < 0.15, abs(y - p.y) > 0.003 else { return }
    target.simdPosition.y = y
    home.y = y
    goal?.y = y
  }

  private func moveMonster(_ dt: Float) {
    guard targetPlaced, targetAlive else { return }
    let t = Game.now()
    followGround(t)
    if let r = rhythm { rhythmPose(r, t); return }
    if rhythmLevel != nil { return } // waiting for the song: it stands still
    var moving = false
    if t >= restUntil && !charging {
      if goal == nil { goal = pickGoal() }
      if let g = goal {
        let to = g - target.simdPosition
        let d = simd_length(to)
        let speed = monsterBagged ? Game.monsterSpeed : Game.monsterFastSpeed
        let step = speed * dt * (t < flashUntil + 0.6 ? 2 : 1) // it scurries off when hit
        if d <= step {
          target.simdPosition = g
          goal = nil
          restUntil = t + Double.random(in: monsterBagged ? 0.5...1.6 : 0.3...1.0)
        } else {
          target.simdPosition += to / d * step
          moving = true
        }
      }
    }
    if moving {
      hopPhase += dt * 2 * .pi * 2.4
      let h = abs(sin(hopPhase))
      face.simdPosition = simd_float3(0, Game.bodyY + 0.045 * h, 0)
      face.simdScale = simd_float3(1 + 0.04 * (1 - h), 1 - 0.06 * (1 - h), 1)
      for (i, a) in arms.enumerated() { let sgn: Float = i == 0 ? 1 : -1; a.simdOrientation = simd_quatf(angle: sgn * 0.35 * sin(hopPhase * 2), axis: simd_float3(0, 0, 1)) }
    } else {
      hopPhase = 0
      let b = Float(sin(t * 3))
      face.simdPosition = simd_float3(0, Game.bodyY, 0)
      face.simdScale = simd_float3(1 - 0.012 * b, 1 + 0.015 * b, 1) // breathing
      for (i, a) in arms.enumerated() { let sgn: Float = i == 0 ? 1 : -1; a.simdOrientation = simd_quatf(angle: sgn * 0.12 * b, axis: simd_float3(0, 0, 1)) }
    }
    if arms.count > 1 {
      let since = Float(t - throwAt)
      if charging {
        let up = Float(min(1, (Game.windUpSecs - max(0, nextShot - t)) / 0.35))
        arms[1].simdOrientation = simd_quatf(angle: 0.75 * up, axis: simd_float3(0, 0, 1)) * simd_quatf(angle: -0.5 * up, axis: simd_float3(1, 0, 0))
      } else if since < 0.35 {
        arms[1].simdOrientation = simd_quatf(angle: 0.9 * sin(.pi * since / 0.35), axis: simd_float3(1, 0, 0))
      }
    }
    if t < flashUntil {
      bodyMats.forEach { $0.emission.contents = UIColor(white: 0.75, alpha: 1) }
    } else if !charging {
      bodyMats.forEach { $0.emission.contents = UIColor.black }
    }
  }

  var targetCenter: simd_float3 { face.simdWorldPosition }
  /// the spot its feet stand on
  var targetFeet: simd_float3 { target.simdWorldPosition }
  /// where to aim, when there is a target standing
  var aimTarget: simd_float3? { targetPlaced && targetAlive ? targetCenter : nil }

  /// put the target on a surface point, never closer than 1 m
  func placeTarget(at point: simd_float3, onSurface: Bool = false) {
    var p = point
    let c = camPos
    var flat = simd_float2(p.x - c.x, p.z - c.z)
    let d = simd_length(flat)
    if d < Game.minTargetDistance {
      if d < 0.05 { flat = simd_normalize(simd_float2(camForward.x, camForward.z) + simd_float2(0, -0.0001)) } else { flat /= d }
      var back = p
      back.x = c.x + flat.x * Game.minTargetDistance
      back.z = c.z + flat.y * Game.minTargetDistance
      if onSurface, let f = surfaceBelow {
        // moved back to 1 m only where there is still surface under it (a near table's edge would leave it in
        // the air); otherwise it stays on the spot found, a little closer than 1 m
        if let y = f(back), abs(y - p.y) < Game.sameSurface { back.y = y; p = back }
      } else {
        p = back
      }
    }
    standsOnSurface = onSurface
    lastGroundCheck = 0
    target.simdPosition = p
    target.isHidden = false
    targetPlaced = true
    targetAlive = true
    targetHp = Game.maxHp
    nextShot = Game.now() + Game.firstAttackAfter
    dropHeldBomb()
    home = p; goal = nil; restUntil = Game.now() + Game.monsterCalmSecs
    bagOn()
    burst(p + simd_float3(0, 0.05, 0), UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), count: 200)
    say("雞排怪出現了！點一下螢幕可以換位置", secs: 3)
  }

  /// no surface found in front: 1.8 m ahead, at the floor's height if ARKit has found the floor, else at a guess
  /// 1.2 m under the eyes; it steps onto a surface once one is found under it (followGround)
  func placeTargetAhead() {
    let f = simd_normalize(simd_float3(camForward.x, 0, camForward.z) + simd_float3(0, 0, -0.0001))
    var p = camPos + f * 1.8
    p.y = floorY ?? camPos.y - 1.2
    placeTarget(at: p)
  }

  private func hitTarget(_ dmg: Float) {
    guard targetPlaced, targetAlive else { return }
    count("hit")
    // 節奏模式: the beat judges the damage; a hit only flashes
    if rhythm != nil { flashUntil = Game.now() + 0.12; return }
    targetHp = max(0, targetHp - dmg)
    // it flashes and scurries off somewhere else (under a steady laser it blinks, not stays white)
    if Game.now() >= flashUntil + 0.25 {
      goal = pickGoal(); restUntil = 0
      flashUntil = Game.now() + 0.12
    }
    if targetHp > 0 && monsterBagged && targetHp <= Game.maxHp / 2 { knockBagOff() }
    if targetHp <= 0 {
      targetAlive = false
      dropHeldBomb()
      warnOrb.isHidden = true
      burst(targetCenter, UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), count: 600)
      hud.shout("打倒雞排怪！", color: UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1), secs: 1.5)
      target.isHidden = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
        guard let self = self, self.targetPlaced else { return }
        self.targetHp = Game.maxHp
        self.targetAlive = true
        self.target.simdPosition = self.home
        self.goal = nil
        self.restUntil = Game.now() + Game.monsterCalmSecs
        self.bagOn()
        self.target.isHidden = false
        self.nextShot = Game.now() + Game.firstAttackAfter
      }
    }
  }

  // its attack (asked 12-17 after (27)): on a fixed beat, every `attackEvery` seconds, it raises its right arm with
  // an oil drop growing in its hand (the wind-up), then throws the oil-drop bomb at her in an arc
  static let attackEvery: Double = 6, windUpSecs: Double = 1.2, firstAttackAfter: Double = 4
  private var heldBomb: SCNNode?
  private var throwAt: Double = -10
  /// the oil-drop bomb in flight, for the Mac test
  private(set) weak var flyingBomb: SCNNode?
  static let throwHand = simd_float3(0.085, 0.1, 0) // the right hand, in its arm's space

  private func updateTarget() {
    guard targetPlaced, targetAlive, rhythm == nil, rhythmLevel == nil else { return }
    let t = Game.now()
    let left = nextShot - t
    if left < Game.windUpSecs && !charging {
      charging = true
      count("windUp")
      hud.shout("雞排怪舉手了！張開手掌開盾", color: UIColor(red: 1, green: 0.78, blue: 0.35, alpha: 1), secs: 1.1)
      if arms.count > 1 {
        let b = Game.oilBomb()
        b.simdPosition = Game.throwHand + simd_float3(0, 0.03, 0)
        b.simdScale = simd_float3(repeating: 0.3)
        arms[1].addChildNode(b)
        heldBomb = b
      }
    }
    if charging, let b = heldBomb {
      let k = Float(1 - max(0, left) / Game.windUpSecs)
      b.simdScale = simd_float3(repeating: 0.3 + 0.7 * k)
    }
    if left <= 0 {
      charging = false
      // a fixed beat: the next throw is one beat after this one was due, not after a random wait
      nextShot += Game.attackEvery
      if nextShot < t { nextShot = t + Game.attackEvery }
      throwAt = t
      let from = heldBomb?.simdWorldPosition ?? targetCenter
      heldBomb?.removeFromParentNode(); heldBomb = nil
      count("oilBomb")
      incomingOilBomb(from: from)
    }
  }

  private func dropHeldBomb() {
    heldBomb?.removeFromParentNode(); heldBomb = nil
    charging = false
  }

  /// the oil-drop bomb, our own design: a glossy amber drop of hot oil with a white shine, a darker amber heart and a
  /// small sizzling spark at its tip (pointing up; in flight the tip trails behind)
  static func oilBomb() -> SCNNode {
    let n = SCNNode()
    let amber = SCNMaterial()
    amber.lightingModel = .phong
    amber.diffuse.contents = UIColor(red: 0.98, green: 0.68, blue: 0.12, alpha: 1)
    amber.emission.contents = UIColor(red: 0.45, green: 0.22, blue: 0.0, alpha: 1)
    amber.specular.contents = UIColor.white
    amber.shininess = 60
    amber.transparency = 0.93
    func lit(_ g: SCNGeometry) -> SCNNode {
      let p = SCNNode(geometry: g)
      p.categoryBitMask |= Game.monsterLight
      return p
    }
    let ball = SCNSphere(radius: 0.03); ball.materials = [amber]
    n.addChildNode(lit(ball))
    let tip = SCNCone(topRadius: 0.0, bottomRadius: 0.026, height: 0.04); tip.materials = [amber]
    let tn = lit(tip); tn.simdPosition = simd_float3(0, 0.03, 0); n.addChildNode(tn)
    let heart = SCNSphere(radius: 0.016)
    heart.materials = [Game.flat(UIColor(red: 0.75, green: 0.36, blue: 0.02, alpha: 1))]
    let hn = SCNNode(geometry: heart); hn.simdPosition = simd_float3(0, -0.004, 0); hn.opacity = 0.55; n.addChildNode(hn)
    let shine = SCNSphere(radius: 0.0075); shine.materials = [Game.flat(.white)]
    let sn = SCNNode(geometry: shine); sn.simdPosition = simd_float3(-0.012, 0.012, 0.024); n.addChildNode(sn)
    let spark = Game.glow(UIColor(red: 1, green: 0.55, blue: 0.1, alpha: 1), size: 0.05)
    spark.simdPosition = simd_float3(0, 0.055, 0)
    spark.name = "spark"
    n.addChildNode(spark)
    return n
  }

  private func incomingOilBomb(from start: simd_float3, secs: Double? = nil, blocked: (() -> Bool?)? = nil) {
    let node = Game.oilBomb()
    node.simdPosition = start
    // little drops of oil trailing behind it
    let trail = SCNParticleSystem()
    trail.particleImage = Game.glowImage(.white)
    trail.particleColor = UIColor(red: 1, green: 0.72, blue: 0.2, alpha: 1)
    trail.birthRate = 40; trail.particleLifeSpan = 0.35; trail.particleSize = 0.012
    trail.particleVelocity = 0.05; trail.spreadingAngle = 180
    trail.blendMode = .additive
    trail.emitterShape = SCNSphere(radius: 0.01)
    node.addParticleSystem(trail)
    flyingBomb = node
    var s: Float = 0
    let dur = Float(secs ?? max(0.75, Double(simd_distance(start, camPos)) / 3.2))
    var last = start
    addEffect(node) { [weak self] dt in
      guard let self = self else { return false }
      s += dt / dur
      // it lands just in front of her (arm's length), following her head as it flies
      let goal = self.camPos - self.camUp * 0.1
      let back = simd_normalize(start - goal + simd_float3(0, 0.0001, 0))
      let end = goal + back * 0.7
      let p = start + (end - start) * min(1, s) + simd_float3(0, 0.45 * 4 * s * (1 - s), 0)
      node.simdPosition = p
      let v = p - last; last = p
      if simd_length(v) > 1e-5 { node.simdOrientation = simd_quatf(from: simd_float3(0, 1, 0), to: -simd_normalize(v)) }
      let d = simd_distance(p, goal)
      node.simdScale = simd_float3(repeating: 1.5 * Float(min(1, max(0.45, (d - 0.4) / 1.0))))
      if let sp = node.childNode(withName: "spark", recursively: false) { sp.opacity = CGFloat(0.6 + 0.4 * Float.random(in: 0...1)) }
      if s >= 1 {
        let oil = UIColor(red: 1, green: 0.72, blue: 0.18, alpha: 1)
        if let judged = blocked {
          // 節奏模式: the beat already decided; a late judgement shows as a plain splash
          if judged() == true {
            self.burst(p, UIColor(red: 0.8, green: 0.89, blue: 1, alpha: 1), mine: false)
            self.burst(p, oil, count: 120, mine: false)
          } else {
            self.burst(p, oil, count: 200, mine: false)
          }
          return false
        }
        if Game.now() < self.shieldUntil {
          self.burst(p, UIColor(red: 0.8, green: 0.89, blue: 1, alpha: 1), mine: false)
          self.burst(p, oil, count: 120, mine: false)
          self.hud.shout("擋住了！", color: UIColor(red: 0.8, green: 0.89, blue: 1, alpha: 1), secs: 0.8)
        } else {
          self.burst(p, oil, count: 260, mine: false)
          self.hp = max(0, self.hp - Game.targetShot)
          self.hud.flash(.red)
          self.haptic.impactOccurred(intensity: 1)
          self.say("被油滴炸彈打中 −\(Int(Game.targetShot))")
          if self.hp <= 0 { self.knockedOut() }
        }
        return false
      }
      return true
    }
  }

  // ---------- spells ----------
  /// a ball of fire: white-hot core, orange glow, flames licking up and a little smoke (FireArt)
  private func fireballNode(_ color: UIColor, mine: Bool) -> SCNNode {
    FireArt.node(radius: 0.09, base: mine ? Game.overHandOrder : 0)
  }

  // ---------- where a fireball lands (asked 12-17: 「我的火球砸到不同地方 要有幾秒鐘的地面、牆壁、物品損傷效果」) ----------
  /// Finds the first real surface along a straight line (from, direction, longest distance): its point and the
  /// way it faces. The phone fills this in with ARKit (floors, walls, table tops and things it can make out); nil
  /// when nothing is found.
  var surfaceHit: ((simd_float3, simd_float3, Float) -> (point: simd_float3, normal: simd_float3)?)?
  /// the height of the flat surface (floor, table) under a point, looked for from 0.4 m above it down to 1.2 m
  /// below; nil where ARKit has found nothing there (past a table's edge). Filled in by the view.
  var surfaceBelow: ((simd_float3) -> Float?)?
  /// the floor's height, from the lowest flat surface the phone found, for when the line finds nothing else
  var floorY: Float?
  /// what the last fireball that missed hit: for the log
  var onImpact: (([String: Any]) -> Void)?
  static let markSecs: Float = 5
  private(set) var marksShown = 0
  private var marks: [SCNNode] = []
  var liveMarks: [SCNNode] { marks.filter { $0.parent != nil } }

  /// where a fireball thrown from `start` along `dir` meets a surface, if anything is in the way within 8 m
  private func fireballLanding(from start: simd_float3, dir: simd_float3) -> (point: simd_float3, normal: simd_float3, way: String)? {
    if let f = surfaceHit, let h = f(start, dir, 8) { return (h.point, simd_normalize(h.normal), "surface") }
    let fy = floorY ?? (targetPlaced ? home.y : nil)
    if let y = fy, dir.y < -0.03 {
      let k = (y - start.y) / dir.y
      if k > 0.1 && k < 8 { return (start + dir * k, simd_float3(0, 1, 0), "floor") }
    }
    return nil
  }

  /// the burn mark: a charred, cracked patch with glowing embers that cool, a flash and a puff of smoke, lying flat
  /// on the surface. It stays for `markSecs` and fades away.
  private func scorch(at p: simd_float3, normal n: simd_float3, way: String, dist: Float) {
    marksShown += 1
    let kind = n.y > 0.6 ? "floor" : n.y < -0.6 ? "ceiling" : "wall"
    say(kind == "floor" ? "火球砸到地上" : kind == "ceiling" ? "火球砸到天花板" : "火球砸到牆上", secs: 1.2)
    onImpact?(["surface": kind, "way": way, "dist": Recorder.r2(dist), "at": [Recorder.r2(p.x), Recorder.r2(p.y), Recorder.r2(p.z)]])
    let art = ImpactArt.art
    let node = SCNNode()
    // a little off the surface toward her, so it is not lost in it
    node.simdPosition = p + n * 0.006
    node.simdOrientation = simd_quatf(from: simd_float3(0, 0, 1), to: n) * simd_quatf(angle: Float.random(in: 0..<(2 * .pi)), axis: simd_float3(0, 0, 1))
    let sz: CGFloat = 0.5
    let charMat = Game.painted(art.char)
    charMat.writesToDepthBuffer = false
    charMat.isDoubleSided = true
    let ch = SCNNode(geometry: SCNPlane(width: sz, height: sz)); ch.geometry?.materials = [charMat]; ch.renderingOrder = 20
    let emberMat = Game.additive(art.embers)
    emberMat.writesToDepthBuffer = false
    emberMat.isDoubleSided = true
    let em = SCNNode(geometry: SCNPlane(width: sz, height: sz)); em.geometry?.materials = [emberMat]; em.renderingOrder = 21
    node.addChildNode(ch); node.addChildNode(em)
    // the bright flash where it struck
    let flash = Game.glow(UIColor(red: 1, green: 0.6, blue: 0.2, alpha: 1), size: 0.5)
    flash.simdPosition = simd_float3(0, 0, 0.04)
    node.addChildNode(flash)
    // a puff of grey smoke rising off it
    let smoke = SCNParticleSystem()
    smoke.particleImage = Game.glowImage(.white)
    smoke.particleColor = UIColor(white: 0.35, alpha: 0.5)
    smoke.birthRate = 30; smoke.emissionDuration = 1.6; smoke.loops = false
    smoke.particleLifeSpan = 1.4; smoke.particleSize = 0.06; smoke.particleSizeVariation = 0.03
    smoke.particleVelocity = 0.25; smoke.spreadingAngle = 25
    smoke.emittingDirection = SCNVector3(0, 0, 1)
    smoke.acceleration = SCNVector3(0, 0, 0)
    smoke.emitterShape = SCNSphere(radius: 0.05)
    smoke.blendMode = .alpha
    smoke.particleColorVariation = SCNVector4(0, 0, 0.1, 0)
    em.addParticleSystem(smoke)
    burst(p + n * 0.03, UIColor(red: 1, green: 0.42, blue: 0.1, alpha: 1), count: 160)
    marks.append(node)
    if marks.count > 8 { marks.removeFirst().removeFromParentNode() }
    var age: Float = 0
    addEffect(node) { dt in
      age += dt
      flash.opacity = CGFloat(max(0, 1 - age / 0.35))
      // the embers glow, flicker a little and cool down over about 2.5 s
      let hot = max(0, 1 - age / 2.5)
      em.opacity = CGFloat(hot * (0.85 + 0.15 * Float.random(in: 0...1)))
      // the char stays, then fades out over the last 1.5 s
      ch.opacity = CGFloat(min(1, max(0, (Game.markSecs - age) / 1.5)))
      return age < Game.markSecs
    }
  }

  /// for the Mac test: throw a fireball straight ahead, as the gesture does
  func throwFireballForTest() { castFireball(from: nil) }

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
    // the straight line it flies along: where (if anywhere) it will strike the room
    let landing = fireballLanding(from: start, dir: dir)
    let landAt = landing.map { simd_distance($0.point, start) } ?? .infinity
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
        if self.rhythm == nil { self.say("打中雞排怪 −\(Int(Game.fireDamage))") }
        return false
      }
      if let l = landing, gone >= landAt {
        self.scorch(at: l.point, normal: l.normal, way: l.way, dist: landAt)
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
    shieldUntil = t + (rhythm != nil ? Game.rhythmShieldSecs : Game.shieldSecs)
    shieldCoolUntil = t + (rhythm != nil ? Game.rhythmShieldSecs + 0.05 : Game.shieldCooldown)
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
    beamStartedAt = t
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
    // 節奏模式: a short zap, so the next laser beat needs a new point
    if rhythm != nil && Game.now() - beamStartedAt > Game.rhythmZapSecs { stopBeam(); beamCoolUntil = Game.now() + 0.1; return }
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
        say("雷射打中雞排怪 −\(Int(dmg))", secs: 0.6)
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
  /// the palm that just threw a fireball raises no shield until the hand changes (12-21)
  /// (her 0.1.0 (22) log: fist then open, the shield never came while the hand stayed open)
  private var palmUsed = false
  private var palmUsedAt: Double = -10
  /// 0.35 s in (24)/(25) made the shield come about 0.42 s after the palm opened (her (25) log); since (25) the
  /// fireball needs a fist held 0.4 s, so a short wait no longer mixes the two up
  static let shieldAfterFire: Double = 0.22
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
    lastPictureT = pictureT ?? t
    // 節奏模式: an open palm newly held up counts as a block when the beat asks for one (not the fist opening into a
    // fireball), whether or not a shield is already up
    let palmAgreed = kind == "palm" && votes >= Game.quickNeed
    // 節奏模式: the move due now decides what an open hand means (after (34) 12-21: a fist opened on a fireball
    // beat was taken for a block, and her fists seen side on often read as nothing)
    let wants = rhythmWants(t)
    let fireWanted = wants == .fire && t - fistSeenAt <= Game.rhythmFistWithin
    if palmAgreed && !prevPalmAgreed && (wants == .block || (!fistReady(t) && !fireWanted)) {
      rhythmAct(.block, at: firstSeen["palm"] ?? t)
      palmHeldSince = firstSeen["palm"] ?? t
    }
    if palmAgreed { palmLastSeen = t; if palmHeldSince == nil { palmHeldSince = firstSeen["palm"] ?? t } }
    prevPalmAgreed = palmAgreed
    palmRun = h.palm && h.aim == nil ? palmRun + 1 : 0
    if let at = h.palmAt ?? h.fistAt ?? h.handAt { lastHandAt = at; lastHandTime = t }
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
        rhythmAct(.laser, at: firstSeen["point"] ?? t)
        startBeam(from: aim.from, dir: aim.dir, ms: ms)
      } else {
        showCharge("point", at: aim.from, votes: votes)
      }
      return
    }
    // fireball, way 1: a throw (fast hand move; easier right after a fist)
    // not right after a shield (in (35) 12-21 the hand closing 0.2 s after a shield threw a fireball), and in 節奏模式
    // only when a fireball is due
    let throwAllowed = rhythm != nil ? wants == .fire : (fireWanted || t - palmLastSeen > 0.3)
    if throwAllowed, t >= fireCoolUntil, let thrown = throwMove(t) {
      fireCoolUntil = t + Game.fireCooldown
      fistSeenAt = -10
      hideCharge()
      lastFireWay = "throw"
      rhythmAct(.fire, at: lastPictureT ?? t)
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
    if h.palm && palmRun >= 2 && (fistReady(t) || fireWanted) && wants != .block && t >= fireCoolUntil {
      fireCoolUntil = t + Game.fireCooldown
      let ms = castMs("palm")
      let from = fistSeenPos ?? h.handAt
      fistSeenAt = -10
      palmUsed = true
      palmUsedAt = t
      hideCharge()
      lastFireWay = "open"
      rhythmAct(.fire, at: firstSeen["palm"] ?? t)
      castFireball(from: from, ms: ms)
      return
    }
    if h.palm && (fistReady(t) || fireWanted) && wants != .block {
      // opening: one more detection decides it is a fireball, not a shield
      showCharge("fist", at: fistSeenPos ?? h.handAt, votes: 3)
      return
    }
    if h.palm && t < shieldUntil {
      moveShield(center: h.palmAt, edge: h.palmEdgeAt)
      // 節奏模式: held open, the shield simply stays up (it was cast again every 0.75 s in (34))
      if rhythm != nil { shieldUntil = t + Game.rhythmShieldSecs; shieldCoolUntil = shieldUntil + 0.05 }
    }
    if h.palm {
      // the open hand that just threw a fireball raises no shield until the hand changes (put down, closed or
      // pointing): she asked for that 12-21 after (33), in free play too (it replaces her (22) wish)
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

  // ---------- 節奏模式 (asked 12-21) ----------
  /// set by the view before the play: nil is free play
  var rhythmLevel: Rhythm.Level? { didSet { if rhythmLevel != nil { nextShot = .infinity } } }
  private(set) var rhythm: Rhythm?
  private(set) var rhythmResult: Rhythm.Result?
  /// told when the song is about to start (the view starts the music), and of each beat judged and the end (log)
  var onRhythmStart: ((Rhythm) -> Void)?
  var onRhythmEvent: ((String, [String: Any]) -> Void)?
  var onRhythmBlip: ((Bool) -> Void)?
  static let rhythmShieldSecs: Double = 0.7, rhythmZapSecs: Double = 0.5, rhythmLeadIn: Double = 3
  private var prevPalmAgreed = false
  /// 節奏模式: since when the open hand has been held up (picture time), and when it was last seen
  private var palmHeldSince: Double?
  private var palmLastSeen: Double = -10
  /// a fist seen this recently, then an open hand on a fireball beat, is the fireball (no long hold needed)
  static let rhythmFistWithin: Double = 1.2

  /// the move due around now (within its Good window and a little more for the camera), if any
  private func rhythmWants(_ t: Double) -> Rhythm.Kind? {
    guard let r = rhythm else { return nil }
    for n in r.notes where n.grade == nil {
      if n.time - t > r.goodWindow + 0.25 { break }
      if abs(n.time - t) <= r.goodWindow + 0.25 { return n.kind }
    }
    return nil
  }
  private var lastPictureT: Double?
  private var beamStartedAt: Double = 0
  private var crown: SCNNode?
  private var cueText = "", cueColor = UIColor.white
  private var lastJudgeText = "", lastJudgeUntil: Double = 0, lastJudgeAt: Double = -10
  private var lastJudgeColor = UIColor.white

  /// what the rhythm overlay shows now: the coming moves as shrinking rings, the beat, the count-in, the last
  /// judgement (asked 12-21 after (33): playable by looking alone, with the sound off)
  private func rhythmView(_ t: Double) -> Hud.RhythmView? {
    guard let r = rhythm else { return nil }
    var marks: [Hud.RhythmMark] = []
    var due: Rhythm.Kind?
    for n in r.notes where n.grade == nil {
      let left = n.time - t
      if left < -0.2 { continue }
      if left > 4 * r.beatSecs { break }
      // a ring shows from one beat before the move's pattern starts
      let approach = Double(Rhythm.lead(n.kind) + 1) * r.beatSecs
      if left > approach { continue }
      if marks.count < 4 { marks.append(Hud.RhythmMark(kind: n.kind, left: left, approach: approach)) }
      if due == nil && left >= -0.1 && left < r.beatSecs { due = n.kind }
    }
    var v = Hud.RhythmView(marks: marks, beatPhase: t >= r.start ? r.beatPhase(t) : 0, dueKind: due)
    // 3, 2, 1 before wave 1 (wherever the lesson leaves it)
    let w1 = r.sections.first { $0.wave == 1 }.map { $0.startBar * 4 } ?? 16
    let b = Int(floor((t - r.start) / r.beatSecs)) - w1
    switch b {
    case -3: v.countdown = "3"
    case -2: v.countdown = "2"
    case -1: v.countdown = "1"
    case 0: v.countdown = "開始！"
    default: v.countdown = nil
    }
    // the lesson's words over the circle: what the monster shows, then her turn
    if let n = r.showing(t), n.practice {
      let words: [Rhythm.Kind: (show: String, you: String)] = [
        .block: ("看：嘿、嘿、丟 → 落地時張開手", "換你！落地時張開手擋 ✋"),
        .fire: ("看：呼、呼 → 張大嘴時出招", "換你！握拳 ✊ 再張開"),
        .laser: ("看：左跳、右跳 → 停住時出招", "換你！停住時比手指 ☝️")]
      v.tip = n.demo ? words[n.kind]?.show : words[n.kind]?.you
    }
    if t - lastJudgeAt < 0.7 {
      v.judge = lastJudgeText; v.judgeColor = lastJudgeColor; v.judgeAge = t - lastJudgeAt
    }
    v.combo = r.combo
    return v
  }

  private func updateRhythm() {
    let t = Game.now()
    if let level = rhythmLevel, rhythm == nil, rhythmResult == nil, targetPlaced {
      let r = Rhythm(level: level, start: t + Game.rhythmLeadIn)
      rhythm = r
      dropHeldBomb()
      target.isHidden = true // it comes out with the first wave
      mp = Game.maxMp
      onRhythmEvent?("rhythmStart", ["level": level.rawValue, "bpm": r.bpm, "notes": r.notes.count,
                                     "seconds": (r.endTime - r.start).rounded()])
      onRhythmStart?(r)
      hud.shout(level == .kid ? "節奏模式・小朋友" : "節奏模式・大人", color: UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1), secs: 2)
    }
    guard let r = rhythm else { return }
    mp = Game.maxMp // moves cost nothing here: only the timing counts
    keepMonsterNear(t)
    // an open hand held up through a bomb beat blocks it (after (34): she kept it open and got a Miss)
    if t - palmLastSeen > 0.3 { palmHeldSince = nil }
    if let since = palmHeldSince, let e = r.held(.block, since: since, now: t) { handle(e, r, t) }
    for e in r.update(t) { handle(e, r, t) }
  }

  /// 節奏模式 is played by watching the monster, so it stays near and in sight: in (35) 12-21 it ended up 11 m away
  /// down a hallway, out of sight. When it is over 3.5 m away, or out of view for 1.5 s, it pops back 1.8 m ahead.
  private var outOfViewSince: Double?
  private var lastMonsterMove: Double = -10
  private func keepMonsterNear(_ t: Double) {
    guard targetPlaced, !target.isHidden, t - lastMonsterMove > 2 else { outOfViewSince = nil; return }
    let p = target.simdWorldPosition
    let to = simd_float2(p.x - camPos.x, p.z - camPos.z)
    let dist = simd_length(to)
    let fwd = simd_float2(camForward.x, camForward.z)
    var outOfView = false
    if dist > 0.05, simd_length(fwd) > 0.05 {
      outOfView = simd_dot(to / dist, simd_normalize(fwd)) < cos(70 * Float.pi / 180)
    }
    if outOfView { if outOfViewSince == nil { outOfViewSince = t } } else { outOfViewSince = nil }
    let lost = outOfViewSince.map { t - $0 > 1.5 } ?? false
    guard dist > 3.5 || lost else { return }
    let f = simd_normalize(simd_float3(camForward.x, 0, camForward.z) + simd_float3(0, 0, -0.0001))
    var np = camPos + f * 1.8
    np.y = floorY ?? p.y
    burst(p + simd_float3(0, 0.05, 0), UIColor(white: 1, alpha: 0.8), count: 120)
    target.simdPosition = np
    home = np; goal = nil; restUntil = t + Game.monsterCalmSecs
    standsOnSurface = false
    lastGroundCheck = 0
    burst(np + simd_float3(0, 0.05, 0), UIColor(red: 1, green: 0.7, blue: 0.28, alpha: 1), count: 200)
    lastMonsterMove = t
    outOfViewSince = nil
    onRhythmEvent?("monsterMoved", ["from": Recorder.r2(dist), "why": dist > 3.5 ? "far" : "outOfView"])
  }

  private func handle(_ e: Rhythm.Event, _ r: Rhythm, _ t: Double) {
    let gold = UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1)
    switch e {
    case .section(let s):
      hud.shout(s.name, color: gold, secs: 1.4)
      if (1...5).contains(s.wave) {
        // a new monster for each wave; the last one is the cutlet king, bigger, with a crown
        setKing(s.wave == 5)
        targetHp = Game.maxHp
        targetAlive = true
        bagOn()
        target.simdPosition = home
        target.isHidden = false
        burst(home + simd_float3(0, 0.1, 0), gold, count: 200)
      } else if s.wave >= 10 && target.isHidden {
        // the lesson: the monster comes out to show the moves
        setKing(false)
        targetAlive = true
        bagOn()
        target.simdPosition = home
        target.isHidden = false
        burst(home + simd_float3(0, 0.1, 0), gold, count: 200)
      }
      onRhythmEvent?("section", ["name": s.name, "wave": s.wave])
    case .cue(let n):
      switch n.kind {
      case .block:
        cueText = "張開手擋！"; cueColor = UIColor(red: 0.6, green: 0.8, blue: 1, alpha: 1)
        if arms.count > 1 {
          heldBomb?.removeFromParentNode()
          let b = Game.oilBomb()
          b.simdPosition = Game.throwHand + simd_float3(0, 0.03, 0)
          b.simdScale = simd_float3(repeating: 0.5)
          arms[1].addChildNode(b)
          heldBomb = b
        }
      case .fire: cueText = "火球！握拳再張開"; cueColor = UIColor(red: 1, green: 0.5, blue: 0.2, alpha: 1)
      case .laser: cueText = "比手指雷射！"; cueColor = UIColor(red: 1, green: 0.45, blue: 0.7, alpha: 1)
      }
    case .throwBomb(let n, let secs):
      let from = heldBomb?.simdWorldPosition ?? targetCenter
      heldBomb?.removeFromParentNode(); heldBomb = nil
      throwAt = t
      count("oilBomb")
      let id = n.id, demo = n.demo
      incomingOilBomb(from: from, secs: secs) { [weak self] in
        if demo { return true } // the lesson's showing: it bursts on the beat like a blocked bomb
        guard let g = self?.rhythm?.notes.first(where: { $0.id == id })?.grade else { return nil }
        return g != .miss
      }
    case .judged(let n, let combo):
      let color: UIColor
      switch n.grade ?? .miss {
      case .perfect: color = gold
      case .good: color = UIColor(red: 0.55, green: 0.95, blue: 0.6, alpha: 1)
      case .miss: color = UIColor(white: 0.7, alpha: 1)
      }
      let text = (n.grade ?? .miss).rawValue
      // shown big over the circle by the rhythm overlay (rhythmView)
      lastJudgeText = text; lastJudgeUntil = t + 0.6; lastJudgeColor = color; lastJudgeAt = t
      if n.grade == .miss && n.kind == .block {
        hud.flash(.red, strength: 0.2)
        haptic.impactOccurred(intensity: 0.7)
      }
      if n.grade != .miss && !n.practice {
        targetHp = Float(r.monsterHealth) * Game.maxHp
        if monsterBagged && targetHp <= Game.maxHp / 2 { shedBag() }
      }
      onRhythmBlip?(n.grade != .miss)
      var o: [String: Any] = ["kind": n.kind.rawValue, "grade": (n.grade ?? .miss).rawValue, "wave": n.wave, "combo": combo]
      if n.practice { o["practice"] = true }
      if let off = n.offsetMs { o["offsetMs"] = off }
      onRhythmEvent?("beat", o)
    case .waveEnd(let w, let down):
      dropHeldBomb()
      if down {
        burst(targetCenter, gold, count: 600)
        hud.shout(w == 5 ? "打倒雞排王！" : "打倒雞排怪！", color: gold, secs: 1.5)
      } else {
        hud.shout(w == 5 ? "雞排王跑掉了" : "雞排怪跑掉了", color: UIColor(white: 0.85, alpha: 1), secs: 1.5)
      }
      target.isHidden = true
      onRhythmEvent?("waveEnd", ["wave": w, "defeated": down])
    case .lesson(let k, let passed, let again):
      let names: [Rhythm.Kind: String] = [.block: "擋炸彈", .fire: "火球", .laser: "雷射"]
      if passed {
        lastJudgeText = "\(names[k] ?? "")學會了！"; lastJudgeColor = gold
      } else if again {
        lastJudgeText = "再練一次"; lastJudgeColor = UIColor(red: 0.6, green: 0.8, blue: 1, alpha: 1)
      } else {
        lastJudgeText = "沒關係，下一招"; lastJudgeColor = UIColor(white: 0.85, alpha: 1)
      }
      lastJudgeAt = t
      onRhythmEvent?("lesson", ["kind": k.rawValue, "passed": passed, "again": again])
    case .finished(let res):
      rhythmResult = res
      rhythm = nil
      setKing(false)
      target.isHidden = true
      hud.shout("結束！", color: gold, secs: 2)
      say(Game.resultLine(res), secs: 600)
      onRhythmEvent?("rhythmEnd", res.dict)
    }
  }

  static func resultLine(_ r: Rhythm.Result) -> String {
    "分數 \(r.score)　答對率 \(Int((r.hitRate * 100).rounded()))%　Perfect \(r.perfect)　Good \(r.good)　Miss \(r.miss)　最高連擊 \(r.maxCombo)"
  }

  /// she did a move (from the hand detections); `at` is when the camera first saw it
  private func rhythmAct(_ kind: Rhythm.Kind, at: Double) {
    guard let r = rhythm, let e = r.act(kind, at: at) else { return }
    handle(e, r, Game.now())
  }

  /// for the Mac test: what the rhythm overlay shows now
  var rhythmViewNow: Hud.RhythmView? { rhythmView(Game.now()) }
  /// a line about the beat for the recording's pictures (they have no HUD): the part, the move due, the last
  /// judgement and the combo
  var rhythmCaption: String? {
    let t = Game.now()
    guard let r = rhythm, let v = rhythmView(t) else { return nil }
    let emoji: [Rhythm.Kind: String] = [.block: "✋", .fire: "✊", .laser: "☝️"]
    var parts: [String] = []
    if let s = r.sections.last(where: { r.start + Double($0.startBar * 4) * r.beatSecs <= t }) { parts.append(s.name) }
    if let c = v.countdown { parts.append(c) }
    if let k = v.dueKind { parts.append("該出 \(emoji[k] ?? "")") }
    if let j = v.judge, v.judgeAge < 1.5 { parts.append(j) }
    if v.combo >= 2 { parts.append("\(v.combo) 連擊") }
    if let tip = v.tip { parts.append(tip) }
    return parts.joined(separator: "｜")
  }
  var recordingStats: String { rhythmCaption.map { statsText + "\n" + $0 } ?? statsText }

  /// for the Mac test: a move done at `at` without going through the hand pictures
  func rhythmTestAct(_ kind: Rhythm.Kind, at: Double) { rhythmAct(kind, at: at) }

  /// standing on its spot, bouncing to the beat; red before a fireball beat, blue before a laser beat, its arm up
  /// with a growing oil drop before a bomb
  private func rhythmPose(_ r: Rhythm, _ t: Double) {
    let ph = Float(r.beatPhase(t))
    let bounce = pow(1 - ph, 3)
    // each beat of a move's pattern is one pose, struck on the beat and eased out (asked 12-21 after (34))
    var pos = simd_float3(0, Game.bodyY + 0.03 * bounce, 0)
    var scale = simd_float3(1 + 0.05 * bounce, 1 - 0.05 * bounce, 1)
    var armUp: Float = 0
    var glow = UIColor.black
    var mouthOpen: Float = 0
    if let n = r.showing(t) {
      let step = (t - n.time) / r.beatSecs // -lead ... 0
      let beatIn = Int(floor(step + 0.0001)) // -3, -2, -1, 0
      switch n.kind {
      case .block:
        // 「嘿」 arm up, 「嘿」 higher, then the throw (the bomb lands on her beat)
        armUp = beatIn <= -3 ? 0.6 + 0.2 * bounce : beatIn == -2 ? 1 + 0.15 * bounce : 0
        heldBomb?.simdScale = simd_float3(repeating: beatIn <= -3 ? 0.7 : 1)
      case .fire:
        // 「呼」 puffs up, 「呼」 bigger and red, and on her beat it opens wide
        if beatIn <= -2 {
          scale *= 1.08; glow = UIColor(red: 0.3, green: 0.05, blue: 0, alpha: 1)
        } else if beatIn == -1 {
          scale *= 1.16; glow = UIColor(red: 0.6, green: 0.1, blue: 0, alpha: 1)
        } else {
          mouthOpen = Float(max(0, 1 - (step / 0.4)))
          glow = UIColor(red: 0.6 * CGFloat(mouthOpen), green: 0.1 * CGFloat(mouthOpen), blue: 0, alpha: 1)
        }
      case .laser:
        // hops left, hops right, then freezes (no bounce) on her beat, glowing blue
        let inBeat: Double = step - floor(step)
        let arc: Double = min(1, inBeat / 0.6)
        let hop = Float(sin(Double.pi * arc))
        if beatIn <= -2 {
          pos.x = -0.1; pos.y += 0.06 * hop
          glow = UIColor(red: 0.04, green: 0.08, blue: 0.3, alpha: 1)
        } else if beatIn == -1 {
          pos.x = 0.1; pos.y += 0.06 * hop
          glow = UIColor(red: 0.06, green: 0.12, blue: 0.45, alpha: 1)
        } else {
          pos = simd_float3(0, Game.bodyY, 0); scale = simd_float3(1, 1, 1)
          glow = UIColor(red: 0.1, green: 0.2, blue: 0.7, alpha: 1)
        }
      }
    } else if let f = r.fake(at: t) {
      // the king's fake bomb: 「嘿」「嘿」 like a real one, then it puts the drop away with a 「嗯？」
      if f.step < -1 {
        if heldBomb == nil, arms.count > 1 {
          let b = Game.oilBomb()
          b.simdPosition = Game.throwHand + simd_float3(0, 0.03, 0)
          arms[1].addChildNode(b)
          heldBomb = b
        }
        armUp = f.step < -2 ? 0.6 + 0.2 * bounce : 1 + 0.15 * bounce
      } else if heldBomb != nil {
        dropHeldBomb()
        lastJudgeText = "騙你的～"; lastJudgeColor = UIColor(white: 0.85, alpha: 1); lastJudgeAt = t
        onRhythmEvent?("fake", ["at": Recorder.r2(Float(t - r.start))])
      }
    }
    face.simdPosition = pos
    face.simdScale = scale
    mouth?.simdScale = simd_float3(1.2 + 0.8 * mouthOpen, 0.7 + 2.3 * mouthOpen, 0.3)
    if arms.count > 1 {
      arms[0].simdOrientation = simd_quatf(angle: 0.25 * bounce, axis: simd_float3(0, 0, 1))
      let since = Float(t - throwAt)
      if armUp > 0 {
        arms[1].simdOrientation = simd_quatf(angle: 0.75 * armUp, axis: simd_float3(0, 0, 1)) * simd_quatf(angle: -0.5 * armUp, axis: simd_float3(1, 0, 0))
      } else if since < 0.35 {
        arms[1].simdOrientation = simd_quatf(angle: 0.9 * sin(.pi * since / 0.35), axis: simd_float3(1, 0, 0))
      } else {
        arms[1].simdOrientation = simd_quatf(angle: -0.25 * bounce, axis: simd_float3(0, 0, 1))
      }
    }
    if t < flashUntil { glow = UIColor(white: 0.75, alpha: 1) }
    bodyMats.forEach { $0.emission.contents = glow }
  }


  /// the king: half again as big, with a gold crown
  private func setKing(_ on: Bool) {
    if on && crown == nil {
      let c = SCNNode()
      let gold = SCNMaterial()
      gold.lightingModel = .phong
      gold.diffuse.contents = UIColor(red: 1, green: 0.8, blue: 0.2, alpha: 1)
      gold.emission.contents = UIColor(red: 0.45, green: 0.3, blue: 0.0, alpha: 1)
      gold.specular.contents = UIColor.white
      let band = SCNCylinder(radius: 0.055, height: 0.022); band.materials = [gold]
      c.addChildNode(SCNNode(geometry: band))
      for i in 0..<5 {
        let a = Float(i) / 5 * 2 * .pi
        let spike = SCNCone(topRadius: 0, bottomRadius: 0.014, height: 0.04); spike.materials = [gold]
        let sn = SCNNode(geometry: spike)
        sn.simdPosition = simd_float3(cos(a) * 0.05, 0.03, sin(a) * 0.05)
        c.addChildNode(sn)
      }
      c.enumerateHierarchy { n, _ in n.categoryBitMask |= Game.monsterLight }
      c.simdPosition = simd_float3(0, 0.125, 0)
      face.addChildNode(c)
      crown = c
    }
    crown?.isHidden = !on
    target.simdScale = simd_float3(repeating: on ? 1.5 : 1)
  }

  /// 節奏模式: the bag just bursts off (no bag to pick up in the middle of a song)
  private func shedBag() {
    guard monsterBagged else { return }
    monsterBagged = false
    bag.isHidden = true
    count("bagOff")
    burst(bag.simdWorldPosition, UIColor(white: 0.95, alpha: 1), count: 160, mine: false)
  }

  /// what the HUD says during the song, or nil outside it
  private func rhythmHud(_ t: Double) -> (String, String, UIColor)? {
    if let r = rhythm {
      let sec = r.section(at: t)
      let wave = sec?.name ?? "預備"
      var bars = "\(wave)　分數 \(r.score)　連擊 \(r.combo)"
      if r.multiplier > 1 { bars += " ×\(r.multiplier)" }
      if r.currentWave > 0 && !target.isHidden { bars += "　HP \(Int((r.monsterHealth * 100).rounded()))" }
      if let n = r.showing(t), n.time > t - 0.15 {
        let left = n.time - t
        let beats = max(0, Int(ceil(left / r.beatSecs - 0.05)))
        return (bars, beats > 0 ? "\(cueText)　\(beats)" : cueText, cueColor)
      }
      if (sec?.wave ?? 0) >= 10 { return (bars, "教學：先看雞排怪示範，再換你照著做（不計分）", UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1)) }
      if t < r.start + 8 * r.beatSecs { return (bars, "先教你三招：記號縮到圓圈上就出招", UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1)) }
      return (bars, "記號縮到圓圈上就出招：✋擋　✊→張開火球　☝️雷射", UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1))
    }
    if let res = rhythmResult {
      return ("結束　分數 \(res.score)　打倒 \(res.defeated) 隻", Game.resultLine(res), UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1))
    }
    return nil
  }

  // ---------- every frame ----------
  func update(dt: Float) {
    rig.simdTransform = camera
    if mp < Game.maxMp && !beamOn { mp = min(Game.maxMp, mp + Game.mpPerSec * dt) }
    updateRhythm()
    hud.rhythm(rhythmView(Game.now()))
    updateTarget()
    moveMonster(dt)
    updateBags()
    updateBeam(dt)
    // an effect can start another one while it runs (a fireball knocking the bag off, striking a wall): those land
    // in `effects` during the loop and are kept, not dropped by the reassignment (they were before 12-17 (31))
    let running = effects
    effects = []
    var keep: [(SCNNode, (Float) -> Bool)] = []
    for e in running {
      if e.1(dt) { keep.append(e) } else { e.0.removeFromParentNode() }
    }
    effects = keep + effects
    hudT += dt
    if hudT > 0.12 { hudT = 0; drawHud() }
  }

  private func drawHud() {
    let t = Game.now()
    if let h = rhythmHud(t) {
      hud.set(bars: h.0, line: h.1, lineColor: h.2, stats: statsText)
      return
    }
    var bars = "我 \(Int(hp.rounded()))　魔力 \(Int(mp))"
    if targetPlaced { bars += "　雞排怪 \(targetAlive ? Int(targetHp.rounded()) : 0)" }
    if bagsCollected > 0 { bars += "　紙袋 \(bagsCollected)" }
    if t < shieldUntil { bars = "🛡 " + bars }
    let line: String
    let color: UIColor
    if t < msgUntil { line = msg; color = UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1) }
    else if beamOn { line = "雷射中　手放下就停（每秒 −\(Int(Game.laserMpPerSec)) 魔力）"; color = UIColor(red: 1, green: 0.56, blue: 0.64, alpha: 1) }
    else if !targetPlaced { line = "看看四周的地板或桌面，畫面穩定後雞排怪會自己出現"; color = UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1) }
    else { line = "食指指著＝雷射　握拳再張開或丟出去＝火球　張開手掌＝護盾"; color = UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1) }
    hud.set(bars: bars, line: line, lineColor: color, stats: statsText)
  }
}
