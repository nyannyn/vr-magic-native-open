import ExpoModulesCore
import ARKit
import SceneKit
import CoreImage
import UIKit
import simd

/// The whole VR screen: ARKit follows the phone in the room, the left eye is an ARSCNView
/// (camera picture + 3D), the right eye is a second SceneKit view of the same scene from 6.4 cm to the right.
/// Apple Vision reads the hands from the same camera pictures.
final class VrStageView: ExpoView, ARSessionDelegate, ARSCNViewDelegate {
  let onStatus = EventDispatcher()

  var stereo = true { didSet { setNeedsLayout() } }
  private let eyeGap: Float = 0.064

  private let left = ARSCNView(frame: .zero)
  private let right = SCNView(frame: .zero, options: nil)
  private let rightBackground = UIImageView()
  private let rightEye = SCNNode()
  private let game = Game()
  private let hands = HandTracker()
  private var link: CADisplayLink?
  private var lastTick: CFTimeInterval = 0
  private var fps: Double = 0
  private var running = false
  private var autoPlaceAsked = false
  private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    backgroundColor = .black
    clipsToBounds = true

    left.scene = game.scene
    left.delegate = self
    left.session.delegate = self
    left.automaticallyUpdatesLighting = false
    left.rendersContinuously = true
    left.antialiasingMode = .none
    left.preferredFramesPerSecond = 60

    rightBackground.contentMode = .scaleAspectFill
    rightBackground.clipsToBounds = true
    rightBackground.isHidden = true

    right.scene = game.scene
    right.delegate = self
    right.isPlaying = true
    right.rendersContinuously = true
    right.antialiasingMode = .none
    right.preferredFramesPerSecond = 60
    right.backgroundColor = .clear
    right.isOpaque = false
    rightEye.camera = SCNCamera()
    game.scene.rootNode.addChildNode(rightEye)
    right.pointOfView = rightEye

    left.overlaySKScene = game.hud.makeScene()
    right.overlaySKScene = game.hud.makeScene()

    addSubview(left)
    addSubview(rightBackground)
    addSubview(right)

    let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
    addGestureRecognizer(tap)
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold(_:)))
    hold.minimumPressDuration = 0.8
    addGestureRecognizer(hold)

    hands.onHands = { [weak self] found in self?.handleHands(found) }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let b = bounds
    if stereo {
      left.frame = CGRect(x: 0, y: 0, width: b.width / 2, height: b.height)
      right.frame = CGRect(x: b.width / 2, y: 0, width: b.width / 2, height: b.height)
      right.isHidden = false
    } else {
      left.frame = b
      right.isHidden = true
    }
    rightBackground.frame = right.frame
    game.hud.layout(size: left.bounds.size)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil { start() } else { stop() }
  }

  private func emit(_ status: String) {
    onStatus(["status": status])
  }

  private func start() {
    if running { return }
    guard ARWorldTrackingConfiguration.isSupported else {
      emit("這支手機不支援 ARKit 空間追蹤")
      return
    }
    running = true
    let cfg = ARWorldTrackingConfiguration()
    cfg.planeDetection = [.horizontal]
    cfg.worldAlignment = .gravity
    left.session.run(cfg, options: [.resetTracking, .removeExistingAnchors])
    UIApplication.shared.isIdleTimerDisabled = true
    let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
    l.add(to: .main, forMode: .common)
    link = l
    game.say("看著桌面或地板，點一下螢幕放練習靶", secs: 6)
    emit("ready")
  }

  private func stop() {
    if !running { return }
    running = false
    link?.invalidate()
    link = nil
    left.session.pause()
    UIApplication.shared.isIdleTimerDisabled = false
  }

  private var orientation: UIInterfaceOrientation {
    window?.windowScene?.interfaceOrientation ?? .landscapeRight
  }

  // ---------- every screen refresh ----------
  @objc private func tick(_ link: CADisplayLink) {
    let t = link.timestamp
    let dt = lastTick > 0 ? min(0.1, t - lastTick) : 1.0 / 60
    lastTick = t
    if dt > 0 { fps = fps == 0 ? 1 / dt : fps * 0.95 + (1 / dt) * 0.05 }
    if let pov = left.pointOfView {
      game.camera = pov.simdWorldTransform
    } else if let frame = left.session.currentFrame {
      game.camera = frame.camera.transform
    }
    game.statsText = String(format: "%.0f fps｜手 %.0f 次/秒 %.0f ms", fps, hands.rate, hands.ms)
    game.update(dt: Float(dt))
  }

  // ---------- right eye: same camera, moved sideways ----------
  func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
    guard (renderer as AnyObject) === right, let pov = left.pointOfView else { return }
    if let cam = pov.camera, rightEye.camera !== cam { rightEye.camera = cam }
    var shift = matrix_identity_float4x4
    shift.columns.3 = simd_float4(eyeGap, 0, 0, 1)
    rightEye.simdWorldTransform = pov.simdWorldTransform * shift
  }

  // ---------- camera pictures ----------
  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    hands.process(frame)
    // ARSCNView normally draws the camera picture as the scene background, which the right eye shares.
    // If it does not on this phone, show the picture behind the right eye ourselves.
    if stereo && game.scene.background.contents == nil {
      rightBackground.isHidden = false
      var img = CIImage(cvPixelBuffer: frame.capturedImage).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
      if orientation == .landscapeLeft { img = img.oriented(.down) }
      if let cg = ciContext.createCGImage(img, from: img.extent) {
        rightBackground.image = UIImage(cgImage: cg)
      }
    } else if !rightBackground.isHidden {
      rightBackground.isHidden = true
    }
  }

  func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
    guard !game.targetPlaced, !autoPlaceAsked, anchors.contains(where: { $0 is ARPlaneAnchor }) else { return }
    autoPlaceAsked = true
    // found a table or the floor: put the target there by itself if nobody taps
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self = self, !self.game.targetPlaced else { return }
      self.placeAtCenter()
    }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    if let e = error as? ARError, e.code == .cameraUnauthorized {
      emit("沒有相機權限：請到 設定 > VR 魔法對戰 打開相機")
    } else {
      emit("空間追蹤出錯：\(error.localizedDescription)")
    }
  }

  func sessionWasInterrupted(_ session: ARSession) {
    game.say("畫面暫停了", secs: 2)
  }

  // ---------- hands ----------
  /// camera picture point (0...1, top left) -> point in the left eye view
  private func viewPoint(_ p: CGPoint, _ frame: ARFrame) -> CGPoint {
    let size = left.bounds.size
    let n = p.applying(frame.displayTransform(for: orientation, viewportSize: size))
    return CGPoint(x: n.x * size.width, y: n.y * size.height)
  }

  /// the point `depth` meters from the camera, seen at a spot of the left eye view
  private func worldPoint(_ vp: CGPoint, depth: Float) -> simd_float3 {
    let a = left.unprojectPoint(SCNVector3(Float(vp.x), Float(vp.y), 0))
    let b = left.unprojectPoint(SCNVector3(Float(vp.x), Float(vp.y), 1))
    let near = simd_float3(a.x, a.y, a.z), far = simd_float3(b.x, b.y, b.z)
    let dir = simd_normalize(far - near)
    return game.camPos + dir * depth
  }

  private func handleHands(_ found: [Hand]) {
    guard running, let frame = left.session.currentFrame else { return }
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
      let from = worldPoint(viewPoint(tip, frame), depth: 0.45)
      let away = Float(sqrt(max(0, 1 - flat * flat)))
      let to = worldPoint(viewPoint(ext, frame), depth: 0.6 + 1.2 * away)
      var dir = simd_normalize(to - from)
      let f = game.camForward
      let ahead = simd_dot(dir, f)
      if ahead < 0.25 { dir = simd_normalize(dir + f * (0.25 - ahead)) } // never back toward you
      intent.aim = (from: from, dir: dir)
    }
    if let h = found.first(where: { $0.isFist }) {
      intent.fist = true
      if let w = h.p(.middleMCP) ?? h.p(.wrist) { intent.fistAt = worldPoint(viewPoint(w, frame), depth: 0.45) }
    }
    intent.palm = found.contains(where: { $0.isOpenPalm })
    game.hands(intent)
  }

  // ---------- touches ----------
  private func placeAtCenter() {
    let center = CGPoint(x: left.bounds.midX, y: left.bounds.midY)
    if let q = left.raycastQuery(from: center, allowing: .estimatedPlane, alignment: .horizontal),
       let hit = left.session.raycast(q).first {
      game.placeTarget(at: simd_make_float3(hit.worldTransform.columns.3))
    } else {
      game.placeTargetAhead()
    }
  }

  @objc private func onTap() {
    placeAtCenter()
  }

  @objc private func onHold(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began else { return }
    stereo.toggle()
    game.say(stereo ? "左右眼模式（放進 VR 眼鏡）" : "單一畫面模式（不戴眼鏡測試）", secs: 2)
  }
}
