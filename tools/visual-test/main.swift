// Mac test of the real game code (built for Mac Catalyst on the GitHub Mac):
// hand photos -> Apple Vision -> the same gesture and aim code as the app -> the game -> left and right eye pictures.
// No camera and no ARKit here: the photo stands in for the camera picture and the phone sits still 1.5 m up.
// Usage: visual-test <folder with photos> <output folder>
import UIKit
import SceneKit
import Vision
import simd
import CoreVideo

let args = CommandLine.arguments
let inDir = URL(fileURLWithPath: args.count > 1 ? args[1] : "fixtures")
let outDir = URL(fileURLWithPath: args.count > 2 ? args[2] : "out")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

var clockT = 1000.0
Game.clock = { clockT }

/// what each photo should cast; photos not listed only report what happened
let expect: [String: String] = ["pointing_up": "laser", "thumbs_down": "fireball", "woman_hands": "shield", "victory": "none"]

let fovY: Float = 60 // degrees, about an iPhone main camera in landscape
let eyeGap: Float = 0.064
let device = MTLCreateSystemDefaultDevice()
print("Metal device:", device?.name ?? "none")

struct Result: Codable {
  var photo: String
  var expected: String
  var hands: [String]
  var detectMs: Double
  var laser: Int, fireball: Int, shield: Int, hit: Int
  var beamOnAtShot: Bool
  var aimFrom: [Float]?
  var aimDir: [Float]?
  var pass: Bool?
  var picture: String
}
var results: [Result] = []

// the play video and key moment sheets, made by the same code as the app's play recording
let video = PlayVideo(url: outDir.appendingPathComponent("play.mp4"))
var videoT = 0.0
var keyShots: [KeyShot] = []
var aimProblems: [String] = []
var sampleHand: Hand?
var logLines: [String] = []

func ray(_ p: CGPoint, aspect: Float, cam: simd_float4x4) -> simd_float3 {
  let t = tan(fovY * .pi / 360)
  let d = simd_float4((2 * Float(p.x) - 1) * t * aspect, (1 - 2 * Float(p.y)) * t, -1, 0)
  return simd_normalize(simd_make_float3(cam * d))
}

let files = (try? FileManager.default.contentsOfDirectory(at: inDir, includingPropertiesForKeys: nil)) ?? []
for file in files.filter({ ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }).sorted(by: { $0.path < $1.path }) {
  let name = file.deletingPathExtension().lastPathComponent
  guard let ui = UIImage(contentsOfFile: file.path), let cg = ui.cgImage else { print("skip", name); continue }
  let w = CGFloat(cg.width), h = CGFloat(cg.height)
  let vh: CGFloat = 540, vw = (vh * w / h).rounded()
  let aspect = Float(vw / vh)

  // hands, timed like on the phone
  let t0 = CFAbsoluteTimeGetCurrent()
  let seenHands = HandDetector.detect(VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]),
                                      request: HandDetector.makeRequest(), aspect: w / h)
  var ownPick = OwnHand()
  let hands = ownPick.pick(seenHands, t: 0).map { [$0] } ?? []
  print(name, "hands seen", seenHands.count, "own", hands.map(HandDetector.label))
  if name == "pointing_up", let h = hands.first { sampleHand = h }
  let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000

  let game = Game()
  let camNode = SCNNode()
  camNode.camera = SCNCamera()
  camNode.camera?.fieldOfView = CGFloat(fovY)
  camNode.camera?.zNear = 0.01
  camNode.simdPosition = simd_float3(0, 1.5, 0)
  game.scene.rootNode.addChildNode(camNode)
  game.scene.background.contents = cg
  game.camera = camNode.simdWorldTransform
  game.update(dt: 1 / 30)
  // the target 2 m ahead and a little below the eyes, where the photos' hands throw at
  game.placeTarget(at: game.camPos + simd_float3(0, -0.5, -2))

  let camM = camNode.simdWorldTransform
  let worldAt = { (p: CGPoint, depth: Float) -> simd_float3 in game.camPos + ray(p, aspect: aspect, cam: camM) * depth }
  // world point -> picture point (0...1, top left); the test camera looks straight down -z
  let project = { (w: simd_float3) -> CGPoint in
    let v = simd_make_float3(camM.inverse * simd_float4(w, 1))
    let t = tan(fovY * .pi / 360)
    return CGPoint(x: CGFloat((v.x / -v.z / (t * aspect) + 1) / 2), y: CGFloat((1 - v.y / -v.z / t) / 2))
  }
  // a pointing hand: stand the target where the finger points on screen, 1.6 m away, like a player aiming at it
  if let h = hands.first(where: { $0.isPointing }), let tip = h.p(.indexTip), let mcp = h.p(.indexMCP) {
    let dx = (tip.x - mcp.x), dy = tip.y - mcp.y
    let l = max(0.001, hypot(dx * CGFloat(aspect), dy))
    let aimPic = CGPoint(x: tip.x + dx / l * 0.12, y: tip.y + dy / l * 0.12)
    game.placeTarget(at: worldAt(aimPic, 1.6) - simd_float3(0, 0.3, 0))
  }
  let toTarget = { (w: simd_float3) -> (pic: CGPoint, world: simd_float3, picRadius: CGFloat) in
    let p = project(w), e = project(w + game.camRight * Game.faceRadius)
    return (p, w, hypot((e.x - p.x) * CGFloat(aspect), e.y - p.y))
  }
  let target = game.aimTarget.map(toTarget)
  let intent = HandAim.intent(hands, forward: game.camForward, eye: game.camPos, target: target, world: worldAt)
  print(name, "target on screen", target.map { "\($0.pic)" } ?? "-", "locked on", intent.lockedOn)
  if target != nil, hands.contains(where: { $0.isPointing }), !intent.lockedOn {
    aimProblems.append("\(name): finger on the target but no lock")
  }
  // free aim: with no target, the beam must be seen along the finger, not bent toward the middle of the picture
  let free = HandAim.intent(hands, forward: game.camForward, eye: game.camPos, target: nil, world: worldAt)
  if let a = free.aim, let fp = free.fingerPic {
    let end = project(a.from + a.dir * 3)
    let start = project(a.from)
    let bx = (end.x - start.x) * CGFloat(aspect), by = end.y - start.y
    let bl = max(1e-6, hypot(bx, by))
    let cosA = (bx * fp.dir.x + by * fp.dir.y) / bl
    let deg = acos(max(-1, min(1, cosA))) * 180 / .pi
    print(name, String(format: "free aim: beam %.1f° off the finger on screen", deg))
    if deg > 4 { aimProblems.append(String(format: "\(name): free beam %.1f° off the finger", deg)) }
    // a target well off the finger's line must not pull the beam
    if let tc = game.aimTarget {
      let side = simd_normalize(simd_cross(a.dir, game.camForward + simd_float3(0, 0.001, 0)))
      let off = tc + side * 0.7
      let o = HandAim.intent(hands, forward: game.camForward, eye: game.camPos, target: toTarget(off), world: worldAt)
      if o.lockedOn { aimProblems.append("\(name): locked onto a target 0.7 m off the finger's line") }
    }
  }

  let renderer = SCNRenderer(device: device, options: nil)
  renderer.scene = game.scene
  renderer.overlaySKScene = game.hud.makeScene()
  game.hud.layout(size: CGSize(width: vw, height: vh))

  var left: UIImage?, right: UIImage?
  var beamAtShot = false
  var firstCastStep: Int?
  // a fist only gets the fireball ready; it goes when the hand opens (a fist held at least Game.fistHoldForFire):
  // the fist photo opens after 15 detections (0.5 s)
  let opensAt = 15
  var opened = intent
  if intent.fist && intent.aim == nil { opened.fist = false; opened.palm = true }
  for step in 1...45 { // 1.5 s at 30 frames a second
    clockT += 1.0 / 30
    game.hands(step > opensAt ? opened : intent)
    game.update(dt: 1 / 30)
    if firstCastStep == nil, let c = game.debugState["counts"] as? [String: Int], c.values.contains(where: { $0 > 0 }) {
      firstCastStep = step
    }
    if step % 3 == 0 { // 10 pictures a second into the video, like the phone's 8
      renderer.pointOfView = camNode
      let frame = renderer.snapshot(atTime: 0, with: CGSize(width: vw, height: vh), antialiasingMode: .none)
      videoT += 0.1
      if let fc = frame.cgImage { video.append(fc, at: videoT, width: Recorder.shotWidth) }
      if step == 18, let j = frame.jpegData(compressionQuality: 0.7) {
        let counts = (game.debugState["counts"] as? [String: Int]) ?? [:]
        let cast = counts.filter { $0.value > 0 }.keys.sorted().joined(separator: "+")
        keyShots.append(KeyShot(t: videoT, caption: cast.isEmpty ? "認不出手勢 \(name)" : "施放 \(cast)", jpeg: j))
      }
    }
    if step == 18 { // 0.6 s: laser on, fireball on its way, shield up
      beamAtShot = (game.debugState["beamOn"] as? Bool) ?? false
      renderer.pointOfView = camNode
      left = renderer.snapshot(atTime: 0, with: CGSize(width: vw, height: vh), antialiasingMode: .none)
      let rightEye = SCNNode()
      rightEye.camera = camNode.camera
      var shift = matrix_identity_float4x4
      shift.columns.3 = simd_float4(eyeGap, 0, 0, 1)
      rightEye.simdTransform = camNode.simdWorldTransform * shift
      game.scene.rootNode.addChildNode(rightEye)
      renderer.pointOfView = rightEye
      right = renderer.snapshot(atTime: 0, with: CGSize(width: vw, height: vh), antialiasingMode: .none)
      rightEye.removeFromParentNode()
      // the shield sits on the open hand: centred on it in both eyes, and as wide as the hand
      if let sw = game.shieldWorld {
        if let pp = intent.palmPic {
          let c = project(sw.center), e = project(sw.edge)
          let off = hypot((c.x - pp.x) * CGFloat(aspect), c.y - pp.y)
          let rad = hypot((e.x - c.x) * CGFloat(aspect), e.y - c.y)
          let rv = simd_make_float3(rightEye.simdTransform.inverse * simd_float4(sw.center, 1))
          let tY = tan(fovY * .pi / 360)
          let rc = CGPoint(x: CGFloat((rv.x / -rv.z / (tY * aspect) + 1) / 2), y: CGFloat((1 - rv.y / -rv.z / tY) / 2))
          let roff = hypot((rc.x - pp.x) * CGFloat(aspect), rc.y - pp.y)
          print(name, String(format: "shield: %.3f off the hand's middle (right eye %.3f), radius %.3f picture heights", off, roff, rad))
          if off > 0.02 || roff > 0.03 { aimProblems.append(String(format: "\(name): shield %.3f / %.3f off the hand", off, roff)) }
          if rad < 0.05 { aimProblems.append(String(format: "\(name): shield radius only %.3f", rad)) }
          // the magic circle really shows: its bright blue-white rim is there all the way round
          if let cg = left?.cgImage {
            let w = cg.width, h = cg.height
            var px = [UInt8](repeating: 0, count: w * h * 4)
            px.withUnsafeMutableBytes { b in
              CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var lit = 0
            let n = 90
            for k in 0..<n {
              let ang = Double(k) / Double(n) * 2 * .pi
              var best = false
              for f in stride(from: 0.86, through: 1.04, by: 0.01) {
                let x = Int((Double(c.x) + cos(ang) * Double(rad) * f / Double(aspect)) * Double(w))
                let y = Int((Double(c.y) + sin(ang) * Double(rad) * f) * Double(h))
                guard x >= 0, y >= 0, x < w, y < h else { continue }
                let i = (y * w + x) * 4
                if Int(px[i + 2]) > 215 && Int(px[i + 2]) >= Int(px[i]) + 8 { best = true; break }
              }
              if best { lit += 1 }
            }
            let share = Double(lit) / Double(n)
            print(name, String(format: "shield rim shows on %.0f%% of the way round", share * 100))
            if share < 0.6 { aimProblems.append(String(format: "\(name): shield rim shows on only %.0f%%", share * 100)) }
          }
        } else {
          aimProblems.append("\(name): shield up but no open hand found")
        }
      }
    }
  }

  // a spell goes off on the 3rd matching detection, not after holding the hand still for a set time
  let castBy = expect[name] == "fireball" ? opensAt + 2 : Game.voteNeed
  if ["laser", "fireball", "shield"].contains(expect[name] ?? ""), let s = firstCastStep, s > castBy {
    aimProblems.append("\(name): spell went off on detection \(s), expected \(castBy)")
  }
  if let s = firstCastStep { print(name, "first spell on detection", s) }
  let counts = (game.debugState["counts"] as? [String: Int]) ?? [:]
  let labels = hands.map(HandDetector.label)
  let exp = expect[name] ?? "?"
  var pass: Bool? = nil
  switch exp {
  // a spell now has to reach the target too, not only go off
  case "laser": pass = (counts["laser"] ?? 0) > 0 && (counts["hit"] ?? 0) > 0
  case "fireball": pass = (counts["fireball"] ?? 0) > 0 && (counts["hit"] ?? 0) > 0
  case "shield": pass = (counts["shield"] ?? 0) > 0
  case "none": pass = counts.values.reduce(0, +) == 0
  default: pass = nil
  }

  // side by side, with the hand joints on the left eye
  let size = CGSize(width: vw * 2 + 8, height: vh + 70)
  let fmt = UIGraphicsImageRendererFormat()
  fmt.scale = 1
  let pic = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
    UIColor.black.setFill()
    ctx.fill(CGRect(origin: .zero, size: size))
    left?.draw(in: CGRect(x: 0, y: 0, width: vw, height: vh))
    right?.draw(in: CGRect(x: vw + 8, y: 0, width: vw, height: vh))
    let c = ctx.cgContext
    for hand in hands {
      let color: UIColor = hand.isPointing ? .systemPink : hand.isFist ? .systemOrange : hand.isOpenPalm ? .systemBlue : .white
      c.setStrokeColor(color.cgColor); c.setFillColor(color.cgColor); c.setLineWidth(2)
      let tv = { (p: CGPoint) in CGPoint(x: p.x * vw, y: p.y * vh) }
      for chain in Recorder.bones {
        let pts = chain.compactMap { hand.p($0) }.map(tv)
        guard pts.count > 1 else { continue }
        c.move(to: pts[0]); for p in pts.dropFirst() { c.addLine(to: p) }; c.strokePath()
      }
      for p in hand.pts.values.map(tv) { c.fillEllipse(in: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)) }
    }
    let line1 = "\(name)  expected: \(exp)  seen: \(labels.isEmpty ? "no hands" : labels.joined(separator: "+"))  \(String(format: "%.0f ms", ms))"
    let line2 = "cast: laser \(counts["laser"] ?? 0)  fireball \(counts["fireball"] ?? 0)  shield \(counts["shield"] ?? 0)  hit \(counts["hit"] ?? 0)  beam at shot: \(beamAtShot)  \(pass == nil ? "" : pass! ? "PASS" : "FAIL")"
    let font = UIFont.monospacedSystemFont(ofSize: 16, weight: .semibold)
    (line1 as NSString).draw(at: CGPoint(x: 10, y: vh + 10), withAttributes: [.font: font, .foregroundColor: UIColor.white])
    (line2 as NSString).draw(at: CGPoint(x: 10, y: vh + 38), withAttributes: [.font: font, .foregroundColor: pass == false ? UIColor.systemRed : UIColor.systemGreen])
  }
  let picName = "\(name).png"
  try? pic.pngData()?.write(to: outDir.appendingPathComponent(picName))
  let r3 = { (v: simd_float3) in [v.x, v.y, v.z].map { ($0 * 100).rounded() / 100 } }
  results.append(Result(photo: name, expected: exp, hands: labels, detectMs: (ms * 10).rounded() / 10,
                        laser: counts["laser"] ?? 0, fireball: counts["fireball"] ?? 0, shield: counts["shield"] ?? 0, hit: counts["hit"] ?? 0,
                        beamOnAtShot: beamAtShot, aimFrom: intent.aim.map { r3($0.from) }, aimDir: intent.aim.map { r3($0.dir) },
                        pass: pass, picture: picName))
  print(name, "expected", exp, "hands", labels, "counts", counts, "pass", pass as Any)
}

// own hand: her big hand low in the view (fingers up) against a smaller hand high up with its fingers pointing
// down, like someone across a counter; her hand must be picked, and kept while it drops out for a moment
if let base = sampleHand {
  func moved(_ h: Hand, scale: CGFloat, to c: CGPoint, flip: Bool) -> Hand {
    let m = OwnHand.middle(h)
    var p = h.pts
    for (k, v) in p {
      let dx = (v.x - m.x) * scale, dy = (v.y - m.y) * scale * (flip ? -1 : 1)
      p[k] = CGPoint(x: c.x + dx, y: c.y + dy)
    }
    return Hand(pts: p, aspect: h.aspect)
  }
  let mine = moved(base, scale: 1.0, to: CGPoint(x: 0.45, y: 0.7), flip: false)
  let theirs = moved(base, scale: 0.6, to: CGPoint(x: 0.85, y: 0.3), flip: true)
  let theirsBig = moved(base, scale: 0.85, to: CGPoint(x: 0.85, y: 0.35), flip: true)
  var o = OwnHand()
  var got: [String] = []
  let frames: [[Hand]] = [[theirs, mine], [mine, theirs], [theirsBig, mine], [theirs], [theirs], [theirsBig], [mine, theirs], [theirs, mine]]
  for (i, f) in frames.enumerated() {
    let p = o.pick(f, t: Double(i) * 0.05)
    got.append(p == nil ? "-" : abs(OwnHand.middle(p!).y - 0.7) < 0.05 ? "mine" : "theirs")
  }
  let want = ["mine", "mine", "mine", "-", "-", "-", "mine", "mine"]
  print("own hand:", got, got == want ? "ok" : "WRONG")
  if got != want { aimProblems.append("own hand: picked \(got), wanted \(want)") }
  // nobody else around: a lone hand is hers, after a long gap too
  var lone = OwnHand()
  if lone.pick([theirs], t: 0) == nil { aimProblems.append("own hand: a lone hand was not picked") }
} else {
  aimProblems.append("own hand: no pointing hand found in the photos to test with")
}

// the target never stands closer than 1 m, even when the surface hit is right under the phone
do {
  let g = Game()
  g.camera = matrix_identity_float4x4
  g.camera.columns.3 = simd_float4(0, 1.5, 0, 1)
  g.placeTarget(at: simd_float3(0.1, 1.08, -0.38))
  let d = g.targetDistance ?? 0
  print(String(format: "target distance after a 0.42 m surface hit: %.2f m", d))
  if d < Game.minTargetDistance - 0.01 { aimProblems.append(String(format: "target placed %.2f m away", d)) }
}
// the camera math used on the phone's hand queue: picture point -> world -> picture point again,
// a point straight ahead lands in the middle, a point above lands in the top half
do {
  var m = matrix_identity_float4x4
  let yaw: Float = 0.6, pitch: Float = -0.3
  let ry = simd_float4x4(simd_quatf(angle: yaw, axis: simd_float3(0, 1, 0)))
  let rx = simd_float4x4(simd_quatf(angle: pitch, axis: simd_float3(1, 0, 0)))
  m = ry * rx
  m.columns.3 = simd_float4(0.3, 1.4, -0.2, 1)
  let k = simd_float3x3(simd_float3(1450, 0, 0), simd_float3(0, 1450, 0), simd_float3(955, 722, 1))
  let cam = CameraGeometry(transform: m, intrinsics: k, size: CGSize(width: 1920, height: 1440))
  var worst: CGFloat = 0
  for p in [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.85, y: 0.9), CGPoint(x: 0.3, y: 0.7)] {
    if let back = cam.picture(cam.world(p, depth: 1.3)) { worst = max(worst, hypot(back.x - p.x, back.y - p.y)) } else { worst = 1 }
  }
  let mid = cam.picture(cam.position + cam.forward * 2) ?? .zero
  let up = cam.picture(cam.position + cam.forward * 2 + simd_make_float3(m.columns.1) * 0.3) ?? .zero
  print(String(format: "camera math: round trip off by %.5f, ahead at (%.3f, %.3f), above at y %.3f", worst, mid.x, mid.y, up.y))
  if worst > 0.001 { aimProblems.append("camera math round trip off by \(worst)") }
  if abs(mid.x - 955.0 / 1920) > 0.002 || abs(mid.y - 722.0 / 1440) > 0.002 { aimProblems.append("camera math: ahead is not the picture centre") }
  if up.y >= mid.y { aimProblems.append("camera math: a point above shows lower in the picture") }
}

// fireball gestures, as hand detections 60 times a second: a fist that opens, a throw, and what must not cast
do {
  struct Seq { let name: String; let steps: [HandIntent]; let want: [String: Int] }
  func hand(_ x: Float, _ y: Float, fist: Bool = false, palm: Bool = false, point: Bool = false, size: CGFloat = 0.12, z: Float = -0.45) -> HandIntent {
    var h = HandIntent()
    h.fist = fist; h.palm = palm
    if point { h.aim = (from: simd_float3(x, 1.5 + y, z), dir: simd_float3(0, 0, -1)) }
    h.handAt = simd_float3(x, 1.5 + y, z); h.handSize = size
    h.handPic = CGPoint(x: CGFloat(x), y: CGFloat(-y))
    if fist { h.fistAt = h.handAt }
    return h
  }
  func run(_ n: Int, _ f: (Int) -> HandIntent) -> [HandIntent] { (0..<n).map(f) }
  let still = { (k: Int) in hand(0.05, -0.1) }
  var seqs: [Seq] = []
  // fist held, then opened and kept open for 1 s: one fireball and no shield (asked 12-21 after (33))
  seqs.append(Seq(name: "fist then open", steps: run(30) { _ in hand(0.05, -0.1, fist: true) } + run(60) { _ in hand(0.05, -0.1, palm: true) },
                  want: ["fireball": 1, "shield": 0]))
  // the same, then the hand put down and opened again: now the shield
  seqs.append(Seq(name: "fireball, hand down, open again", steps: run(30) { _ in hand(0.05, -0.1, fist: true) } + run(20) { _ in hand(0.05, -0.1, palm: true) }
                    + run(10) { _ in HandIntent() } + run(30) { _ in hand(0.05, -0.1, palm: true) },
                  want: ["fireball": 1, "shield": 1]))
  // fist, opened for a moment only (0.2 s): the fireball and no shield
  seqs.append(Seq(name: "fist then quick open", steps: run(30) { _ in hand(0.05, -0.1, fist: true) } + run(12) { _ in hand(0.05, -0.1, palm: true) } + run(30) { _ in HandIntent() },
                  want: ["fireball": 1, "shield": 0]))
  // fist flickering with unclear pictures (as in her log), then opened
  seqs.append(Seq(name: "flickering fist then open", steps: run(36) { k in hand(0.05, -0.1, fist: k % 3 != 1) } + run(4) { _ in still(0) } + run(10) { _ in hand(0.05, -0.1, palm: true) },
                  want: ["fireball": 1, "shield": 0]))
  // a hand that closes for a moment (0.2 s) on its way to opening: the shield, no fireball (her 0.1.0 (24) log)
  seqs.append(Seq(name: "brief fist then open", steps: run(12) { _ in hand(0.05, -0.1, fist: true) } + run(60) { _ in hand(0.05, -0.1, palm: true) },
                  want: ["shield": 1, "fireball": 0]))
  // a fist held for 2 s: no fireball (it used to fire again every 0.9 s)
  seqs.append(Seq(name: "fist held", steps: run(120) { _ in hand(0.05, -0.1, fist: true) }, want: ["fireball": 0]))
  // open palm alone: shield, no fireball
  seqs.append(Seq(name: "palm alone", steps: run(30) { _ in hand(0.05, -0.1, palm: true) }, want: ["shield": 1, "fireball": 0]))
  // a throw: fist, then the hand moves 25 cm in 0.15 s (1.7 m/s) and opens
  seqs.append(Seq(name: "throw from fist", steps: run(15) { _ in hand(0.15, -0.15, fist: true) } + run(9) { k in hand(0.15 - Float(k) * 0.028, -0.15 + Float(k) * 0.01) },
                  want: ["fireball": 1]))
  // a fast throw with no fist before
  seqs.append(Seq(name: "throw open hand", steps: run(5) { _ in still(0) } + run(9) { k in hand(0.2 - Float(k) * 0.045, -0.1) },
                  want: ["fireball": 1]))
  // slow hand moves (5 cm in 0.2 s) and an unclear hand that stays: nothing
  seqs.append(Seq(name: "slow move", steps: run(60) { k in hand(0.05 + Float(k % 30) * 0.004, -0.1) }, want: ["fireball": 0, "shield": 0]))
  // the detection jumping between two hands 20 cm apart: not a throw
  seqs.append(Seq(name: "two hands jumping", steps: run(40) { k in hand(k % 2 == 0 ? -0.1 : 0.1, -0.1) }, want: ["fireball": 0]))
  // pointing that flickers (2 of every 3 pictures, as in her log): the laser still starts at once
  seqs.append(Seq(name: "flickering point", steps: run(30) { k in k % 3 == 1 ? still(0) : hand(0.05, -0.1, point: true) },
                  want: ["laser": 1]))
  // an open hand that flickers between open, unclear and gone: the shield still goes up, once
  seqs.append(Seq(name: "flickering palm", steps: run(40) { k in k % 2 == 1 ? (k % 4 == 1 ? still(0) : HandIntent()) : hand(0.05, -0.1, palm: true) },
                  want: ["shield": 1, "fireball": 0]))
  for sq in seqs {
    let game = Game()
    let cam = SCNNode(); cam.camera = SCNCamera(); cam.simdPosition = simd_float3(0, 1.5, 0)
    game.scene.rootNode.addChildNode(cam)
    game.camera = cam.simdWorldTransform
    game.update(dt: 1 / 60)
    var firstFire: Int?, firstShield: Int?
    for (i, h) in sq.steps.enumerated() {
      clockT += 1.0 / 60
      game.hands(h)
      game.update(dt: 1 / 60)
      if firstFire == nil, ((game.debugState["counts"] as? [String: Int])?["fireball"] ?? 0) > 0 { firstFire = i + 1 }
      if firstShield == nil, ((game.debugState["counts"] as? [String: Int])?["shield"] ?? 0) > 0 { firstShield = i + 1 }
    }
    let counts = (game.debugState["counts"] as? [String: Int]) ?? [:]
    var ok = true
    for (k, n) in sq.want where (counts[k] ?? 0) != n { ok = false }
    print("fireball gestures: \(sq.name): \(counts.filter { $0.value > 0 }) way \(game.lastFireWay) first on detection \(firstFire.map(String.init) ?? "-") \(ok ? "ok" : "WRONG")")
    if !ok { aimProblems.append("fireball gestures: \(sq.name) gave \(counts), wanted \(sq.want)") }
  }
}

// hand points when ARKit's tracking jumps between the picture and now (her 0.1.0 (24) log: the beam began 3 m away
// and went backwards into the sky): the hand is put back in front of the camera, a backwards aim is dropped
do {
  let picCam = matrix_identity_float4x4
  var jumped = matrix_identity_float4x4; jumped.columns.3 = simd_float4(1, 0, 0, 1)
  var h = HandIntent()
  h.palm = true; h.palmAt = simd_float3(0, 0, -0.45); h.handAt = h.palmAt
  h.aim = (from: simd_float3(0, 0, -0.45), dir: simd_float3(0, 0, -1))
  let a = HandIntent.settle(h, pictureCam: picCam, cam: jumped, tracked: true)
  let pa = a.intent.palmAt ?? .zero
  print(String(format: "hand settle: camera jumped 1 m: reanchored %@, palm now %.2f %.2f %.2f", a.reanchored ? "yes" : "no", pa.x, pa.y, pa.z))
  if !a.reanchored || simd_distance(pa, simd_float3(1, 0, -0.45)) > 0.01 { aimProblems.append("hand settle: a 1 m tracking jump did not move the hand with the camera") }
  let b = HandIntent.settle(h, pictureCam: picCam, cam: picCam, tracked: true)
  if b.reanchored || b.intent.aim == nil { aimProblems.append("hand settle: a still camera changed the hand or dropped a good aim") }
  var back = h; back.aim = (from: simd_float3(0, 0, -0.45), dir: simd_normalize(simd_float3(0, 0.5, 1)))
  let c = HandIntent.settle(back, pictureCam: picCam, cam: picCam, tracked: true)
  print("hand settle: aim backwards and up: dropped", c.intent.aim == nil, c.aimDropped.map { String(format: "%.0f deg", $0) } ?? "-")
  if c.intent.aim != nil { aimProblems.append("hand settle: an aim pointing backwards was kept") }
  var far = h; far.aim = (from: simd_float3(2.4, -0.1, 2.4), dir: simd_float3(0, 0, -1))
  if HandIntent.settle(far, pictureCam: picCam, cam: picCam, tracked: true).intent.aim != nil { aimProblems.append("hand settle: an aim starting 3 m away was kept") }
}

// the lens pass: draw a smooth colour ramp as the camera picture, once plain and once through the lens pass,
// and check every pixel against the same bend, colour spread and head turn worked out here on the CPU
do {
  let pw = 256, ph = 256
  var px = [UInt8](repeating: 255, count: pw * ph * 4)
  for y in 0..<ph { for x in 0..<pw {
    let i = (y * pw + x) * 4
    px[i] = UInt8(x * 255 / (pw - 1)); px[i + 1] = UInt8(y * 255 / (ph - 1)); px[i + 2] = UInt8((x + y) * 255 / (pw + ph - 2))
  } }
  let ramp = px.withUnsafeMutableBytes { b -> CGImage? in
    CGContext(data: b.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
  }
  let scene = SCNScene()
  scene.background.contents = ramp
  let cam = SCNNode(); cam.camera = SCNCamera(); scene.rootNode.addChildNode(cam)
  let r = SCNRenderer(device: device, options: nil)
  r.scene = scene; r.pointOfView = cam
  let size = CGSize(width: 220, height: 200)
  func pixels(_ img: UIImage) -> (w: Int, h: Int, p: [UInt8]) {
    guard let cg = img.cgImage else { return (0, 0, []) }
    let w = cg.width, h = cg.height
    var out = [UInt8](repeating: 0, count: w * h * 4)
    out.withUnsafeMutableBytes { b in
      CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
        .draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return (w, h, out)
  }
  let plainImg = r.snapshot(atTime: 0, with: size, antialiasingMode: .none)
  let plain = pixels(plainImg)
  let (made, why) = LensFix.makeTechnique(device: device)
  if let t0 = made, plain.w > 0 {
    r.technique = t0
    let t = r.technique ?? t0 // the renderer keeps its own copy
    var ls = LensSettings(); ls.distort = 0.8; ls.chroma = 1.5; ls.zoom = 1.1
    let u = LensUniforms.make(ls, eye: 0, viewSize: size, screenWidth: size.width * 2, pointsPerMm: 3.04)
    // the two lens centres sit mirrored around the screen middle, for every gap the settings allow
    for mm in stride(from: Float(50), through: 75, by: 5) {
      var g = ls; g.gapMm = mm
      for (ew, sw, ppm) in [(CGFloat(437), CGFloat(874), CGFloat(6.04)), (CGFloat(437), CGFloat(874), CGFloat(3.02)), (size.width, size.width * 2, CGFloat(3.04))] {
        let l = LensUniforms.make(g, eye: 0, viewSize: CGSize(width: ew, height: size.height), screenWidth: sw, pointsPerMm: ppm).a.x
        let r = LensUniforms.make(g, eye: 1, viewSize: CGSize(width: ew, height: size.height), screenWidth: sw, pointsPerMm: ppm).a.x
        if abs(l + r - 1) > 0.001 { aimProblems.append(String(format: "lens centres not mirrored at %.0f mm: left %.3f right %.3f", mm, l, r)) }
      }
    }
    LensFix.set(t, u)
    let turnR = simd_float3x3(simd_quatf(angle: 3 * .pi / 180, axis: simd_normalize(simd_float3(0.3, 1, 0.1))))
    let tan = SIMD2<Float>(0.55, 0.5)
    LensFix.turn(t, turnR, tan: tan, grid: false)
    let bentImg = r.snapshot(atTime: 0, with: size, antialiasingMode: .none)
    try? plainImg.pngData()?.write(to: outDir.appendingPathComponent("lens-plain.png"))
    try? bentImg.pngData()?.write(to: outDir.appendingPathComponent("lens-bent.png"))
    let bent = pixels(bentImg)
    func plainAt(_ p: SIMD2<Float>, _ c: Int) -> Float {
      let x = min(Float(plain.w) - 1.001, max(0, p.x * Float(plain.w) - 0.5)), y = min(Float(plain.h) - 1.001, max(0, p.y * Float(plain.h) - 0.5))
      let x0 = Int(x), y0 = Int(y), fx = x - Float(x0), fy = y - Float(y0)
      func v(_ xx: Int, _ yy: Int) -> Float { Float(plain.p[(yy * plain.w + xx) * 4 + c]) }
      return (v(x0, y0) * (1 - fx) + v(x0 + 1, y0) * fx) * (1 - fy) + (v(x0, y0 + 1) * (1 - fx) + v(x0 + 1, y0 + 1) * fx) * fy
    }
    var n = 0, bad = 0, errSum: Float = 0, worst: Float = 0
    for j in stride(from: 3, to: bent.h - 3, by: 7) { for i in stride(from: 3, to: bent.w - 3, by: 7) {
      let uv = SIMD2<Float>((Float(i) + 0.5) / Float(bent.w), (Float(j) + 0.5) / Float(bent.h))
      let src = u.source(uv)
      for c in 0..<2 { // red and green
        guard let s0 = src[c == 0 ? 0 : 1], let s = LensUniforms.turn(s0, turnR, tan: tan) else { continue }
        // stay away from the picture edge, where one pixel of difference flips between colour and black
        if s.x < 0.02 || s.y < 0.02 || s.x > 0.98 || s.y > 0.98 { continue }
        let got = Float(bent.p[(j * bent.w + i) * 4 + c])
        let want = plainAt(s, c)
        let e = abs(got - want)
        n += 1; errSum += e; worst = max(worst, e); if e > 8 { bad += 1 }
      }
    } }
    let mean = n > 0 ? errSum / Float(n) : 999
    print(String(format: "lens pass: %d pixels checked, mean off %.2f of 255, worst %.0f, %d off by more than 8", n, mean, worst, bad))
    if n < 100 || mean > 3 || Float(bad) > Float(n) * 0.03 { aimProblems.append(String(format: "lens pass does not match the CPU math (mean %.1f, %d bad of %d)", mean, bad, n)) }
    // the corner is outside the lens: black
    let corner = Array(bent.p[0..<3])
    if corner.contains(where: { $0 > 20 }) { aimProblems.append("lens pass: corner is not black \(corner)") }
    // the grid's red cross sits on the lens centre
    LensFix.turn(t, nil, tan: tan, grid: true)
    let gridImg = r.snapshot(atTime: 0, with: size, antialiasingMode: .none)
    try? gridImg.pngData()?.write(to: outDir.appendingPathComponent("lens-grid.png"))
    let g = pixels(gridImg)
    let cx = Int(u.a.x * Float(g.w)), cy = g.h / 2
    var red = false
    for dy in -2...2 { for dx in -2...2 {
      let k = ((cy + dy) * g.w + cx + dx) * 4
      if g.p[k] > 200 && g.p[k + 1] < 130 && g.p[k + 2] < 130 { red = true }
    } }
    print("lens pass: red cross at the lens centre:", red, "centre x", cx, "of", g.w)
    if !red { aimProblems.append("lens pass: no red cross at the lens centre") }
  } else {
    aimProblems.append("lens pass could not be made: \(why ?? "?")")
  }
}

// 3D things through the lens pass: a green box 1 m ahead must show in the bent picture too.
do {
  let scene = SCNScene()
  scene.background.contents = UIColor(white: 0.3, alpha: 1)
  let box = SCNNode(geometry: SCNBox(width: 0.4, height: 0.4, length: 0.4, chamferRadius: 0))
  box.geometry?.firstMaterial?.lightingModel = .constant
  box.geometry?.firstMaterial?.diffuse.contents = UIColor.green
  box.position = SCNVector3(0, 0, -1.5)
  scene.rootNode.addChildNode(box)
  // a bigger red box behind the green one: the green one must stay in front (things hide what is behind them)
  let back = SCNNode(geometry: SCNBox(width: 1.2, height: 1.2, length: 0.2, chamferRadius: 0))
  back.geometry?.firstMaterial?.lightingModel = .constant
  back.geometry?.firstMaterial?.diffuse.contents = UIColor.red
  back.position = SCNVector3(0, 0, -2.5)
  back.renderingOrder = 5
  scene.rootNode.addChildNode(back)
  // like ARKit's camera: things close by are drawn too
  let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01; cam.camera?.zFar = 100
  scene.rootNode.addChildNode(cam)
  let size = CGSize(width: 220, height: 200)
  func greenShare(_ img: UIImage) -> Double {
    guard let cg = img.cgImage else { return -1 }
    let w = 64, h = 64
    var p = [UInt8](repeating: 0, count: w * h * 4)
    p.withUnsafeMutableBytes { b in
      CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
        .draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var n = 0
    for i in stride(from: 0, to: p.count, by: 4) where p[i + 1] > 150 && p[i] < 100 && p[i + 2] < 100 { n += 1 }
    return Double(n) / Double(w * h)
  }
  let u = LensUniforms(a: simd_float4(0.5, 0.5, 0, 0), b: simd_float4(Float(0.5 * size.height / size.width), 0.5, 0, 1))
  let plain = SCNRenderer(device: device, options: nil)
  plain.scene = scene; plain.pointOfView = cam
  let plainShare = greenShare(plain.snapshot(atTime: 0, with: size, antialiasingMode: .none))
  print(String(format: "lens 3D: plain picture green share %.3f, reverse Z %@", plainShare, plain.usesReverseZ ? "on" : "off"))
  if plainShare < 0.05 { aimProblems.append("lens 3D test: the box does not show even without the lens pass") }
  // the app's own technique, with the eye views' settings
  if let t0 = LensFix.makeTechnique(device: device).0 {
    let r = SCNRenderer(device: device, options: nil)
    r.scene = scene; r.pointOfView = cam
    r.technique = t0
    let t = r.technique ?? t0
    LensFix.set(t, u); LensFix.turn(t, nil, tan: SIMD2<Float>(1, 1), grid: false)
    let share = greenShare(r.snapshot(atTime: 0, with: size, antialiasingMode: .none))
    print(String(format: "lens 3D: the app's lens pass: green share %.3f (plain %.3f)", share, plainShare))
    if share < plainShare * 0.8 || share > plainShare * 1.25 { aimProblems.append(String(format: "lens pass hides 3D things: box covers %.3f plain, %.3f bent", plainShare, share)) }
  }
}

// head turn: a made-up head turning on a wobbly path, the gyro read 200 times a second and the camera 60 times,
// under two different gyro conventions; the warp must match the true turn up to when the picture is shown
do {
  func rz(_ deg: Double) -> simd_double3x3 {
    let k = deg * .pi / 180
    return simd_double3x3(rows: [simd_double3(cos(k), -sin(k), 0), simd_double3(sin(k), cos(k), 0), simd_double3(0, 0, 1)])
  }
  let base = simd_double3x3(rows: [simd_double3(0, -1, 0), simd_double3(1, 0, 0), simd_double3(0, 0, 1)])
  for (name, inverse, axes, screen) in [("phone to room", false, base, matrix_identity_double3x3),
                                         ("room to phone, other axes", true, rz(180) * base, rz(180))] {
    let hp = HeadPredict()
    let world = simd_double3x3(simd_quatd(angle: 0.7, axis: simd_normalize(simd_double3(0.2, 1, 0.3))))
    var q = simd_quatd(angle: 0.3, axis: simd_double3(1, 0, 0))
    var t = 100.0
    let dt = 0.005
    func omega(_ t: Double) -> simd_double3 { // rad/s in the phone's axes
      simd_double3(0.8 * sin(1.3 * t), 1.6 * sin(0.9 * t + 1), 0.4 * cos(2.1 * t))
    }
    func camOf(_ q: simd_quatd) -> simd_double3x3 { world * simd_double3x3(q) * axes.transpose }
    var nextFrame = t
    var errs: [Double] = [], turns: [Double] = []
    var pending: [(t: Double, q: simd_quatd)] = []
    while t < 104 {
      let w = omega(t)
      if simd_length(w) > 0 { q = simd_normalize(q * simd_quatd(angle: simd_length(w) * dt, axis: simd_normalize(w))) }
      t += dt
      hp.add(t: t, q: inverse ? q.inverse : q)
      if t >= nextFrame {
        nextFrame += 1.0 / 60
        hp.frameSeen(t: t, cam: camOf(q))
        pending.append((t, q))
      }
      // drawing: the picture taken 30 ms ago is drawn now and shown 22 ms later
      if let f = pending.first, t - f.t >= 0.03 {
        pending.removeFirst()
        if t > 101.5 {
          let pov = camOf(f.q) * screen
          let show = t + 0.022
          if let got = hp.turn(pov: pov, show: show) {
            // the true head at the moment it is shown
            var qt = q, tt = t
            while tt < show { let w = omega(tt); qt = simd_normalize(qt * simd_quatd(angle: simd_length(w) * dt, axis: simd_normalize(w))); tt += dt }
            let truth = pov.transpose * (camOf(qt) * screen)
            let g = simd_double3x3(columns: (simd_double3(got.r[0]), simd_double3(got.r[1]), simd_double3(got.r[2])))
            errs.append(HeadPredict.angle(truth.transpose * g) * 180 / .pi)
            turns.append(HeadPredict.angle(truth) * 180 / .pi)
          }
        }
      }
    }
    let meanErr = errs.isEmpty ? 99 : errs.reduce(0, +) / Double(errs.count)
    let meanTurn = turns.isEmpty ? 0 : turns.reduce(0, +) / Double(turns.count)
    print(String(format: "head turn (%@): %d pictures, head turned %.2f° on average before shown, left over after the warp %.3f°, %@",
                 name, errs.count, meanTurn, meanErr, "\(hp.report)"))
    if errs.count < 100 || meanErr > meanTurn * 0.15 { aimProblems.append("head turn (\(name)): warp off by \(meanErr)° of \(meanTurn)°") }
  }
}
// her hand hides the target: the occluder sheet draws the camera picture again where the person mask is set
// (left half here, 0.5 m away), over a red box 2 m out; there the picture must look like the plain background,
// and where the mask is not set the box must still show
func occluderTest() {
  guard let device = device else { aimProblems.append("occluder: no Metal"); return }
  guard let url = files.first(where: { ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }),
        let src = UIImage(contentsOfFile: url.path)?.cgImage else { aimProblems.append("occluder: no photo"); return }
  let W = 640, H = 480
  let cs = CGColorSpaceCreateDeviceRGB()
  guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
  ctx.draw(src, in: CGRect(x: 0, y: 0, width: W, height: H))
  guard let small = ctx.makeImage(), let rgba = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return }
  let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
  func buffer(_ w: Int, _ h: Int, _ f: OSType) -> CVPixelBuffer? {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, f, attrs as CFDictionary, &b)
    return b
  }
  guard let pic = buffer(W, H, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        let mask = buffer(160, 120, kCVPixelFormatType_OneComponent8),
        let depth = buffer(160, 120, kCVPixelFormatType_OneComponent32Float) else { aimProblems.append("occluder: no buffers"); return }
  // the photo as ARKit gives pictures: full range YCbCr, colour at half size
  CVPixelBufferLockBaseAddress(pic, [])
  let yRow = CVPixelBufferGetBytesPerRowOfPlane(pic, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pic, 1)
  let yp = CVPixelBufferGetBaseAddressOfPlane(pic, 0)!.assumingMemoryBound(to: UInt8.self)
  let cp = CVPixelBufferGetBaseAddressOfPlane(pic, 1)!.assumingMemoryBound(to: UInt8.self)
  func px(_ x: Int, _ y: Int) -> (Double, Double, Double) {
    let o = (y * W + x) * 4
    return (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
  }
  for y in 0..<H { for x in 0..<W {
    let (r, g, b) = px(x, y)
    yp[y * yRow + x] = UInt8(max(0, min(255, (0.299 * r + 0.587 * g + 0.114 * b).rounded())))
  } }
  for y in 0..<(H / 2) { for x in 0..<(W / 2) {
    var r = 0.0, g = 0.0, b = 0.0
    for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] { let p = px(x * 2 + dx, y * 2 + dy); r += p.0 / 4; g += p.1 / 4; b += p.2 / 4 }
    cp[y * cRow + x * 2] = UInt8(max(0, min(255, (128 - 0.168736 * r - 0.331264 * g + 0.5 * b).rounded())))
    cp[y * cRow + x * 2 + 1] = UInt8(max(0, min(255, (128 + 0.5 * r - 0.418688 * g - 0.081312 * b).rounded())))
  } }
  CVPixelBufferUnlockBaseAddress(pic, [])
  CVPixelBufferLockBaseAddress(mask, []); CVPixelBufferLockBaseAddress(depth, [])
  let mRow = CVPixelBufferGetBytesPerRow(mask), dRow = CVPixelBufferGetBytesPerRow(depth)
  let mp = CVPixelBufferGetBaseAddress(mask)!.assumingMemoryBound(to: UInt8.self)
  let dp = CVPixelBufferGetBaseAddress(depth)!
  for y in 0..<120 { for x in 0..<160 {
    mp[y * mRow + x] = x < 80 ? 255 : 0
    dp.advanced(by: y * dRow + x * 4).assumingMemoryBound(to: Float.self).pointee = 0.5
  } }
  CVPixelBufferUnlockBaseAddress(mask, []); CVPixelBufferUnlockBaseAddress(depth, [])

  let scene = SCNScene()
  scene.background.contents = small
  let cam = SCNNode()
  cam.camera = SCNCamera()
  cam.camera?.fieldOfView = CGFloat(fovY)
  cam.camera?.zNear = 0.01
  cam.camera?.zFar = 100
  scene.rootNode.addChildNode(cam)
  let box = SCNNode(geometry: SCNBox(width: 1.2, height: 1.2, length: 0.1, chamferRadius: 0))
  let red = SCNMaterial(); red.lightingModel = .constant; red.diffuse.contents = UIColor.red
  box.geometry?.materials = [red]
  box.simdPosition = simd_float3(0, 0, -2)
  scene.rootNode.addChildNode(box)
  let occ = HandOccluder(device: device)
  let fy = Float(H) / 2 / tan(fovY * .pi / 360)
  occ.setCamera(intrinsics: simd_float3x3(columns: (simd_float3(fy, 0, 0), simd_float3(0, fy, 0), simd_float3(Float(W) / 2, Float(H) / 2, 1))),
                size: CGSize(width: W, height: H))
  occ.node.simdWorldTransform = cam.simdWorldTransform
  occ.show(picture: pic, mask: mask, depth: depth)
  scene.rootNode.addChildNode(occ.node)
  if occ.node.isHidden { aimProblems.append("occluder: sheet hidden with every texture given"); return }
  let r = SCNRenderer(device: device, options: nil)
  r.scene = scene
  r.pointOfView = cam
  let size = CGSize(width: W, height: H)
  func shot() -> [UInt8] {
    guard let img = r.snapshot(atTime: 0, with: size, antialiasingMode: .none).cgImage,
          let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
    c.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
    let p = c.data!.assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: p, count: W * H * 4))
  }
  let hidden = shot()
  box.isHidden = true; occ.node.isHidden = true
  let plain = shot()
  guard hidden.count == plain.count, !hidden.isEmpty else { aimProblems.append("occluder: no render"); return }
  // CGContext rows start at the top here as in the picture
  func region(_ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double, _ f: (Int) -> Void) {
    for y in Int(y0 * Double(H))..<Int(y1 * Double(H)) { for x in Int(x0 * Double(W))..<Int(x1 * Double(W)) { f((y * W + x) * 4) } }
  }
  var diff = 0.0, n = 0.0
  region(0.34, 0.46, 0.42, 0.58) { o in
    for k in 0..<3 { diff += abs(Double(hidden[o + k]) - Double(plain[o + k])) }
    n += 3
  }
  var redShare = 0.0, m = 0.0
  region(0.54, 0.66, 0.42, 0.58) { o in
    if hidden[o] > 180 && hidden[o + 1] < 70 && hidden[o + 2] < 70 { redShare += 1 }
    m += 1
  }
  let mean = diff / max(1, n), share = redShare / max(1, m)
  let c = ((Int(0.6 * Double(H)) * W) + Int(0.6 * Double(W))) * 4
  print("occluder: open part pixel", hidden[c], hidden[c + 1], hidden[c + 2], "plain", plain[c], plain[c + 1], plain[c + 2])
  print(String(format: "occluder: masked part differs from the plain picture by %.1f levels; box shows on %.0f%% of the open part", mean, share * 100))
  if mean > 14 { aimProblems.append(String(format: "occluder: her hand is drawn %.1f levels off the camera picture", mean)) }
  if share < 0.9 { aimProblems.append(String(format: "occluder: the target is hidden outside her hand (%.0f%% shows)", share * 100)) }
  // the shield held over her hand: the hand must not cover the shield's circle (her 0.1.0 (22) screenshots)
  box.isHidden = false; occ.node.isHidden = false
  let kx = (Float(0.4 * Double(W)) - Float(W) / 2) / fy * 6, kr = Float(0.05 * Double(H)) / fy * 6
  occ.keepOut(center: simd_float3(kx, 0, -6), edge: simd_float3(kx + kr, 0, -6))
  let kept = shot()
  var inShare = 0.0, inAll = 0.0
  region(0.385, 0.415, 0.475, 0.525) { o in
    if kept[o] > 180 && kept[o + 1] < 70 && kept[o + 2] < 70 { inShare += 1 }
    inAll += 1
  }
  var stillHid = 0.0, k2 = 0.0
  region(0.2, 0.3, 0.42, 0.58) { o in
    for c in 0..<3 { stillHid += abs(Double(kept[o + c]) - Double(plain[o + c])) }
    k2 += 3
  }
  occ.keepOut(center: nil, edge: nil)
  print(String(format: "occluder: inside the shield's circle the hand sheet steps aside on %.0f%%; elsewhere still %.1f levels off the picture", inShare / max(1, inAll) * 100, stillHid / max(1, k2)))
  if inShare / max(1, inAll) < 0.9 { aimProblems.append(String(format: "occluder: her hand still covers the shield (%.0f%% clear)", inShare / max(1, inAll) * 100)) }
  if stillHid / max(1, k2) > 14 { aimProblems.append("occluder: the shield's gap spread over the whole hand") }
}
occluderTest()

/// the fireball up close, saved for a look: a white-hot middle with flames above it
func fireballLook() {
  let scene = SCNScene()
  scene.background.contents = UIColor(white: 0.12, alpha: 1)
  let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01
  scene.rootNode.addChildNode(cam)
  let ball = FireArt.node(radius: 0.09)
  ball.simdPosition = simd_float3(0, 0, -0.6)
  scene.rootNode.addChildNode(ball)
  let r = SCNRenderer(device: device, options: nil)
  r.scene = scene; r.pointOfView = cam
  let img = r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X)
  try? img.pngData()?.write(to: outDir.appendingPathComponent("fireball.png"))
  guard let cg = img.cgImage, let c = CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 1600,
                                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
    aimProblems.append("fireball look: no render"); return
  }
  c.draw(cg, in: CGRect(x: 0, y: 0, width: 400, height: 400))
  let p = c.data!.assumingMemoryBound(to: UInt8.self)
  let mid = (200 * 400 + 200) * 4, top = (130 * 400 + 200) * 4
  print("fireball look: middle", p[mid], p[mid + 1], p[mid + 2], "above it", p[top], p[top + 1], p[top + 2])
  if p[mid] < 230 || p[mid + 1] < 200 { aimProblems.append("fireball look: the middle is not white-hot") }
  // an orange-red flame tongue there (the big flame is painted on since 7ff1ee5, a little less bright on a dark room)
  // the flames flicker at random, so look along a short strip above the ball, not at one pixel
  var flame = false
  for y in stride(from: 110, through: 150, by: 4) {
    let k = (y * 400 + 200) * 4
    if p[k] >= 130 && Int(p[k]) >= Int(p[k + 2]) + 60 { flame = true }
  }
  if !flame { aimProblems.append("fireball look: no flame above the ball") }
}
fireballLook()
handInFrontTest()
monsterTest()
tableTest()
rhythmTest()
impactTest()

if !aimProblems.isEmpty { print("FAIL: aim"); aimProblems.forEach { print("  ", $0) } }

// close the video, make the sheets and the readable log, and check them
let sem = DispatchSemaphore(value: 0)
var videoOK = false
video.finish { ok in videoOK = ok; sem.signal() }
sem.wait()
let sheets = PlayPack.sheets(PlayPack.pick(keyShots), title: "visual test")
for (i, s) in sheets.enumerated() { try? s.jpegData(compressionQuality: 0.8)?.write(to: outDir.appendingPathComponent("moments-\(i + 1).jpg")) }
let sampleLog = results.map { r -> String in
  let o: [String: Any] = ["t": 1.5, "type": "gesture", "hands": r.hands.joined(separator: "+"), "aimDir": r.aimDir ?? []]
  return String(data: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? ""
}.joined(separator: "\n")
let readable = PlayPack.text(fromJSONL: Data(sampleLog.utf8))
try? readable.write(to: outDir.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
print("video ok:", videoOK, "frames:", video.frames, "failed:", video.failed ?? "-", "sheets:", sheets.count)
print(readable)
if !videoOK || video.frames < 10 || sheets.isEmpty { print("FAIL: play recording"); exit(1) }

let enc = JSONEncoder()
enc.outputFormatting = [.prettyPrinted, .sortedKeys]
try? enc.encode(results).write(to: outDir.appendingPathComponent("report.json"))
print("done:", results.count, "photos;", results.filter { $0.pass == false }.count, "failed")
if results.contains(where: { $0.pass == false }) || !aimProblems.isEmpty { exit(1) }

/// A camera picture as ARKit gives it (420f), a person mask and a person depth, all made from a function of the
/// picture point (0...1, top left): colour, whether a near person (her hand) is there, and its depth.
func cameraBuffers(W: Int, H: Int, color: (Double, Double) -> (Double, Double, Double), hand: (Double, Double) -> Bool, handDepth: Float)
  -> (picture: CGImage, pic: CVPixelBuffer, mask: CVPixelBuffer, depth: CVPixelBuffer)? {
  let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
  func buffer(_ w: Int, _ h: Int, _ f: OSType) -> CVPixelBuffer? {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, f, attrs as CFDictionary, &b)
    return b
  }
  guard let pic = buffer(W, H, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), let mask = buffer(160, 120, kCVPixelFormatType_OneComponent8),
        let depth = buffer(160, 120, kCVPixelFormatType_DepthFloat32),
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
  let rgba = ctx.data!.assumingMemoryBound(to: UInt8.self)
  for y in 0..<H { for x in 0..<W {
    let c = color((Double(x) + 0.5) / Double(W), (Double(y) + 0.5) / Double(H))
    let o = (y * W + x) * 4
    rgba[o] = UInt8(c.0); rgba[o + 1] = UInt8(c.1); rgba[o + 2] = UInt8(c.2); rgba[o + 3] = 255
  } }
  guard let picture = ctx.makeImage() else { return nil }
  CVPixelBufferLockBaseAddress(pic, [])
  let yRow = CVPixelBufferGetBytesPerRowOfPlane(pic, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pic, 1)
  let yp = CVPixelBufferGetBaseAddressOfPlane(pic, 0)!.assumingMemoryBound(to: UInt8.self)
  let cp = CVPixelBufferGetBaseAddressOfPlane(pic, 1)!.assumingMemoryBound(to: UInt8.self)
  func px(_ x: Int, _ y: Int) -> (Double, Double, Double) {
    let o = (y * W + x) * 4
    return (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
  }
  for y in 0..<H { for x in 0..<W {
    let (r, g, b) = px(x, y)
    yp[y * yRow + x] = UInt8(max(0, min(255, (0.299 * r + 0.587 * g + 0.114 * b).rounded())))
  } }
  for y in 0..<(H / 2) { for x in 0..<(W / 2) {
    let (r, g, b) = px(x * 2, y * 2)
    cp[y * cRow + x * 2] = UInt8(max(0, min(255, (128 - 0.168736 * r - 0.331264 * g + 0.5 * b).rounded())))
    cp[y * cRow + x * 2 + 1] = UInt8(max(0, min(255, (128 + 0.5 * r - 0.418688 * g - 0.081312 * b).rounded())))
  } }
  CVPixelBufferUnlockBaseAddress(pic, [])
  CVPixelBufferLockBaseAddress(mask, []); CVPixelBufferLockBaseAddress(depth, [])
  let mRow = CVPixelBufferGetBytesPerRow(mask), dRow = CVPixelBufferGetBytesPerRow(depth)
  let mp = CVPixelBufferGetBaseAddress(mask)!.assumingMemoryBound(to: UInt8.self)
  let dp = CVPixelBufferGetBaseAddress(depth)!
  for y in 0..<120 { for x in 0..<160 {
    let on = hand((Double(x) + 0.5) / 160, (Double(y) + 0.5) / 120)
    mp[y * mRow + x] = on ? 255 : 0
    dp.advanced(by: y * dRow + x * 4).assumingMemoryBound(to: Float.self).pointee = on ? handDepth : 3
  } }
  CVPixelBufferUnlockBaseAddress(mask, []); CVPixelBufferUnlockBaseAddress(depth, [])
  return (picture, pic, mask, depth)
}

/// The phone's own way of drawing, with her hand in front of the camera: the game's real scene (camera picture
/// as the background, the hand sheet from ARKit's person mask, the real shield and the real fireball raised by
/// hand gestures), drawn by SceneKit as one eye draws it (the lens bending that comes after is left out).
/// Each spell is measured by how much it changes the picture where it is, with the hand sheet on and off:
/// if the hand covers it, it changes almost nothing with the sheet on.
func handInFrontTest() {
  guard let device = device else { return }
  let W = 640, H = 480
  // a bright hand filling the middle of the view (skin under a lobby's lights), a dark room around it
  let handR = 0.3
  let inHand = { (u: Double, v: Double) in hypot((u - 0.5) * Double(W) / Double(H), v - 0.5) < handR }
  guard let bufs = cameraBuffers(W: W, H: H, color: { u, v in inHand(u, v) ? (236, 196, 172) : (45, 45, 50) }, hand: inHand, handDepth: 0.45) else {
    aimProblems.append("hand in front: no buffers"); return
  }
  let fy = Float(H) / 2 / tan(fovY * .pi / 360)
  func project(_ p: simd_float3) -> CGPoint { CGPoint(x: CGFloat(Float(W) / 2 + fy * p.x / -p.z), y: CGFloat(Float(H) / 2 - fy * p.y / -p.z)) }

  func setup() -> (Game, SCNNode, HandOccluder, SCNRenderer) {
    let game = Game()
    game.scene.background.contents = bufs.picture
    let cam = SCNNode(); cam.camera = SCNCamera()
    cam.camera?.fieldOfView = CGFloat(fovY); cam.camera?.zNear = 0.01; cam.camera?.zFar = 100
    game.scene.rootNode.addChildNode(cam)
    game.camera = cam.simdWorldTransform
    game.update(dt: 1 / 60)
    let occ = HandOccluder(device: device)
    occ.setCamera(intrinsics: simd_float3x3(columns: (simd_float3(fy, 0, 0), simd_float3(0, fy, 0), simd_float3(Float(W) / 2, Float(H) / 2, 1))),
                  size: CGSize(width: W, height: H))
    occ.node.simdWorldTransform = cam.simdWorldTransform
    game.scene.rootNode.addChildNode(occ.node)
    occ.show(picture: bufs.pic, mask: bufs.mask, depth: bufs.depth)
    let r = SCNRenderer(device: device, options: nil)
    r.scene = game.scene; r.pointOfView = cam
    return (game, cam, occ, r)
  }
  func shot(_ r: SCNRenderer) -> [UInt8] {
    guard let img = r.snapshot(atTime: 0, with: CGSize(width: W, height: H), antialiasingMode: .none).cgImage,
          let c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
    c.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
    return Array(UnsafeBufferPointer(start: c.data!.assumingMemoryBound(to: UInt8.self), count: W * H * 4))
  }
  /// mean colour change between two pictures over the points `at` (pixels)
  func change(_ a: [UInt8], _ b: [UInt8], _ at: [(Int, Int)]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var s = 0.0, n = 0.0
    for (x, y) in at where x >= 0 && y >= 0 && x < W && y < H {
      let o = (y * W + x) * 4
      for k in 0..<3 { s += abs(Double(a[o + k]) - Double(b[o + k])) }
      n += 3
    }
    return s / max(1, n)
  }
  func disc(_ c: CGPoint, _ r0: CGFloat, _ r1: CGFloat) -> [(Int, Int)] {
    var out: [(Int, Int)] = []
    for y in Int(c.y - r1)...Int(c.y + r1) { for x in Int(c.x - r1)...Int(c.x + r1) {
      let d = hypot(CGFloat(x) - c.x, CGFloat(y) - c.y)
      if d >= r0 && d <= r1 && inHand((Double(x) + 0.5) / Double(W), (Double(y) + 0.5) / Double(H)) { out.append((x, y)) }
    } }
    return out
  }
  var saved: [String: [UInt8]] = [:]
  func measure(_ what: String, cast: (Game) -> CGPoint?, area: (CGPoint) -> [(Int, Int)], log: (Game, HandOccluder) -> String) {
    let (game, _, occ, r) = setup()
    let base = shot(r)
    occ.node.isHidden = true
    let baseBare = shot(r)
    occ.node.isHidden = false
    guard let at = cast(game) else { aimProblems.append("hand in front: no \(what)"); return }
    let sw = game.shieldWorld
    occ.keepOut(center: sw?.center, edge: sw?.edge)
    // the play log's line for this cast
    let info = game.occlusionInfo(what) ?? [:]
    let line = info.sorted { $0.key < $1.key }.map { kv in kv.key + "=" + String(describing: kv.value) }.joined(separator: " ")
    print("hand in front: " + what + " occlusion log line: " + line)
    if info["inFrontOfHand"] as? Bool != true { aimProblems.append("hand in front: the \(what) is not drawn after the hand sheet (\(info))") }
    let with = shot(r)
    occ.node.isHidden = true
    let bare = shot(r)
    let pts = area(at)
    let seen = change(with, base, pts), alone = change(bare, baseBare, pts)
    let share = alone > 0 ? seen / alone : 0
    print(String(format: "hand in front: %@ over her hand changes the picture %.1f levels with the hand sheet, %.1f without (%.0f%% shows) %@",
                 what, seen, alone, share * 100, log(game, occ)))
    // the shield is thin lines with gaps, so its average over the ring is lower
    if alone < (what == "shield" ? 14 : 8) { aimProblems.append(String(format: "hand in front: the %@ barely shows on a bright hand even with no hand sheet (%.1f levels)", what, alone)) }
    if share < 0.7 { aimProblems.append(String(format: "hand in front: her hand covers the %@ (%.0f%% shows)", what, share * 100)) }
    saved[what] = with
  }
  // the shield: an open palm held in the middle of the view, at arm's length
  measure("shield", cast: { game in
    var h = HandIntent()
    h.palm = true; h.palmAt = simd_float3(0, 0, -0.45); h.palmEdgeAt = simd_float3(0.11, 0, -0.45)
    h.handAt = h.palmAt; h.handSize = 0.15
    for _ in 0..<4 { clockT += 1.0 / 30; game.hands(h); game.update(dt: 1 / 30) }
    clockT += 0.3; game.update(dt: 0.3) // fully open
    guard let sw = game.shieldWorld else { return nil }
    return project(sw.center)
  }, area: { c in disc(c, 30, 95) }, log: { game, _ in game.occlusionNote })
  // the fireball: a fist held, then opened; looked at the moment it leaves the hand
  measure("fireball", cast: { game in
    var f = HandIntent()
    f.fist = true; f.fistAt = simd_float3(0, 0, -0.45); f.handAt = f.fistAt; f.handSize = 0.12
    for _ in 0..<20 { clockT += 1.0 / 30; game.hands(f); game.update(dt: 1 / 30) }
    var p = HandIntent()
    p.palm = true; p.palmAt = f.fistAt; p.palmEdgeAt = simd_float3(0.11, 0, -0.45); p.handAt = f.fistAt; p.handSize = 0.12
    for _ in 0..<6 {
      clockT += 1.0 / 30; game.hands(p)
      if ((game.debugState["counts"] as? [String: Int])?["fireball"] ?? 0) > 0 { break }
      game.update(dt: 1 / 30)
    }
    guard ((game.debugState["counts"] as? [String: Int])?["fireball"] ?? 0) > 0 else { return nil }
    game.update(dt: 1 / 240) // just out of the hand
    return project(simd_float3(0, 0, -0.45))
  }, area: { c in disc(c, 0, 45) }, log: { game, _ in game.occlusionNote })
  if let s = saved["shield"] ?? saved["fireball"] {
    let data = Data(s)
    if let prov = CGDataProvider(data: data as CFData),
       let img = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
      try? UIImage(cgImage: img).pngData()?.write(to: outDir.appendingPathComponent("hand-shield.png"))
    }
  }
  if let s = saved["fireball"] {
    let data = Data(s)
    if let prov = CGDataProvider(data: data as CFData),
       let img = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
      try? UIImage(cgImage: img).pngData()?.write(to: outDir.appendingPathComponent("hand-fireball.png"))
    }
  }
}

/// The practice monster (12-17, a fried chicken cutlet since then): its golden brown shows up for the phone's own "can the eyes see it" check,
/// stands still for a moment after it appears, then hops around its spot without coming closer than 1 m.
/// share of a 64 x 32 copy of a picture with the cutlet's golden brown, as the phone counts it
func goldShare(_ img: UIImage) -> Double {
  guard let cg = img.cgImage, let c = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256,
                                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
  c.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: 32))
  let p = c.data!.assumingMemoryBound(to: UInt8.self)
  var n = 0
  for i in stride(from: 0, to: 64 * 32 * 4, by: 4) where CutletArt.isGold(p[i], p[i + 1], p[i + 2]) { n += 1 }
  return Double(n) / Double(64 * 32)
}

/// The monster on a table (asked 12-21: it looked like it floated above the table): it must stay on the table top,
/// never walk past its edge, follow the top when ARKit corrects its height, and not be pushed off a near table.
func tableTest() {
  let game = Game()
  let cam = SCNNode(); cam.camera = SCNCamera()
  cam.simdPosition = simd_float3(0, 1.4, 0)
  cam.look(at: SCNVector3(0, 0.75, -1.5))
  game.scene.rootNode.addChildNode(cam)
  game.camera = cam.simdWorldTransform
  game.update(dt: 1 / 60)
  // a 0.7 x 0.7 m table top at 0.75 m (ARKit's found plane), the floor at 0 everywhere
  var top: Float = 0.75
  var minX: Float = -0.35, maxX: Float = 0.35, minZ: Float = -1.9, maxZ: Float = -1.2
  game.surfaceBelow = { p in
    let onTable = p.x >= minX && p.x <= maxX && p.z >= minZ && p.z <= maxZ
    let ys: [Float] = onTable ? [0, top] : [0]
    return ys.filter { $0 > p.y - 1.2 && $0 < p.y + 0.15 }.max()
  }
  game.placeTarget(at: simd_float3(0.3, top, -1.3), onSurface: true)
  var off = 0, worstY: Float = 0, moved: Float = 0
  var last = game.targetFeet
  for i in 0..<(60 * 24) {
    if i == 60 * 6 { game.knockBagOff() }
    if i == 60 * 12 { top = 0.72 } // ARKit lowers the table top by 3 cm
    clockT += 1.0 / 60; game.update(dt: 1 / 60)
    let p = game.targetFeet
    moved += simd_distance(p * simd_float3(1, 0, 1), last * simd_float3(1, 0, 1)); last = p
    if p.x < minX - 0.01 || p.x > maxX + 0.01 || p.z < minZ - 0.01 || p.z > maxZ + 0.01 { off += 1 }
    if i > 60 * 13 || i < 60 * 12 { worstY = max(worstY, abs(p.y - top)) }
  }
  print(String(format: "table: moved %.2f m in 24 s, frames past the edge %d, feet off the top by at most %.3f m (top lowered 3 cm at 12 s)", moved, off, worstY))
  if off > 0 { aimProblems.append("table: the monster walked off the table top (\(off) frames)") }
  if worstY > 0.005 { aimProblems.append(String(format: "table: its feet were %.3f m off the table top", worstY)) }
  if moved < 0.3 { aimProblems.append(String(format: "table: it hardly moved on the table (%.2f m)", moved)) }
  // a small table 0.6 m away: moving it back to 1 m would leave it in the air, so it stays on the table
  top = 0.75; minX = -0.2; maxX = 0.2; minZ = -0.8; maxZ = -0.4
  game.placeTarget(at: simd_float3(0, top, -0.6), onSurface: true)
  let f = game.targetFeet
  print(String(format: "table near: placed at x %.2f y %.2f z %.2f", f.x, f.y, f.z))
  if f.z < minZ - 0.01 || abs(f.y - top) > 0.001 { aimProblems.append("table near: it was pushed off a near table into the air") }
}

/// 節奏模式 (asked 12-21): the chart, the music and a whole round played by a pretend player with known timing.
func rhythmTest() {
  // the charts: about 5 minutes, moves at least 2 beats apart, all three kinds in, the king's part last
  for lv in [Rhythm.Level.kid, .adult] {
    let r = Rhythm(level: lv, start: 0)
    let secs = r.endTime - r.start
    let real = r.notes.filter { !$0.practice }
    let gaps = zip(real, real.dropFirst()).map { $1.beat - $0.beat }
    let kinds = Set(r.notes.map { $0.kind.rawValue })
    let king = r.notes.filter { $0.wave == 5 }.count
    print(String(format: "rhythm %@: %.0f bpm, %.0f s, %d moves (%d for the king), smallest gap %d beats, kinds %@",
                 lv.rawValue, r.bpm, secs, real.count, king, gaps.min() ?? 0, kinds.sorted().joined(separator: ",")))
    if secs < 270 || secs > 420 { aimProblems.append(String(format: "rhythm %@: the round is %.0f s with the lesson, not about 5-6 minutes", lv.rawValue, secs)) }
    if (gaps.min() ?? 0) < 2 { aimProblems.append("rhythm \(lv.rawValue): two moves closer than 2 beats") }
    if kinds.count < 3 || king < 8 { aimProblems.append("rhythm \(lv.rawValue): missing kinds of moves or too few for the king") }
    // each move's build-up never runs into the move before it; waves 1-3 teach one move each; the king fakes
    let tooClose = zip(real, real.dropFirst()).filter { $1.beat - $0.beat < Rhythm.lead($1.kind) + 1 }.count
    let taught = (1...3).map { w in Set(r.notes.filter { $0.wave == w }.map { $0.kind.rawValue }).sorted().joined(separator: "+") }
    print("rhythm \(lv.rawValue): waves 1-3 teach \(taught), king fakes \(r.fakeBeats.count), build-ups running into the move before \(tooClose)")
    if tooClose > 0 { aimProblems.append("rhythm \(lv.rawValue): \(tooClose) build-ups run into the move before") }
    if taught != ["block", "fire", "laser"] { aimProblems.append("rhythm \(lv.rawValue): waves 1-3 teach \(taught)") }
    if r.fakeBeats.isEmpty { aimProblems.append("rhythm \(lv.rawValue): the king never fakes") }
    if let w1 = r.sections.first(where: { $0.wave == 1 }), (w1.startBar..<(w1.startBar + 4)).allSatisfy({ r.barSounds($0).isEmpty }) { aimProblems.append("rhythm \(lv.rawValue): no pattern sounds in wave 1") }
    // the lesson before wave 1: each move shown by the monster once, then two tries, none scored
    let lesson = r.notes.filter { $0.practice }
    let w1Beat = (r.sections.first { $0.wave == 1 }?.startBar ?? 0) * 4
    let shownKinds = lesson.filter { $0.demo }.map { $0.kind.rawValue }
    print("rhythm \(lv.rawValue) lesson: \(lesson.count) notes (\(shownKinds.joined(separator: ",")) shown first), ends \(w1Beat - (lesson.map { $0.beat }.max() ?? 0)) beats before wave 1, its bars have sounds \(r.barSounds(3).count + r.barSounds(5).count)")
    if shownKinds != ["block", "fire", "laser"] || lesson.count != 9 { aimProblems.append("rhythm \(lv.rawValue): the lesson has \(lesson.count) notes, shown \(shownKinds)") }
    if lesson.contains(where: { $0.beat >= w1Beat }) { aimProblems.append("rhythm \(lv.rawValue): the lesson runs into wave 1") }
  }
  // the lesson: tries done in time pass it straight away; none done and it plays the tries again twice, then goes on
  for (who, doIt) in [("a player who copies the monster", true), ("a player who does nothing", false)] {
    let r = Rhythm(level: .kid, start: 0)
    var again = 0, passed = 0, failed = 0, scored = 0
    var t = 0.0
    var done = Set<Int>()
    while t < r.endTime + 1 {
      t += 1.0 / 30
      if doIt {
        for n in r.notes where n.practice && !n.demo && !done.contains(n.id) && t >= n.time {
          done.insert(n.id); _ = r.act(n.kind, at: n.time)
        }
      }
      for e in r.update(t) {
        if case .lesson(_, let p, let a) = e { if a { again += 1 } else if p { passed += 1 } else { failed += 1 } }
      }
      if t > (Double((r.sections.first { $0.wave == 1 }?.startBar ?? 0) * 4) * r.beatSecs) { break }
    }
    let res = r.result(t)
    scored = res.perfect + res.good + res.miss
    let w1 = r.sections.first { $0.wave == 1 }?.startBar ?? 0
    print("rhythm lesson, \(who): passed \(passed), again \(again), moved on without \(failed), scored \(scored), wave 1 at bar \(w1)")
    if doIt && (passed != 3 || again != 0) { aimProblems.append("rhythm lesson: a player doing the moves was asked again (\(passed) passed, \(again) again)") }
    if !doIt && (again != 6 || failed != 3) { aimProblems.append("rhythm lesson: a player doing nothing got \(again) repeats and \(failed) move-ons, expected 6 and 3") }
    if scored != 0 { aimProblems.append("rhythm lesson: the lesson was scored") }
  }
  // the music: each kind of bar makes sound of the right length, not clipped
  for (wave, label) in [(0, "count-in"), (1, "wave 1"), (3, "wave 3"), (5, "king"), (-1, "break"), (6, "end")] {
    let bpm = 112.0
    let b = RhythmSynth.bar(index: 5, wave: wave, bpm: bpm, cues: [(beat: 0, sound: .hey), (beat: 1, sound: .toss), (beat: 2, sound: .hopLow), (beat: 3, sound: .ding)])
    let rms = sqrt(b.map { $0 * $0 }.reduce(0, +) / Float(max(1, b.count)))
    let peak = b.map { abs($0) }.max() ?? 0
    let want = Int((60 / bpm * 4 * RhythmSynth.rate).rounded())
    print(String(format: "rhythm music %@: %d samples, loudness %.3f, peak %.2f", label, b.count, rms, peak))
    if b.count != want { aimProblems.append("rhythm music \(label): wrong length") }
    if rms < 0.01 { aimProblems.append("rhythm music \(label): almost silent") }
    if peak > 1.0 { aimProblems.append("rhythm music \(label): clips") }
  }
  // a whole round in the game, played by a pretend player: each move on time, a bit late, early, or not at all
  func play(_ lv: Rhythm.Level, offsets: [Double?], pictures: Bool) -> (Rhythm.Result?, [String], Double) {
    let game = Game()
    let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01
    cam.simdPosition = simd_float3(0, 1.4, 0)
    cam.look(at: SCNVector3(0, 0.3, -1.6))
    game.scene.rootNode.addChildNode(cam)
    game.scene.background.contents = UIColor(white: 0.35, alpha: 1)
    game.camera = cam.simdWorldTransform
    game.rhythmLevel = lv
    var log: [String] = []
    var started = false
    game.onRhythmStart = { _ in started = true }
    game.onRhythmEvent = { name, info in
      guard name != "beat" else { return }
      let v: Any? = info["name"] ?? info["wave"]
      log.append(name + " " + (v.map { "\($0)" } ?? ""))
    }
    game.update(dt: 1 / 30)
    game.placeTarget(at: simd_float3(0, 0, -1.6))
    let t0 = clockT
    var acted = Set<Int>()
    var savedFire = false, savedKing = false
    let r = pictures ? SCNRenderer(device: device, options: nil) : nil
    r?.scene = game.scene; r?.pointOfView = cam
    if let r = r {
      // the text and the rhythm overlay over the picture, as on the phone
      let hs = game.hud.makeScene()
      game.hud.layout(size: CGSize(width: 480, height: 360))
      r.overlaySKScene = hs
    }
    var sawCount = Set<String>(), sawMarks = 0, sawDue = 0, sawJudge = 0
    while clockT - t0 < 600 {
      clockT += 1.0 / 30
      game.update(dt: 1 / 30)
      guard let rh = game.rhythm else { if game.rhythmResult != nil { break } else { continue } }
      if let v = game.rhythmViewNow {
        if let c = v.countdown { sawCount.insert(c) }
        if !v.marks.isEmpty { sawMarks += 1 }
        if v.dueKind != nil { sawDue += 1 }
        if v.judge != nil { sawJudge += 1 }
        // a ring shows from 3 beats before its move and is at the circle (left about 0) on the beat
        if let m = v.marks.first, m.left > m.approach + 0.05 { aimProblems.append("rhythm overlay: a ring shown too early") }
      }
      for n in rh.notes where !acted.contains(n.id) {
        // the lesson: the monster's own showing is watched, her tries are done on time
        if n.demo { acted.insert(n.id); continue }
        let off = n.practice ? 0 : offsets[n.id % offsets.count]
        guard let o = off else { acted.insert(n.id); continue }
        // the camera's picture of the move arrives a little after the move (here 60 ms)
        if clockT >= n.time + o + 0.06 { acted.insert(n.id); game.rhythmTestAct(n.kind, at: n.time + o) }
      }
      if let r = r {
        if !savedFire, let n = rh.showing(clockT), n.kind == .fire, clockT > n.time - 0.1 {
          savedFire = true
          let img = r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X)
          try? img.pngData()?.write(to: outDir.appendingPathComponent("rhythm-fire-cue.png"))
        }
        if !savedKing, rh.currentWave == 5, let n = rh.showing(clockT), n.kind == .block, clockT > n.time - 0.3 {
          savedKing = true
          let img = r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X)
          try? img.pngData()?.write(to: outDir.appendingPathComponent("rhythm-king.png"))
          let gold = goldShare(img)
          print(String(format: "rhythm king: golden share %.1f%%", gold * 100))
          if gold < 0.002 { aimProblems.append("rhythm king: the king does not show") }
        }
      }
    }
    if !started { aimProblems.append("rhythm \(lv.rawValue): the song never started") }
    print("rhythm \(lv.rawValue) overlay: countdown \(sawCount.sorted()), frames with rings \(sawMarks), with the beat due \(sawDue), with a judgement \(sawJudge)")
    if sawCount != ["1", "2", "3", "開始！"] { aimProblems.append("rhythm overlay: count-in shown \(sawCount.sorted())") }
    if sawMarks < 300 || sawDue < 50 || sawJudge < 50 { aimProblems.append("rhythm overlay: rings, beat or judgements hardly shown") }
    return (game.rhythmResult, log, clockT - t0)
  }
  // 小朋友: Perfect within 150 ms, Good within 300 ms
  let kidOffsets: [Double?] = [0, 0.1, -0.12, 0.22, -0.26, 0.05, nil, 0, 0.35, 0.14]
  let (kres, klog, ksecs) = play(.kid, offsets: kidOffsets, pictures: true)
  // 大人: Perfect within 80 ms, Good within 170 ms
  // one miss in 20, so combos pass 10 and the multiplier shows in the score
  let adultOffsets: [Double?] = [0, 0.05, -0.07, 0.12, -0.15, 0.2, 0, 0, 0.03, -0.02, 0, 0.04, -0.05, 0.1, 0, 0, -0.03, 0.06, 0, 0.01]
  let (ares, _, _) = play(.adult, offsets: adultOffsets, pictures: false)
  func expect(_ lv: Rhythm.Level, _ offs: [Double?], _ res: Rhythm.Result?) {
    guard let res = res else { aimProblems.append("rhythm \(lv.rawValue): the round never finished"); return }
    let chart = Rhythm(level: lv, start: 0)
    let pw = lv == .kid ? 0.15 : 0.08, gw = lv == .kid ? 0.30 : 0.17
    var p = 0, g = 0, m = 0
    for n in chart.notes where !n.practice {
      guard let o = offs[n.id % offs.count] else { m += 1; continue }
      if abs(o) <= pw + 1e-9 { p += 1 } else if abs(o) <= gw + 1e-9 { g += 1 } else { m += 1 }
    }
    print("rhythm \(lv.rawValue) result: " + Game.resultLine(res) + String(format: "　打倒 %d　expected P %d G %d M %d", res.defeated, p, g, m))
    if res.perfect != p || res.good != g || res.miss != m {
      aimProblems.append("rhythm \(lv.rawValue): judged P \(res.perfect) G \(res.good) M \(res.miss), expected P \(p) G \(g) M \(m)")
    }
    if lv == .kid && res.score != 100 * p + 50 * g { aimProblems.append("rhythm kid: score \(res.score), expected \(100 * p + 50 * g)") }
    if lv == .adult && res.score <= 100 * p + 50 * g { aimProblems.append("rhythm adult: no combo bonus in the score") }
    if res.defeated < 3 { aimProblems.append("rhythm \(lv.rawValue): a good player brought down only \(res.defeated) monsters") }
  }
  expect(.kid, kidOffsets, kres)
  expect(.adult, adultOffsets, ares)
  print(String(format: "rhythm kid round: %.0f s in the game; ", ksecs) + klog.prefix(6).joined(separator: " | "))
  // a gesture through the real hand path: an open palm on a block beat counts as a block
  let game = Game()
  game.camera = matrix_identity_float4x4
  game.rhythmLevel = .kid
  game.update(dt: 1 / 30)
  game.placeTarget(at: simd_float3(0, -1, -1.6))
  game.update(dt: 1 / 30)
  if let rh = game.rhythm, let n = rh.notes.first(where: { $0.kind == .block && !$0.practice }) {
    // (a lesson played again moves the song later, so its time is read again each step)
    func due() -> Double { game.rhythm?.notes.first(where: { $0.id == n.id })?.time ?? n.time }
    while clockT < due() - 0.05 { clockT += 1.0 / 30; game.update(dt: 1 / 30) }
    var h = HandIntent()
    h.palm = true; h.palmAt = simd_float3(0, 0, -0.45); h.palmEdgeAt = simd_float3(0.11, 0, -0.45); h.handAt = h.palmAt; h.handSize = 0.15
    for _ in 0..<4 { clockT += 1.0 / 30; game.hands(h, pictureT: clockT - 0.04); game.update(dt: 1 / 30) }
    let g = game.rhythm?.notes.first(where: { $0.id == n.id })?.grade
    print("rhythm hand path: open palm on the first bomb beat -> \(g?.rawValue ?? "not judged")")
    if g == nil || g == .miss { aimProblems.append("rhythm hand path: an open palm on the beat did not count as a block") }
    // after (34): the hand opened 1 s early and held through the next bomb beat counts, and the shield is not cast
    // again and again while it is held
    var palm = HandIntent()
    palm.palm = true; palm.palmAt = simd_float3(0, 0, -0.45); palm.palmEdgeAt = simd_float3(0.11, 0, -0.45); palm.handAt = palm.palmAt; palm.handSize = 0.15
    let none = HandIntent()
    func step(_ hi: HandIntent) { clockT += 1.0 / 30; game.hands(hi, pictureT: clockT - 0.04); game.update(dt: 1 / 30) }
    func shields() -> Int { (game.debugState["counts"] as? [String: Int])?["shield"] ?? 0 }
    if let n2 = game.rhythm?.notes.first(where: { $0.kind == .block && $0.id != n.id && $0.time > clockT + 1.5 }) {
      while clockT < n2.time - 1.6 { step(none) }
      while clockT < n2.time - 1.0 { step(none) }
      let before = shields()
      while clockT < n2.time + 0.4 { step(palm) }
      let g2 = game.rhythm?.notes.first(where: { $0.id == n2.id })?.grade
      let casts = shields() - before
      print("rhythm hand path: open hand held from 1 s before a bomb beat -> \(g2?.rawValue ?? "not judged"), shield cast \(casts) time(s)")
      if g2 != .perfect { aimProblems.append("rhythm hand path: an open hand held through the bomb beat did not block (\(g2?.rawValue ?? "-"))") }
      if casts > 1 { aimProblems.append("rhythm hand path: the shield was cast \(casts) times while the hand stayed open") }
    }
    // a fist (with unclear pictures in between, as side on) then the hand opened on a fireball beat: the fireball
    var fist = HandIntent()
    fist.fist = true; fist.fistAt = simd_float3(0, 0, -0.45); fist.handAt = fist.fistAt; fist.handSize = 0.12
    if let n3 = game.rhythm?.notes.first(where: { $0.kind == .fire && $0.time > clockT + 2.5 }) {
      while clockT < n3.time - 2.0 { step(none) }
      var k = 0
      while clockT < n3.time - 0.1 { step(k % 3 == 2 ? none : fist); k += 1 }
      while clockT < n3.time + 0.4 { step(palm) }
      let g3 = game.rhythm?.notes.first(where: { $0.id == n3.id })?.grade
      print("rhythm hand path: fist then open on a fireball beat -> \(g3?.rawValue ?? "not judged")")
      if g3 == nil || g3 == .miss { aimProblems.append("rhythm hand path: a fist opened on the fireball beat did not count as a fireball") }
    }
  } else {
    aimProblems.append("rhythm hand path: the song did not start")
  }
}

func monsterTest() {
  guard let device = device else { return }
  let game = Game()
  let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01
  cam.simdPosition = simd_float3(0, 1.4, 0)
  cam.look(at: SCNVector3(0, 0.2, -1.4))
  game.scene.rootNode.addChildNode(cam)
  game.scene.background.contents = UIColor(white: 0.35, alpha: 1)
  game.camera = cam.simdWorldTransform
  game.update(dt: 1 / 60)
  game.placeTarget(at: simd_float3(0, 0, -1.4))
  let start = game.targetCenter
  for _ in 0..<60 { clockT += 1.0 / 60; game.update(dt: 1 / 60) } // 1 s: still calm
  let calm = simd_distance(game.targetCenter * simd_float3(1, 0, 1), start * simd_float3(1, 0, 1))
  let r = SCNRenderer(device: device, options: nil)
  r.scene = game.scene; r.pointOfView = cam
  let img = r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X)
  try? img.pngData()?.write(to: outDir.appendingPathComponent("monster.png"))
  let red = goldShare(img)
  // a close look, for people to see what it looks like
  let near = SCNNode(); near.camera = SCNCamera(); near.camera?.zNear = 0.01
  near.simdPosition = game.targetCenter + simd_float3(0, 0.05, 0.45)
  near.look(at: SCNVector3(game.targetCenter))
  game.scene.rootNode.addChildNode(near)
  r.pointOfView = near
  let close1 = r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X)
  try? close1.pngData()?.write(to: outDir.appendingPathComponent("monster-close.png"))
  let closeGold = goldShare(close1)
  near.removeFromParentNode()
  r.pointOfView = cam
  var farthest: Float = 0, nearest: Float = 99, moved: Float = 0
  var last = game.targetCenter
  for _ in 0..<(60 * 8) {
    clockT += 1.0 / 60; game.update(dt: 1 / 60)
    let p = game.targetCenter
    moved += simd_distance(p * simd_float3(1, 0, 1), last * simd_float3(1, 0, 1)); last = p
    farthest = max(farthest, simd_distance(p * simd_float3(1, 0, 1), simd_float3(0, 0, -1.4)))
    nearest = min(nearest, simd_length(simd_float2(p.x, p.z)))
  }
  print(String(format: "monster: golden share %.1f%%, moved %.2f m in its first second, %.2f m in 8 s, at most %.2f m from its spot, nearest %.2f m",
               red * 100, calm, moved, farthest, nearest))
  if calm > 0.01 { aimProblems.append("monster: it moved before its calm moment was over") }
  if moved < 0.5 { aimProblems.append(String(format: "monster: it hardly moved (%.2f m in 8 s)", moved)) }
  if farthest > Game.monsterRoam + 0.05 { aimProblems.append(String(format: "monster: it wandered %.2f m from its spot", farthest)) }
  if nearest < Game.minTargetDistance - 0.01 { aimProblems.append(String(format: "monster: it came %.2f m close", nearest)) }
  if !game.monsterBagged { aimProblems.append("monster: it should start in its paper bag") }
  // knock the bag off, then look at it again without the bag
  game.knockBagOff()
  for _ in 0..<60 { clockT += 1.0 / 60; game.update(dt: 1 / 60) }
  if game.monsterBagged { aimProblems.append("monster: the bag did not come off") }
  let near2 = SCNNode(); near2.camera = SCNCamera(); near2.camera?.zNear = 0.01
  near2.simdPosition = game.targetCenter + simd_float3(0, 0.05, 0.45) - simd_float3(0, 0, 0)
  near2.look(at: SCNVector3(game.targetCenter))
  game.scene.rootNode.addChildNode(near2)
  // the camera looks from +z; the monster turns toward the scene's main camera, so put that camera here too
  game.camera = near2.simdWorldTransform
  game.update(dt: 1 / 600)
  r.pointOfView = near2
  let close2 = r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X)
  try? close2.pngData()?.write(to: outDir.appendingPathComponent("monster-nobag-close.png"))
  near2.removeFromParentNode()
  r.pointOfView = cam
  let farGold = goldShare(r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X))
  let nobagGold = goldShare(close2)
  print(String(format: "monster: golden share close up %.1f%% in the bag, %.1f%% without; far away %.2f%% in the bag, %.2f%% without",
               closeGold * 100, nobagGold * 100, red * 100, farGold * 100))
  // the phone's own check only judges when the plain picture has at least 0.2% of its golden brown, so it at least
  // has to find it close up (far off and in the bag, the cutlet is only a few pixels of a 64 x 32 copy)
  if closeGold < 0.01 || nobagGold < 0.05 {
    aimProblems.append(String(format: "monster: too little golden brown for the eyes check (%.1f%% / %.1f%%)", closeGold * 100, nobagGold * 100))
  }
  // the dropped bag (asked 12-17): it floats where it landed, and she picks it up by reaching for it with a hand
  game.camera = cam.simdWorldTransform
  for _ in 0..<90 { clockT += 1.0 / 60; game.update(dt: 1 / 60) }
  if let spot = game.droppedBagSpots.first {
    // a look from where she stands, at the floating bag
    let look = SCNNode(); look.camera = SCNCamera(); look.camera?.zNear = 0.01
    look.simdPosition = cam.simdWorldPosition
    look.look(at: SCNVector3(spot))
    game.scene.rootNode.addChildNode(look)
    r.pointOfView = look
    try? r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X).pngData()?
      .write(to: outDir.appendingPathComponent("bag-dropped.png"))
    // measured without the soft glow behind it, so only the paper itself counts
    var glows: [SCNNode] = []
    game.scene.rootNode.enumerateHierarchy { n, _ in if n.name == "bagGlow" { glows.append(n) } }
    glows.forEach { $0.isHidden = true }
    let bagImg = r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X)
    glows.forEach { $0.isHidden = false }
    // the paper's own light colour (the background is a mid grey)
    var lookWhite = 0.0
    let lookGold = 0
    if let cg = bagImg.cgImage, let c = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
      c.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: 64))
      let px = c.data!.assumingMemoryBound(to: UInt8.self)
      var n = 0
      for i in stride(from: 0, to: 64 * 64 * 4, by: 4) where px[i] > 150 && px[i + 1] > 150 && px[i + 2] > 140 { n += 1 }
      lookWhite = Double(n) / Double(64 * 64)
    }
    print(String(format: "bag: white paper share %.2f%%", lookWhite * 100))
    look.removeFromParentNode()
    r.pointOfView = cam
    // a hand far from the bag's direction does not take it, even standing next to it
    let standAt = spot + simd_normalize(simd_float3(-spot.x, 0, -spot.z) + simd_float3(0, 0, 0.0001)) * 0.5 + simd_float3(0, 0.55, 0)
    let stand = SCNNode(); stand.simdPosition = standAt; stand.look(at: SCNVector3(spot))
    game.camera = stand.simdWorldTransform
    var away = HandIntent(); away.handAt = standAt + simd_float3(0.4, 0.2, 0); away.handSize = 0.1
    clockT += 1.0 / 30; game.hands(away); game.update(dt: 1 / 30)
    let tookWrongly = game.bagsCollected
    // a hand reaching toward it (at arm's length, as the phone places it) takes it
    var reach = HandIntent(); reach.handAt = standAt + simd_normalize(spot - standAt) * 0.45; reach.handSize = 0.1
    clockT += 1.0 / 30; game.hands(reach); game.update(dt: 1 / 30)
    for _ in 0..<30 { clockT += 1.0 / 60; game.update(dt: 1 / 60) }
    let fireballs = (game.debugState["counts"] as? [String: Int])?["fireball"] ?? 0
    print(String(format: "bag: floats %.2f m above the floor, %.2f m from her; hand elsewhere took %d, reaching took %d, bags left %d, fireballs %d",
                 spot.y, simd_length(simd_float2(spot.x, spot.z)), tookWrongly, game.bagsCollected, game.droppedBagSpots.count, fireballs))
    if lookGold == 0 && lookWhite < 0.01 { aimProblems.append(String(format: "bag: the floating bag is not visible (%.2f%% white)", lookWhite * 100)) }
    if tookWrongly != 0 { aimProblems.append("bag: picked up by a hand that was not reaching for it") }
    if game.bagsCollected != 1 || !game.droppedBagSpots.isEmpty { aimProblems.append("bag: reaching for it did not pick it up") }
    if fireballs != 0 { aimProblems.append("bag: picking it up cast a fireball") }
  } else {
    aimProblems.append("bag: no bag floating after it was knocked off")
  }
  game.camera = cam.simdWorldTransform
  // its attack: on a fixed beat (asked 12-17), arm raised with the oil drop, then the oil-drop bomb in an arc
  game.camera = cam.simdWorldTransform
  func counts() -> [String: Int] { (game.debugState["counts"] as? [String: Int]) ?? [:] }
  func closeShot(_ name: String, at p: simd_float3, from dist: Float) {
    let n = SCNNode(); n.camera = SCNCamera(); n.camera?.zNear = 0.01
    let toCam = simd_normalize(cam.simdWorldPosition - p)
    n.simdPosition = p + toCam * dist + simd_float3(0, 0.03, 0)
    n.look(at: SCNVector3(p))
    game.scene.rootNode.addChildNode(n)
    r.pointOfView = n
    try? r.snapshot(atTime: 0, with: CGSize(width: 400, height: 400), antialiasingMode: .multisampling4X).pngData()?
      .write(to: outDir.appendingPathComponent(name))
    n.removeFromParentNode()
    r.pointOfView = cam
  }
  var throwTimes: [Double] = [], windUps: [Double] = []
  var shotWindUp = false, shotBomb = false
  let t0 = clockT
  for _ in 0..<(60 * 26) {
    let before = counts()
    clockT += 1.0 / 60; game.update(dt: 1 / 60)
    let now = counts()
    if (now["windUp"] ?? 0) > (before["windUp"] ?? 0) { windUps.append(clockT - t0) }
    if (now["oilBomb"] ?? 0) > (before["oilBomb"] ?? 0) { throwTimes.append(clockT - t0) }
    if !shotWindUp, let w = windUps.first, clockT - t0 >= w + 0.8 {
      shotWindUp = true
      closeShot("monster-windup-close.png", at: game.targetCenter + simd_float3(0, 0.05, 0), from: 0.55)
    }
    if !shotBomb, let th = throwTimes.first, clockT - t0 >= th + 0.3, let b = game.flyingBomb {
      shotBomb = true
      closeShot("oil-bomb-close.png", at: b.simdWorldPosition, from: 0.3)
    }
  }
  let gaps = zip(throwTimes.dropFirst(), throwTimes).map { $0 - $1 }
  let wList: String = windUps.map { String(format: "%.2f", $0) }.joined(separator: " ")
  let tList: String = throwTimes.map { String(format: "%.2f", $0) }.joined(separator: " ")
  print("monster attack: wind-ups at \(wList) s, throws at \(tList) s")
  if throwTimes.count < 3 { aimProblems.append("monster attack: fewer than 3 throws in 26 s (\(throwTimes.count))") }
  if let g = gaps.first(where: { abs($0 - Game.attackEvery) > 0.05 }) { aimProblems.append(String(format: "monster attack: not a steady beat (gap %.2f s)", g)) }
  if throwTimes.contains(where: { th in th > Game.windUpSecs + 0.1 && !windUps.contains(where: { abs(th - $0 - Game.windUpSecs) < 0.05 }) }) { aimProblems.append("monster attack: wind-up is not before every throw") }
  if !shotWindUp || !shotBomb { aimProblems.append("monster attack: no wind-up or bomb picture") }

}


/// A fireball that misses (12-17): it leaves a burn mark where it strikes a wall or the floor, glowing at first,
/// then cooling, and gone after a few seconds. Also the fallback when the phone finds no surface: the floor height.
func impactTest() {
  guard let device = device else { return }
  func run(_ name: String, pitchDeg: Float, useSurfaces: Bool) {
    let game = Game()
    // a plain room: a light grey wall 2.5 m ahead and a darker floor
    let wall = SCNNode(geometry: SCNPlane(width: 8, height: 4)); wall.simdPosition = simd_float3(0, 2, -2.5)
    let floor = SCNNode(geometry: SCNPlane(width: 8, height: 8)); floor.eulerAngles.x = -.pi / 2; floor.simdPosition = simd_float3(0, 0, -1)
    for (n, w) in [(wall, 0.62), (floor, 0.45)] as [(SCNNode, CGFloat)] {
      let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = UIColor(white: w, alpha: 1); n.geometry?.materials = [m]
      game.scene.rootNode.addChildNode(n)
    }
    let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01
    cam.simdPosition = simd_float3(0, 1.4, 0)
    cam.eulerAngles.x = pitchDeg * .pi / 180
    game.scene.rootNode.addChildNode(cam)
    game.camera = cam.simdWorldTransform
    var hit: [String: Any]?
    game.onImpact = { hit = $0 }
    if useSurfaces {
      game.surfaceHit = { from, dir, far in
        var best: (point: simd_float3, normal: simd_float3)?
        var bestK = far
        if dir.z < -0.01 { let k = (-2.5 - from.z) / dir.z; if k > 0, k < bestK { bestK = k; best = (from + dir * k, simd_float3(0, 0, 1)) } }
        if dir.y < -0.01 { let k = (0 - from.y) / dir.y; if k > 0, k < bestK { bestK = k; best = (from + dir * k, simd_float3(0, 1, 0)) } }
        return best
      }
    } else {
      game.floorY = 0
    }
    game.update(dt: 1 / 60)
    game.throwFireballForTest()
    let r = SCNRenderer(device: device, options: nil)
    r.scene = game.scene; r.pointOfView = cam
    func shares(_ img: UIImage) -> (dark: Double, ember: Double) {
      guard let cg = img.cgImage, let c = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (0, 0) }
      c.draw(cg, in: CGRect(x: 0, y: 0, width: 128, height: 128))
      let p = c.data!.assumingMemoryBound(to: UInt8.self)
      var dark = 0, ember = 0
      for i in stride(from: 0, to: 128 * 128 * 4, by: 4) {
        let lum = (Int(p[i]) + Int(p[i + 1]) + Int(p[i + 2])) / 3
        if lum < 70 { dark += 1 }
        if p[i] > 160 && p[i + 1] > 50 && Int(p[i]) > Int(p[i + 2]) + 90 { ember += 1 }
      }
      return (Double(dark) / 16384, Double(ember) / 16384)
    }
    var t: Float = 0
    func step(to secs: Float) { while t < secs { clockT += 1.0 / 60; game.update(dt: 1 / 60); t += 1 / 60 } }
    step(to: 0.9)
    let first = r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X)
    try? first.pngData()?.write(to: outDir.appendingPathComponent("scorch-\(name).png"))
    let a = shares(first)
    step(to: 3.2)
    let b = shares(r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X))
    step(to: 6)
    let c = shares(r.snapshot(atTime: 0, with: CGSize(width: 480, height: 360), antialiasingMode: .multisampling4X))
    let surf = hit?["surface"] as? String ?? "-", way = hit?["way"] as? String ?? "-"
    print(String(format: "impact %@: struck %@ (%@); dark %.1f%% ember %.2f%% at 0.9 s, ember %.2f%% at 3.2 s, dark %.2f%% and %d marks at 6 s",
                 name, surf, way, a.dark * 100, a.ember * 100, b.ember * 100, c.dark * 100, game.liveMarks.count))
    let want = name == "wall" ? "wall" : "floor"
    if game.marksShown != 1 || surf != want { aimProblems.append("impact \(name): no burn mark on the \(want) (\(surf))") }
    if a.dark < 0.002 { aimProblems.append(String(format: "impact %@: the burn mark hardly shows (%.2f%% dark)", name, a.dark * 100)) }
    if a.ember < 0.0004 { aimProblems.append("impact \(name): no glowing embers at first") }
    if b.ember > a.ember * 0.6 { aimProblems.append("impact \(name): the embers did not cool down") }
    if !game.liveMarks.isEmpty || c.dark > 0.002 { aimProblems.append("impact \(name): the mark did not go away after a few seconds") }
  }
  run("wall", pitchDeg: -8, useSurfaces: true)
  run("floor", pitchDeg: -40, useSurfaces: true)
  run("floor-fallback", pitchDeg: -40, useSurfaces: false)
}
