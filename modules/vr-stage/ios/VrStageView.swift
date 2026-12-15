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
  private var recorder: Recorder?
  private var lastHands: [Hand] = []
  private var lastStats: CFTimeInterval = 0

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
    // two eyes at the screen's full 3x is twice the pixels of the whole screen; 2x looks the same in the lenses
    let scale = min(UIScreen.main.scale, 2)
    left.contentScaleFactor = scale

    rightBackground.contentMode = .scaleAspectFill
    rightBackground.clipsToBounds = true
    rightBackground.isHidden = true

    right.scene = game.scene
    right.delegate = self
    right.isPlaying = true
    right.rendersContinuously = true
    right.antialiasingMode = .none
    right.preferredFramesPerSecond = 60
    right.contentScaleFactor = scale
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
    game.onCount = { [weak self] what in self?.recorder?.cast(what) }

    // leaving the app ends the play, so its video is closed and saved; coming back starts a new one
    let nc = NotificationCenter.default
    nc.addObserver(self, selector: #selector(appLeft), name: UIApplication.willResignActiveNotification, object: nil)
    nc.addObserver(self, selector: #selector(appBack), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func appLeft() { stop() }
  @objc private func appBack() { if window != nil { start() } }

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

  /// tell the screen around the game where spectators can watch
  private func emitLive() {
    let ip = LiveServer.wifiAddress()
    var o: [String: Any] = ["status": "live"]
    if let ip = ip { o["url"] = "http://\(ip):\(LiveServer.port)" }
    onStatus(o)
    recorder?.event("live", ["url": o["url"] ?? "沒有 Wi-Fi"])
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
    recorder = Recorder()
    emit("ready")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.emitLive() }
  }

  private func stop() {
    if !running { return }
    running = false
    link?.invalidate()
    link = nil
    left.session.pause()
    UIApplication.shared.isIdleTimerDisabled = false
    recorder?.stop()
    recorder = nil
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
    if t - lastStats >= 0.5 { // the text is redrawn when it changes, so change it twice a second
      lastStats = t
      game.statsText = String(format: "%.0f fps｜手 %.0f 次/秒 %.0f ms", fps, hands.rate, hands.ms)
    }
    game.update(dt: Float(dt))
    if let rec = recorder {
      var state = game.debugState
      state["fps"] = Int(fps.rounded())
      state["handRate"] = Int(hands.rate.rounded())
      state["handMs"] = Int(hands.ms.rounded())
      state["stereo"] = stereo
      rec.maybeState(state, stats: game.statsText, now: t)
      if rec.wantsShot(t), let frame = left.session.currentFrame {
        let img = left.snapshot()
        rec.shot(img, viewSize: left.bounds.size, hands: lastHands, toView: { self.viewPoint($0, frame) }, stats: game.statsText, now: t)
      }
    }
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
    let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
    if !planes.isEmpty { recorder?.event("plane", ["count": planes.count, "y": planes.map { ($0.transform.columns.3.y * 100).rounded() / 100 }]) }
    guard !game.targetPlaced, !autoPlaceAsked, !planes.isEmpty else { return }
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
    recorder?.event("error", ["message": error.localizedDescription])
  }

  func sessionWasInterrupted(_ session: ARSession) {
    game.say("畫面暫停了", secs: 2)
    recorder?.event("error", ["message": "AR session interrupted"])
  }

  // ---------- hands ----------
  /// camera picture point (0...1, top left) -> point in the left eye view
  private func viewPoint(_ p: CGPoint, _ frame: ARFrame) -> CGPoint {
    let size = left.bounds.size
    let n = p.applying(frame.displayTransform(for: orientation, viewportSize: size))
    return CGPoint(x: n.x * size.width, y: n.y * size.height)
  }

  /// a world point -> camera picture point (0...1, top left), or nil when it is behind you
  private func picturePoint(_ w: simd_float3, _ frame: ARFrame) -> CGPoint? {
    let v = left.projectPoint(SCNVector3(w.x, w.y, w.z))
    guard v.z > 0, v.z < 1 else { return nil }
    let size = left.bounds.size
    guard size.width > 0, size.height > 0 else { return nil }
    let n = CGPoint(x: CGFloat(v.x) / size.width, y: CGFloat(v.y) / size.height)
    return n.applying(frame.displayTransform(for: orientation, viewportSize: size).inverted())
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
    var target: (pic: CGPoint, world: simd_float3)?
    if let tc = game.aimTarget, let pic = picturePoint(tc, frame) { target = (pic, tc) }
    let intent = HandAim.intent(found, forward: game.camForward, target: target) { p, depth in
      self.worldPoint(self.viewPoint(p, frame), depth: depth)
    }
    lastHands = found
    recorder?.note(hands: found, intent: intent)
    game.hands(intent)
  }

  // ---------- touches ----------
  private func placeAtCenter() {
    let center = CGPoint(x: left.bounds.midX, y: left.bounds.midY)
    if let q = left.raycastQuery(from: center, allowing: .estimatedPlane, alignment: .horizontal),
       let hit = left.session.raycast(q).first {
      game.placeTarget(at: simd_make_float3(hit.worldTransform.columns.3))
      recorder?.event("target", ["on": "plane", "distance": (simd_distance(game.camPos, simd_make_float3(hit.worldTransform.columns.3)) * 100).rounded() / 100])
    } else {
      game.placeTargetAhead()
      recorder?.event("target", ["on": "ahead"])
    }
  }

  @objc private func onTap() {
    placeAtCenter()
  }

  @objc private func onHold(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began else { return }
    stereo.toggle()
    recorder?.event("stereo", ["on": stereo])
    game.say(stereo ? "左右眼模式（放進 VR 眼鏡）" : "單一畫面模式（不戴眼鏡測試）", secs: 2)
  }
}
