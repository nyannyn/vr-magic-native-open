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
  private let bgQueue = DispatchQueue(label: "vrstage.rightbg", qos: .userInitiated)
  private var recorder: Recorder?
  private var lastHands: [Hand] = []
  private var lastStats: CFTimeInterval = 0
  // where the main thread's time goes, for the play log
  private var tickMs: Double = 0, shotMs: Double = 0
  private var shotWay = ""
  private var shotRenderer: SCNRenderer?
  private var rightBgBusy = false
  private var rendererChecked = false, rendererFailed = false
  private var lat = Latency()
  private var maxTickGap: Double = 0
  /// time between pictures of each eye, written on SceneKit's drawing thread
  private let eyeLock = NSLock()
  private var eyeLast: [Int: CFTimeInterval] = [:], eyeMaxGap: [Int: Double] = [:]

  /// latency of the hand results over the last second: average and worst, in ms
  struct Latency {
    var n = 0, camSum = 0.0, camMax = 0.0, gameSum = 0.0, gameMax = 0.0
    mutating func add(camToHand c: Double, handToGame g: Double) {
      n += 1; camSum += c; camMax = max(camMax, c); gameSum += g; gameMax = max(gameMax, g)
    }
    /// numbers for the log, and start the next second
    mutating func take() -> [String: Any] {
      defer { self = Latency() }
      guard n > 0 else { return [:] }
      let r = { (v: Double) in (v * 10).rounded() / 10 }
      return ["camToHandMs": r(camSum / Double(n)), "camToHandMaxMs": r(camMax),
              "handToGameMs": r(gameSum / Double(n)), "handToGameMaxMs": r(gameMax), "detections": n]
    }
  }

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

    hands.onHands = { [weak self] found, frameT, doneT in self?.handleHands(found, frameT: frameT, doneT: doneT) }
    game.onCount = { [weak self] what, ms in self?.recorder?.cast(what, ms: ms) }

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
    let t0 = CACurrentMediaTime()
    let t = link.timestamp
    let dt = lastTick > 0 ? min(0.1, t - lastTick) : 1.0 / 60
    if lastTick > 0 { maxTickGap = max(maxTickGap, (t - lastTick) * 1000) }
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
      if rec.stateDue(t) {
        var state = game.debugState
        state["fps"] = Int(fps.rounded())
        state["handRate"] = Int(hands.rate.rounded())
        state["handMs"] = Int(hands.ms.rounded())
        state["stereo"] = stereo
        state["tickMs"] = (tickMs * 10).rounded() / 10
        state["shotMs"] = (shotMs * 10).rounded() / 10
        state["shotWay"] = shotWay
        state["shotsSkipped"] = rec.skipped
        state["rightBg"] = !rightBackground.isHidden
        state["heat"] = ["nominal", "fair", "serious", "critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)]
        if let d = game.targetDistance { state["targetDistance"] = Recorder.r2(d) }
        for (k, v) in lat.take() { state[k] = v }
        state["maxTickGapMs"] = (maxTickGap * 10).rounded() / 10
        maxTickGap = 0
        eyeLock.lock()
        state["leftEyeMaxGapMs"] = ((eyeMaxGap[0] ?? 0) * 10).rounded() / 10
        state["rightEyeMaxGapMs"] = ((eyeMaxGap[1] ?? 0) * 10).rounded() / 10
        eyeMaxGap = [:]
        eyeLock.unlock()
        rec.writeState(state, stats: game.statsText, now: t)
      }
      if rec.wantsShot(t), let frame = left.session.currentFrame {
        let s0 = CACurrentMediaTime()
        let img = shotPicture(t)
        let took = (CACurrentMediaTime() - s0) * 1000
        shotMs = shotMs == 0 ? took : shotMs * 0.8 + took * 0.2
        rec.shot(img, viewSize: left.bounds.size, hands: lastHands, toView: { self.viewPoint($0, frame) }, stats: game.statsText, now: t)
      }
    }
    let spent = (CACurrentMediaTime() - t0) * 1000
    tickMs = tickMs == 0 ? spent : tickMs * 0.95 + spent * 0.05
  }

  /// The picture for the recording. ARSCNView.snapshot() draws the whole eye again at full size and waits for it
  /// on the main thread, which cost the game its frame rate. A small offscreen renderer of the same scene and camera
  /// draws only the 640 pixels the video keeps. It needs the camera picture as the scene background
  /// (ARSCNView puts it there); if it is not there, the full snapshot is used.
  private func shotPicture(_ t: CFTimeInterval) -> UIImage {
    let size = left.bounds.size
    guard !rendererFailed, let pov = left.pointOfView, game.scene.background.contents != nil, size.width > 0, size.height > 0 else {
      shotWay = "snapshot"
      return left.snapshot()
    }
    let r: SCNRenderer
    if let made = shotRenderer {
      r = made
    } else {
      r = SCNRenderer(device: left.device, options: nil)
      r.scene = game.scene
      r.overlaySKScene = game.hud.makeScene()
      game.hud.layout(size: size)
      shotRenderer = r
    }
    r.pointOfView = pov
    shotWay = "renderer"
    let w = Recorder.shotWidth
    let px = CGSize(width: w, height: (w * size.height / size.width / 2).rounded() * 2)
    let img = r.snapshot(atTime: t, with: px, antialiasingMode: .none)
    if !rendererChecked {
      // the camera picture may not draw outside ARSCNView on some phones: then the picture is nearly black
      rendererChecked = true
      if VrStageView.brightness(img) < 0.02 {
        rendererFailed = true
        recorder?.event("error", ["message": "small renderer drew no camera picture; using full snapshots"])
        shotWay = "snapshot"
        return left.snapshot()
      }
    }
    return img
  }

  /// average brightness 0...1, from an 8x8 copy of the picture
  private static func brightness(_ img: UIImage) -> CGFloat {
    guard let cg = img.cgImage else { return 0 }
    var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
    let drawn = px.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(data: buf.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
      return true
    }
    if !drawn { return 1 }
    var sum = 0
    for i in stride(from: 0, to: px.count, by: 4) { sum += Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) }
    return CGFloat(sum) / CGFloat(64 * 3 * 255)
  }

  // ---------- right eye: same camera, moved sideways ----------
  func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
    let eye = (renderer as AnyObject) === right ? 1 : 0
    let now = CACurrentMediaTime()
    eyeLock.lock()
    if let last = eyeLast[eye] { eyeMaxGap[eye] = max(eyeMaxGap[eye] ?? 0, (now - last) * 1000) }
    eyeLast[eye] = now
    eyeLock.unlock()
    guard eye == 1, let pov = left.pointOfView else { return }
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
    // The picture is converted off the main thread, one at a time; a new one is skipped while the last is busy.
    if stereo && game.scene.background.contents == nil {
      rightBackground.isHidden = false
      if rightBgBusy { return }
      rightBgBusy = true
      let buffer = frame.capturedImage
      let flip = orientation == .landscapeLeft
      let ctx = ciContext
      bgQueue.async { [weak self] in
        var img = CIImage(cvPixelBuffer: buffer).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        if flip { img = img.oriented(.down) }
        let cg = ctx.createCGImage(img, from: img.extent)
        DispatchQueue.main.async {
          guard let self = self else { return }
          self.rightBgBusy = false
          if let cg = cg, !self.rightBackground.isHidden { self.rightBackground.image = UIImage(cgImage: cg) }
        }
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

  private func handleHands(_ found: [Hand], frameT: CFTimeInterval, doneT: CFTimeInterval) {
    guard running, let frame = left.session.currentFrame else { return }
    lat.add(camToHand: (doneT - frameT) * 1000, handToGame: (CACurrentMediaTime() - doneT) * 1000)
    var target: (pic: CGPoint, world: simd_float3, picRadius: CGFloat)?
    if let tc = game.aimTarget, let pic = picturePoint(tc, frame),
       let edge = picturePoint(tc + game.camRight * Game.faceRadius, frame) {
      let a = found.first?.aspect ?? 4.0 / 3.0
      target = (pic, tc, hypot((edge.x - pic.x) * a, edge.y - pic.y))
    }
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
      let p = simd_make_float3(hit.worldTransform.columns.3)
      game.placeTarget(at: p)
      // the surface may be closer than 1 m; the target is then moved back, so both are logged
      recorder?.event("target", ["on": "plane", "surface": Recorder.r2(simd_distance(game.camPos, p)),
                                 "distance": Recorder.r2(game.targetDistance ?? 0)])
    } else {
      game.placeTargetAhead()
      recorder?.event("target", ["on": "ahead", "distance": Recorder.r2(game.targetDistance ?? 0)])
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
