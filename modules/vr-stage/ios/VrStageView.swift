import ExpoModulesCore
import ARKit
import SceneKit
import CoreImage
import UIKit
import simd
import CoreMotion

/// The whole VR screen: ARKit follows the phone in the room, the left eye is an ARSCNView
/// (camera picture + 3D), the right eye is a second SceneKit view of the same scene from 6.4 cm to the right.
/// Apple Vision reads the hands from the same camera pictures.
final class VrStageView: ExpoView, ARSessionDelegate, ARSCNViewDelegate {
  let onStatus = EventDispatcher()

  var stereo = true { didSet { setNeedsLayout() } }
  /// the 眼鏡設定 screen: grid and red cross on, no play recording
  var calibrate = false {
    didSet {
      guard calibrate != oldValue else { return }
      applyLens()
      if calibrate { game.say("放進眼鏡看：兩個紅十字要合成一個，格線要直", secs: 30) }
    }
  }

  /// 節奏模式: "kid" or "adult"; anything else is free play (set by the start screen before the play)
  var mode = "" {
    didSet {
      switch mode {
      case "kid": game.rhythmLevel = .kid
      case "adult": game.rhythmLevel = .adult
      default: game.rhythmLevel = nil
      }
    }
  }
  private var music: RhythmMusic?
  /// how the last fireball's surface was found: "plane" (one ARKit has found) or "estimated" (a guess on the spot)
  private var lastHitBy = ""

  /// ARKit's own view: runs the session and keeps the camera picture and camera in the shared scene up to date.
  /// It sits under leftEye and is only seen when the scene has no camera picture of its own (see arShowsLeft).
  /// With the lens pass on it, the left eye came out moved far to the right (0.1.0 (12)), so both eyes are now
  /// plain SceneKit views drawn the same way.
  private let left = ARSCNView(frame: .zero)
  private let leftEye = SCNView(frame: .zero, options: nil)
  private let leftEyeNode = SCNNode()
  private var arShowsLeft = false
  private var eyeChecked = false
  private var targetChecked = false
  private let right = SCNView(frame: .zero, options: nil)
  private let rightBackground = UIImageView()
  private let rightEye = SCNNode()
  private let game = Game()
  private let hands = HandTracker()
  private lazy var occluder = HandOccluder(device: left.device)
  private var mapChecked = false
  private var link: CADisplayLink?
  private var lastTick: CFTimeInterval = 0
  private var fps: Double = 0
  private var running = false
  // the practice target appears by itself once the room is tracked well and the head is still for a moment
  private var planeCount = 0
  private var trackedSince: CFTimeInterval?
  private var stillSince: CFTimeInterval?
  private var lastLook: (t: CFTimeInterval, f: simd_float3)?
  /// tracking good this long, head still this long (under `stillDegPerSec`), and a floor or table found;
  /// with no surface after `noSurfaceSecs` of good tracking the target goes 2 m ahead
  static let trackedSecs: Double = 1.0, stillSecs: Double = 0.5, stillDegPerSec: Float = 25, noSurfaceSecs: Double = 6
  /// with no floor or table found, how long it keeps asking her to look down before putting it out at a guess
  static let lookDownSecs: Double = 10
  private var lastPlaceTry: Double = 0
  private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
  private let bgQueue = DispatchQueue(label: "vrstage.rightbg", qos: .userInitiated)
  private var recorder: Recorder?
  private var lastHands: [Hand] = []
  private var lastStats: CFTimeInterval = 0
  // where the main thread's time goes, for the play log
  private var tickMs: Double = 0, shotMs: Double = 0
  private var shotWay = ""
  // right eye fallback picture: set on the main thread, read on ARKit's queue
  private let bgLock = NSLock()
  private var rightBgBusy = false, wantRightBg = false, flipRightBg = false
  private let arQueue = DispatchQueue(label: "vrstage.ar", qos: .userInteractive)
  private var lat = Latency()
  private var maxTickGap: Double = 0
  private var startT: CFTimeInterval = 0

  // ---------- lens pass (LensFix) and head turn (HeadPredict) ----------
  private var lens = LensSettings.load()
  private var techError: String?
  private let head = HeadPredict()
  private let motion = CMMotionManager()
  private let motionQueue: OperationQueue = {
    let q = OperationQueue()
    q.maxConcurrentOperationCount = 1
    q.qualityOfService = .userInteractive
    return q
  }()
  /// iPhone screens are 460 pixels per inch; used to turn the lens gap in mm into points
  static let screenPpi: CGFloat = 460
  /// how long after SceneKit starts drawing a picture the screen shows it
  static let showAhead = 0.022
  // set on the main thread, read on SceneKit's drawing threads
  private let lensLock = NSLock()
  private var lensOn = false, predictOn = false, gridOn = false
  private var eyeGapNow: Float = 0.063
  private var liveTech: [Int: SCNTechnique] = [:]
  private var warpN = 0, warpMiss = 0, warpDeg = 0.0, warpDegMax = 0.0, warpAge = 0.0
  private var tan = SIMD2<Float>(0, 0)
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
    // nobody sees this view's own picture (leftEye covers it), so it draws small
    left.contentScaleFactor = 1

    leftEye.scene = game.scene
    leftEye.delegate = self
    leftEye.isPlaying = true
    leftEye.rendersContinuously = true
    leftEye.antialiasingMode = .none
    leftEye.preferredFramesPerSecond = 60
    leftEye.backgroundColor = .black
    leftEyeNode.camera = SCNCamera()
    game.scene.rootNode.addChildNode(leftEyeNode)
    game.scene.rootNode.addChildNode(occluder.node)
    leftEye.pointOfView = leftEyeNode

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

    leftEye.overlaySKScene = game.hud.makeScene()
    right.overlaySKScene = game.hud.makeScene()

    addSubview(left)
    addSubview(leftEye)
    addSubview(rightBackground)
    addSubview(right)

    let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold(_:)))
    hold.minimumPressDuration = 0.8
    addGestureRecognizer(hold)

    // camera pictures arrive on ARKit's own queue so the hands never wait for the main thread
    left.session.delegateQueue = arQueue
    game.onCount = { [weak self] what, ms in
      self?.recorder?.cast(what, ms: ms, way: what == "fireball" ? self?.game.lastFireWay : nil)
      // a moment later (once the hand sheet has had a frame): is the spell drawn in front of her hand?
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        guard let self = self, var o = self.game.occlusionInfo(what) else { return }
        o["handSheetShown"] = !self.occluder.node.isHidden
        o["keepOut"] = self.occluder.keepOutOn
        o["recordedFrom"] = self.shotWay
        self.recorder?.event("occlusion", o)
      }
    }
    game.onCharge = { [weak self] what, ms in self?.recorder?.event("charge", ["gesture": what, "ms": ms]) }
    // 節奏模式: the song starts when the monster has its spot; the beats and the result go into the log
    game.onRhythmStart = { [weak self] r in
      guard let self = self else { return }
      self.music?.stop()
      let m = RhythmMusic(rhythm: r)
      let ok = m.start()
      self.music = ok ? m : nil
      self.recorder?.event("music", ["on": ok, "outputDelayMs": (m.outputDelay * 1000).rounded()])
      if !ok { self.game.say("沒有聲音也可以玩：看雞排怪的提示出招", secs: 4) }
    }
    game.onRhythmBlip = { [weak self] good in self?.music?.blip(good: good) }
    game.onRhythmEvent = { [weak self] name, info in
      guard let self = self else { return }
      self.recorder?.event(name, info)
      if name == "rhythmEnd" {
        self.music?.stop(); self.music = nil
        if let res = self.game.rhythmResult { self.emit("結果：" + Game.resultLine(res)) }
      }
    }
    // where a fireball that misses strikes the room: ARKit finds the first surface along its line, from the planes
    // it has found and the ones it can make out on the spot (with a LiDAR phone, from real depth)
    // Without LiDAR ARKit's on-the-spot guesses at walls can be far off, and the mark then hangs in the air
    // ((33) 12-21: surface=wall with no wall found): there only surfaces it has really found count.
    let hasDepth = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    game.surfaceHit = { [weak self] from, dir, far in
      guard let self = self else { return nil }
      let kinds: [ARRaycastQuery.Target] = hasDepth ? [.existingPlaneGeometry, .estimatedPlane] : [.existingPlaneGeometry]
      for allow in kinds {
        let q = ARRaycastQuery(origin: from, direction: dir, allowing: allow, alignment: .any)
        let hits = self.left.session.raycast(q).filter {
          let p = simd_float3($0.worldTransform.columns.3.x, $0.worldTransform.columns.3.y, $0.worldTransform.columns.3.z)
          let d = simd_dot(p - from, dir)
          return d > 0.15 && d < far
        }
        if let h = hits.first {
          self.lastHitBy = allow == .existingPlaneGeometry ? "plane" : "estimated"
          let c = h.worldTransform.columns
          return (simd_float3(c.3.x, c.3.y, c.3.z), simd_float3(c.1.x, c.1.y, c.1.z))
        }
      }
      return nil
    }
    // the surface under the monster: straight down from 0.4 m above the spot, horizontal surfaces only. Found
    // planes only (their real extent), so past a table's edge there is nothing; estimated spots would carry on
    // into the air
    game.surfaceBelow = { [weak self] p in
      guard let self = self else { return nil }
      let from = p + simd_float3(0, 0.4, 0)
      let q = ARRaycastQuery(origin: from, direction: simd_float3(0, -1, 0), allowing: .existingPlaneGeometry, alignment: .horizontal)
      let ys = self.left.session.raycast(q).map { $0.worldTransform.columns.3.y }.filter { $0 > p.y - 1.2 && $0 < p.y + 0.15 }
      // the highest surface under it (a table top, not the floor beneath the table)
      return ys.max()
    }
    game.onImpact = { [weak self] info in
      guard let self = self else { return }
      var o = info
      if (info["way"] as? String) == "surface" { o["by"] = self.lastHitBy }
      o["lidar"] = hasDepth
      DispatchQueue.main.async { self.recorder?.event("fireImpact", o) }
    }

    // leaving the app ends the play, so its video is closed and saved; coming back starts a new one
    let nc = NotificationCenter.default
    nc.addObserver(self, selector: #selector(appLeft), name: UIApplication.willResignActiveNotification, object: nil)
    nc.addObserver(self, selector: #selector(appBack), name: UIApplication.didBecomeActiveNotification, object: nil)
    nc.addObserver(self, selector: #selector(lensChanged), name: LensSettings.changed, object: nil)
    applyLens()
  }

  @objc private func lensChanged() {
    lens = LensSettings.load()
    applyLens()
    recorder?.event("lens", lensLog)
  }

  private var pointsPerMm: CGFloat { VrStageView.screenPpi / UIScreen.main.nativeScale / 25.4 }

  private var lensLog: [String: Any] {
    var o = lens.dict
    o["on"] = liveTech.count == 2
    o["scale"] = leftEye.contentScaleFactor
    o["pointsPerMm"] = (pointsPerMm * 100).rounded() / 100
    o["eye"] = [Int(leftEye.bounds.width), Int(leftEye.bounds.height)]
    o["screen"] = Int(bounds.width)
    o["arShowsLeft"] = arShowsLeft
    if let e = techError { o["error"] = e }
    return o
  }

  /// resolution, lens pass and its numbers for each eye; the lens pass is only used with two eyes
  private func applyLens() {
    let scale = lens.native ? UIScreen.main.nativeScale : min(UIScreen.main.scale, 2)
    if leftEye.contentScaleFactor != scale {
      leftEye.contentScaleFactor = scale
      right.contentScaleFactor = scale
    }
    let arScale: CGFloat = arShowsLeft ? scale : 1
    if left.contentScaleFactor != arScale { left.contentScaleFactor = arScale }
    var live: [Int: SCNTechnique] = [:]
    if stereo && leftEye.bounds.width > 0 && techError == nil && !arShowsLeft {
      for (i, view) in [(0, leftEye), (1, right)] {
        if view.technique == nil {
          let (t, e) = LensFix.makeTechnique(device: view.device ?? left.device)
          if let t = t { view.technique = t } else {
            techError = e ?? "lens pass"
            recorder?.event("error", ["message": "lens pass: \(techError ?? "")"])
          }
        }
        // the view keeps its own copy: change that one
        if let t = view.technique {
          LensFix.set(t, LensUniforms.make(lens, eye: i, viewSize: view.bounds.size, screenWidth: bounds.width, pointsPerMm: pointsPerMm))
          live[i] = t
        }
      }
    }
    if live.count < 2 {
      live = [:]
      if leftEye.technique != nil { leftEye.technique = nil }
      if right.technique != nil { right.technique = nil }
    }
    let xs: [CGFloat] = live.isEmpty ? [] : [0, 1].map {
      CGFloat(LensUniforms.make(lens, eye: $0, viewSize: left.bounds.size, screenWidth: bounds.width, pointsPerMm: pointsPerMm).a.x)
    }
    if xs != game.hud.lensX {
      game.hud.lensX = xs
      game.hud.layout(size: left.bounds.size)
    }
    lensLock.lock()
    liveTech = live
    lensOn = !live.isEmpty
    predictOn = lensOn && lens.predict
    gridOn = calibrate
    eyeGapNow = lens.gapMm / 1000
    lensLock.unlock()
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
    leftEye.frame = left.frame
    rightBackground.frame = right.frame
    game.hud.layout(size: left.bounds.size)
    applyLens()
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
    // walls too, so a fireball that misses can leave its mark on them
    cfg.planeDetection = [.horizontal, .vertical]
    cfg.worldAlignment = .gravity
    // her hand hides the target behind it: ARKit marks where a person is and how far (see HandOccluder)
    let canHide = ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentationWithDepth)
    if canHide { cfg.frameSemantics.insert(.personSegmentationWithDepth) }
    left.session.run(cfg, options: [.resetTracking, .removeExistingAnchors])
    UIApplication.shared.isIdleTimerDisabled = true
    if motion.isDeviceMotionAvailable {
      motion.deviceMotionUpdateInterval = 1.0 / 200
      let head = self.head
      motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { m, _ in
        guard let m = m else { return }
        let q = m.attitude.quaternion
        head.add(t: m.timestamp, q: simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w))
      }
    }
    let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
    l.add(to: .main, forMode: .common)
    link = l
    startT = CACurrentMediaTime()
    eyeChecked = false; shotRendererOk = nil
    planeCount = 0; trackedSince = nil; stillSince = nil; lastLook = nil
    mapChecked = false
    occluder.node.isHidden = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.recorder?.event("handHides", ["on": canHide]) }
    targetChecked = false
    if techError?.hasPrefix("eyes not mirrored") == true { techError = nil }
    if calibrate {
      game.say("放進眼鏡看：兩個紅十字要合成一個，格線要直", secs: 30)
    } else {
      game.say("看看四周的地板或桌面，畫面穩定後雞排怪會自己出現", secs: 6)
    }
    emit("ready")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.emitLive() }
  }

  private func stop() {
    if !running { return }
    running = false
    link?.invalidate()
    link = nil
    left.session.pause()
    motion.stopDeviceMotionUpdates()
    UIApplication.shared.isIdleTimerDisabled = false
    music?.stop(); music = nil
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
      let hs = hands.stats()
      game.statsText = String(format: "%.0f fps｜手 %.0f 次/秒 %.0f ms", fps, hs.rate, hs.ms)
    }
    if running, let f = left.session.currentFrame {
      hands.setToView(f.displayTransform(for: orientation, viewportSize: CGSize(width: 1, height: 1)))
      occluder.setCamera(intrinsics: f.camera.intrinsics, size: f.camera.imageResolution)
      occluder.node.simdWorldTransform = f.camera.transform
      occluder.show(picture: f.capturedImage, mask: f.segmentationBuffer, depth: f.estimatedDepthData)
      let sw = game.shieldWorld
      occluder.keepOut(center: sw?.center, edge: sw?.edge)
      if !mapChecked, t - startT > 3 { checkHandMap(f) }
    }
    if running, let f = left.session.currentFrame { noteTracking(f) }
    if running { takeHands() }
    watchForTarget(t)
    // the 眼鏡設定 screen records nothing; its flag may arrive just after the view starts
    if running, recorder == nil, !calibrate, t - startT > 0.3 {
      recorder = Recorder()
      recorder?.event("lens", lensLog)
    }
    // the scene normally holds ARKit's camera picture; on a phone where it does not, ARKit's own view shows
    // the left eye (without the lens pass) and the right eye gets the converted picture behind it
    let noPicture = running && t - startT > 1 && game.scene.background.contents == nil
    if noPicture != arShowsLeft {
      arShowsLeft = noPicture
      leftEye.isHidden = noPicture
      applyLens()
      recorder?.event("lens", lensLog)
    }
    if running, !eyeChecked, t - startT > 3 { checkEyes() }
    if running, eyeChecked, !targetChecked, game.targetPlaced, t - startT > 4 { checkTargetShows(t) }
    let want = stereo && game.scene.background.contents == nil
    if rightBackground.isHidden == want { rightBackground.isHidden = !want }
    bgLock.lock(); wantRightBg = want; flipRightBg = orientation == .landscapeLeft; bgLock.unlock()
    game.update(dt: Float(dt))
    if let rec = recorder {
      if rec.stateDue(t) {
        var state = game.debugState
        state["fps"] = Int(fps.rounded())
        let hs = hands.stats()
        state["handRate"] = Int(hs.rate.rounded())
        state["handMs"] = Int(hs.ms.rounded())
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
        for (k, v) in takeWarpStats() { state[k] = v }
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

  /// The picture for the recording. ARKit's own view (`left`) adds Apple's people occlusion as a last step, by real
  /// distance: her hand at 0.45 m hides the shield (drawn 6 m away so both eyes agree) and part of her fireball,
  /// though in the glasses (plain SceneKit views, no such step) both are drawn in front of her hand. So recordings
  /// showed a problem her eyes did not have, and the eyes' problem (the hand sheet over the fireball) looked like
  /// the same thing. Now the recording draws the shared scene again with a renderer exactly the AR view's size and
  /// camera, which has no Apple occlusion, only our hand sheet, like the eyes.
  /// (A small offscreen renderer of another size drew the camera picture turned 90° before, so the first pictures
  /// are compared with the AR view's own; if they do not match, the recording keeps the AR view's snapshot.)
  private lazy var shotRenderer: SCNRenderer = {
    let r = SCNRenderer(device: left.device, options: nil)
    r.scene = game.scene
    // the text and the 節奏模式 rings over the recording too, so the play's pictures show what she saw
    // (after (34) 12-21 the key moment sheets had none of it)
    r.overlaySKScene = game.hud.makeScene()
    game.hud.layout(size: left.bounds.size)
    return r
  }()
  /// nil: not checked yet; true: the renderer's picture matches the AR view's
  private var shotRendererOk: Bool?
  private func rendererShot(_ t: CFTimeInterval) -> UIImage? {
    guard let pov = left.pointOfView, left.bounds.width > 0, !arShowsLeft, game.scene.background.contents != nil else { return nil }
    shotRenderer.pointOfView = pov
    let k: CGFloat = 1 // the size the text was laid out for
    return shotRenderer.snapshot(atTime: t, with: CGSize(width: left.bounds.width * k, height: left.bounds.height * k), antialiasingMode: .none)
  }
  private func shotPicture(_ t: CFTimeInterval) -> UIImage {
    if shotRendererOk == nil, t - startT > 2, let mine = rendererShot(t) {
      let theirs = left.snapshot()
      let a = VrStageView.grid(mine), b = VrStageView.grid(theirs)
      let c = VrStageView.correlation(a, b)
      shotRendererOk = c > 0.6
      recorder?.event("shotCheck", ["match": Recorder.r2(Float(c)), "use": shotRendererOk == true ? "eyesScene" : "snapshot",
                                    "size": [Int(mine.size.width * mine.scale), Int(mine.size.height * mine.scale)]])
    }
    if shotRendererOk == true, let img = rendererShot(t) {
      shotWay = "eyesScene"
      return img
    }
    shotWay = "snapshot"
    return left.snapshot()
  }

  /// 8x8 grey levels of a picture, to compare two pictures of the same view
  private static func grid(_ img: UIImage) -> [Double] {
    guard let cg = img.cgImage else { return [] }
    var px = [UInt8](repeating: 0, count: 8 * 8 * 4)
    let drawn = px.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(data: buf.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
      return true
    }
    guard drawn else { return [] }
    var out: [Double] = []
    out.reserveCapacity(64)
    for i in 0..<64 {
      let r = Double(px[i * 4]), g = Double(px[i * 4 + 1]), b = Double(px[i * 4 + 2])
      out.append((r + g + b) / 3)
    }
    return out
  }
  private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
    guard a.count == b.count, a.count > 1 else { return 0 }
    let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
    var sab = 0.0, saa = 0.0, sbb = 0.0
    for (x, y) in zip(a, b) { sab += (x - ma) * (y - mb); saa += (x - ma) * (x - ma); sbb += (y - mb) * (y - mb) }
    return saa > 0 && sbb > 0 ? sab / (saa * sbb).squareRoot() : 0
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
  /// 0 = left eye, 1 = right eye, nil = ARKit's own view
  private func eyeOf(_ renderer: SCNSceneRenderer) -> Int? {
    let r = renderer as AnyObject
    if r === right { return 1 }
    if r === leftEye { return 0 }
    return nil
  }

  func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
    guard let eye = eyeOf(renderer) else { return }
    let now = CACurrentMediaTime()
    eyeLock.lock()
    if let last = eyeLast[eye] { eyeMaxGap[eye] = max(eyeMaxGap[eye] ?? 0, (now - last) * 1000) }
    eyeLast[eye] = now
    eyeLock.unlock()
    guard let pov = left.pointOfView else { return }
    let node = eye == 1 ? rightEye : leftEyeNode
    if let cam = pov.camera, node.camera !== cam { node.camera = cam }
    if eye == 0 {
      node.simdWorldTransform = pov.simdWorldTransform
      return
    }
    lensLock.lock(); let gap = eyeGapNow; lensLock.unlock()
    var shift = matrix_identity_float4x4
    shift.columns.3 = simd_float4(gap, 0, 0, 1)
    node.simdWorldTransform = pov.simdWorldTransform * shift
  }

  /// Once a play, 3 s in: are the two eye pictures mirror images of each other around the screen's middle?
  /// The middle of the lit part of each eye is measured; with the lens pass the left one sits as far right of
  /// its eye's middle as the right one sits left. If not, the lens pass is turned off for this play and logged.
  private func checkEyes() {
    eyeChecked = true
    guard stereo, !arShowsLeft else { return }
    let s0 = CACurrentMediaTime()
    let l = VrStageView.litMiddle(leftEye.snapshot()), r = VrStageView.litMiddle(right.snapshot())
    let took = (CACurrentMediaTime() - s0) * 1000
    lensLock.lock(); let on = lensOn; lensLock.unlock()
    var o: [String: Any] = ["leftMiddle": l.map(Recorder.r2) ?? -1, "rightMiddle": r.map(Recorder.r2) ?? -1,
                            "lensOn": on, "ms": took.rounded()]
    if on {
      let w = leftEye.bounds.size
      o["leftLens"] = Recorder.r2(LensUniforms.make(lens, eye: 0, viewSize: w, screenWidth: bounds.width, pointsPerMm: pointsPerMm).a.x)
      o["rightLens"] = Recorder.r2(LensUniforms.make(lens, eye: 1, viewSize: w, screenWidth: bounds.width, pointsPerMm: pointsPerMm).a.x)
    }
    if let l = l, let r = r {
      let off = (l - 0.5) + (r - 0.5)
      o["off"] = Recorder.r2(off)
      if on && abs(off) > 0.08 {
        techError = String(format: "eyes not mirrored: left middle %.2f, right middle %.2f", l, r)
        o["turnedOff"] = true
        applyLens()
        game.say("左右眼畫面對不上，這局先關掉鏡片修正", secs: 4)
      }
    }
    recorder?.event("eyeCheck", o)
  }

  /// Once a play, when the target is in view: does the left eye as drawn on the screen show the target?
  /// The monster's golden brown is counted in the eye's own picture and in a plain drawing of the same view.
  /// 0.1.0 (13) drew the camera picture and the text but no 3D things in the eyes; if that happens again the
  /// lens pass is turned off for this play and a targetCheck event says so.
  private func checkTargetShows(_ t: CFTimeInterval) {
    guard stereo, !arShowsLeft, leftEye.bounds.width > 0 else { targetChecked = true; return }
    let p = leftEye.projectPoint(SCNVector3(game.targetCenter))
    let b = leftEye.bounds
    // wait until the target is well inside the picture and in front
    guard p.z > 0, p.z < 1, CGFloat(p.x) > b.width * 0.2, CGFloat(p.x) < b.width * 0.8,
          CGFloat(p.y) > b.height * 0.2, CGFloat(p.y) < b.height * 0.8 else { return }
    targetChecked = true
    let s0 = CACurrentMediaTime()
    let eye = VrStageView.targetRed(leftEye.snapshot())
    let plain = VrStageView.targetRed(shotPicture(t))
    lensLock.lock(); let on = lensOn; lensLock.unlock()
    var o: [String: Any] = ["eyeRed": Recorder.r2(Float(eye * 100)), "plainRed": Recorder.r2(Float(plain * 100)),
                            "lensOn": on, "way": shotWay, "ms": ((CACurrentMediaTime() - s0) * 1000).rounded()]
    if on && plain > 0.002 && eye < plain * 0.15 {
      techError = "eyes show no 3D things"
      o["turnedOff"] = true
      applyLens()
      game.say("眼鏡畫面看不到雞排怪，這局先關掉鏡片修正", secs: 4)
    }
    recorder?.event("targetCheck", o)
  }

  /// share of a 64 x 32 copy of the picture that has the cutlet monster's golden brown (the name is from the old red target)
  static func targetRed(_ img: UIImage) -> Double {
    guard let cg = img.cgImage else { return 0 }
    let w = 64, h = 32
    var px = [UInt8](repeating: 0, count: w * h * 4)
    px.withUnsafeMutableBytes { buf in
      CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
        .draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var n = 0
    for i in stride(from: 0, to: px.count, by: 4) where CutletArt.isGold(px[i], px[i + 1], px[i + 2]) { n += 1 }
    return Double(n) / Double(w * h)
  }

  /// middle (0...1 across) of the parts of a picture that are not black, from a 64 x 32 copy
  static func litMiddle(_ img: UIImage) -> Float? {
    guard let cg = img.cgImage else { return nil }
    let w = 64, h = 32
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = px.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    var sum = 0.0, n = 0.0
    for y in 0..<h { for x in 0..<w {
      let i = (y * w + x) * 4
      if Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) > 30 { sum += (Double(x) + 0.5) / Double(w); n += 1 }
    } }
    return n > Double(w * h) / 20 ? Float(sum / n) : nil
  }

  /// Just before each eye is drawn: turn its picture by the head turn since the camera took it (when the gyro's
  /// axes have been matched to ARKit's), and pass the lens of the camera and the grid flag to the lens pass.
  func renderer(_ renderer: SCNSceneRenderer, willRenderScene scene: SCNScene, atTime time: TimeInterval) {
    guard let eye = eyeOf(renderer) else { return }
    lensLock.lock()
    let tech = liveTech[eye], predict = predictOn, grid = gridOn
    lensLock.unlock()
    guard let t = tech, let pov = renderer.pointOfView else { return }
    var tn = SIMD2<Float>(0.5, 0.5)
    if let p = pov.camera?.projectionTransform, p.m11 > 0.1, p.m22 > 0.1 { tn = SIMD2<Float>(1 / Float(p.m11), 1 / Float(p.m22)) }
    var r: simd_float3x3?
    if predict {
      let w = pov.simdWorldTransform
      let rot = simd_double3x3(columns: (simd_double3(simd_normalize(simd_make_float3(w.columns.0))),
                                         simd_double3(simd_normalize(simd_make_float3(w.columns.1))),
                                         simd_double3(simd_normalize(simd_make_float3(w.columns.2)))))
      let got = head.turn(pov: rot, show: CACurrentMediaTime() + VrStageView.showAhead)
      r = got?.r
      lensLock.lock()
      if eye == 0 {
        if let g = got {
          warpN += 1; warpDeg += g.deg; warpDegMax = max(warpDegMax, g.deg); warpAge += g.ageMs
        } else {
          warpMiss += 1
        }
      }
      tan = tn
      lensLock.unlock()
    }
    LensFix.turn(t, r, tan: tn, grid: grid)
  }

  /// the head turn numbers of the last second, for the play log
  private func takeWarpStats() -> [String: Any] {
    lensLock.lock()
    defer { warpN = 0; warpMiss = 0; warpDeg = 0; warpDegMax = 0; warpAge = 0; lensLock.unlock() }
    var o: [String: Any] = ["lensOn": lensOn, "predictOn": predictOn]
    guard predictOn else { return o }
    let r = { (v: Double) in (v * 100).rounded() / 100 }
    o["warpUsed"] = warpN
    o["warpMissed"] = warpMiss
    if warpN > 0 {
      o["warpDeg"] = r(warpDeg / Double(warpN))
      o["warpDegMax"] = r(warpDegMax)
      o["pictureAgeMs"] = (warpAge / Double(warpN)).rounded()
    }
    o["tan"] = [r(Double(tan.x)), r(Double(tan.y))]
    for (k, v) in head.report { o[k] = v }
    return o
  }

  // ---------- camera pictures (ARKit's own queue, not the main thread) ----------
  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    hands.process(frame)
    let c = frame.camera.transform
    head.frameSeen(t: frame.timestamp, cam: simd_double3x3(columns: (simd_double3(simd_make_float3(c.columns.0)),
                                                                     simd_double3(simd_make_float3(c.columns.1)),
                                                                     simd_double3(simd_make_float3(c.columns.2)))))
    // ARSCNView normally draws the camera picture as the scene background, which the right eye shares.
    // If it does not on this phone, the picture behind the right eye is converted here, one at a time;
    // a new one is skipped while the last is busy. Whether it is needed is decided on the main thread.
    bgLock.lock()
    let want = wantRightBg && !rightBgBusy
    if want { rightBgBusy = true }
    let flip = flipRightBg
    bgLock.unlock()
    guard want else { return }
    let buffer = frame.capturedImage
    let ctx = ciContext
    bgQueue.async { [weak self] in
      var img = CIImage(cvPixelBuffer: buffer).transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
      if flip { img = img.oriented(.down) }
      let cg = ctx.createCGImage(img, from: img.extent)
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.bgLock.lock(); self.rightBgBusy = false; self.bgLock.unlock()
        if let cg = cg, !self.rightBackground.isHidden { self.rightBackground.image = UIImage(cgImage: cg) }
      }
    }
  }

  func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
    let planes = anchors.compactMap { $0 as? ARPlaneAnchor }
    if planes.isEmpty { return }
    let ys = planes.map { ($0.transform.columns.3.y * 100).rounded() / 100 }
    let floors = planes.filter { $0.alignment == .horizontal }.map { $0.transform.columns.3.y }
    let walls = planes.filter { $0.alignment == .vertical }.count
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.recorder?.event("plane", ["count": planes.count, "y": ys, "walls": walls])
      // the lowest flat surface is most likely the floor (a fireball thrown down at it lands there)
      if let low = floors.min(), low < (self.game.floorY ?? .infinity) { self.game.floorY = low }
      self.planeCount += planes.count
    }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if let e = error as? ARError, e.code == .cameraUnauthorized {
        self.emit("沒有相機權限：請到 設定 > VR 魔法對戰 打開相機")
      } else {
        self.emit("空間追蹤出錯：\(error.localizedDescription)")
      }
      self.recorder?.event("error", ["message": error.localizedDescription])
    }
  }

  func sessionWasInterrupted(_ session: ARSession) {
    DispatchQueue.main.async { [weak self] in
      self?.game.say("畫面暫停了", secs: 2)
      self?.recorder?.event("error", ["message": "AR session interrupted"])
    }
  }

  // ---------- hands ----------
  /// Once a play, 3 s in: a hand at arm's length, placed in the world from the camera picture (as the shield and
  /// the laser are), must show in the AR view where the camera picture shows that picture point (as the hand
  /// joints in the recording are drawn). Logged as handMap, in view points; a few points is fine.
  private func checkHandMap(_ f: ARFrame) {
    mapChecked = true
    let cam = CameraGeometry(f)
    var worst: CGFloat = 0
    var o: [String: Any] = [:]
    for (i, p) in [CGPoint(x: 0.3, y: 0.7), CGPoint(x: 0.7, y: 0.3), CGPoint(x: 0.5, y: 0.5)].enumerated() {
      let w = cam.world(p, depth: HandAim.tipDepth)
      let pr = left.projectPoint(SCNVector3(w.x, w.y, w.z))
      let v = viewPoint(p, f)
      let off = hypot(CGFloat(pr.x) - v.x, CGFloat(pr.y) - v.y)
      worst = max(worst, off)
      o["p\(i)"] = [Recorder.r2(Float(v.x)), Recorder.r2(Float(v.y)), Recorder.r2(Float(pr.x)), Recorder.r2(Float(pr.y))]
    }
    o["worstPts"] = Recorder.r2(Float(worst))
    o["view"] = [Recorder.r2(Float(left.bounds.width)), Recorder.r2(Float(left.bounds.height))]
    recorder?.event("handMap", o)
  }

  /// camera picture point (0...1, top left) -> point in the left eye view
  private func viewPoint(_ p: CGPoint, _ frame: ARFrame) -> CGPoint {
    let size = left.bounds.size
    let n = p.applying(frame.displayTransform(for: orientation, viewportSize: size))
    return CGPoint(x: n.x * size.width, y: n.y * size.height)
  }

  /// every hand result that arrived since the last screen refresh, oldest first, into the game
  private var lastSettleLog: CFTimeInterval = 0
  /// ARKit's tracking state, logged when it changes (a jump in the room's map moves the floor and the hands)
  private var lastTracking = ""
  private func noteTracking(_ frame: ARFrame) {
    var s = "normal"
    switch frame.camera.trackingState {
    case .notAvailable: s = "notAvailable"
    case .limited(let why):
      switch why {
      case .initializing: s = "limited:initializing"
      case .relocalizing: s = "limited:relocalizing"
      case .excessiveMotion: s = "limited:excessiveMotion"
      case .insufficientFeatures: s = "limited:insufficientFeatures"
      @unknown default: s = "limited:other"
      }
    case .normal: s = "normal"
    }
    if s != lastTracking {
      lastTracking = s
      recorder?.event("tracking", ["state": s])
    }
  }

  private func takeHands() {
    hands.setTarget(game.aimTarget)
    let results = hands.take()
    if results.isEmpty { return }
    let now = CACurrentMediaTime()
    let camNow = left.session.currentFrame?.camera.transform
    for r in results {
      lat.add(camToHand: (r.doneT - r.frameT) * 1000, handToGame: (now - r.doneT) * 1000)
      var intent = r.intent
      if let cam = camNow {
        let s = HandIntent.settle(r.intent, pictureCam: r.camera, cam: cam, tracked: r.tracked)
        intent = s.intent
        if (s.reanchored || s.aimDropped != nil) && now - lastSettleLog > 0.5 {
          lastSettleLog = now
          var o: [String: Any] = ["moved": Recorder.r2(s.moved), "turned": Recorder.r2(s.turned),
                                  "reanchored": s.reanchored, "pictureTracked": r.tracked]
          if let d = s.aimDropped { o["aimDroppedDeg"] = Recorder.r2(d) }
          recorder?.event("handSettle", o)
        }
      }
      recorder?.note(hands: r.hands, seen: r.seen, intent: intent)
      game.hands(intent, pictureT: r.frameT)
    }
    lastHands = results[results.count - 1].hands
  }

  // ---------- touches ----------
  /// Look for a floor or table spot from the middle of the view and a little below it; take the one nearest
  /// 1.8 m away that is between 1 and 3.5 m, or else the nearest one (moved back to 1 m), or else 2 m ahead.
  private func placeAtCenter(trackedFor: Double = 0) {
    let b = left.bounds
    var hits: [(p: simd_float3, d: Float, kind: String)] = []
    for fy in [0.5, 0.62, 0.74, 0.4] as [CGFloat] {
      let pt = CGPoint(x: b.midX, y: b.height * fy)
      for (allow, kind) in [(ARRaycastQuery.Target.existingPlaneGeometry, "plane"), (.estimatedPlane, "estimated")] {
        if let q = left.raycastQuery(from: pt, allowing: allow, alignment: .horizontal), let hit = left.session.raycast(q).first {
          let p = simd_make_float3(hit.worldTransform.columns.3)
          hits.append((p, simd_length(simd_float2(p.x - game.camPos.x, p.z - game.camPos.z)), kind))
          break
        }
      }
    }
    let good = hits.filter { $0.d >= Game.minTargetDistance && $0.d <= 3.5 }
    var o: [String: Any] = ["trackedSecs": Recorder.r2(Float(trackedFor)), "planes": planeCount, "spotsFound": hits.count]
    if let h = good.min(by: { abs($0.d - 1.8) < abs($1.d - 1.8) }) ?? hits.min(by: { $0.d < $1.d }) {
      game.placeTarget(at: h.p, onSurface: true)
      // a surface closer than 1 m moves the target back, so both are logged
      o["on"] = h.kind; o["surface"] = Recorder.r2(h.d)
    } else if game.floorY == nil && trackedFor < VrStageView.lookDownSecs {
      // no floor or table found yet: ask her to look down instead of hanging it in the air, and try again soon
      game.say("低頭看一下地板或桌面，雞排怪要站在上面", secs: 1.2)
      return
    } else {
      game.placeTargetAhead()
      o["on"] = game.floorY == nil ? "ahead" : "aheadOnFloor"
    }
    o["distance"] = Recorder.r2(game.targetDistance ?? 0)
    recorder?.event("target", o)
    game.say("雞排怪出現了", secs: 1.5)
  }

  /// every refresh until the target is up: is the room tracked well and the head still? then place it
  private func watchForTarget(_ t: CFTimeInterval) {
    guard running, !calibrate, !game.targetPlaced, let frame = left.session.currentFrame else { return }
    if case .normal = frame.camera.trackingState { trackedSince = trackedSince ?? t } else { trackedSince = nil; stillSince = nil }
    let f = -simd_normalize(simd_make_float3(frame.camera.transform.columns.2))
    if let l = lastLook, t > l.t {
      let deg = acos(max(-1, min(1, simd_dot(f, l.f)))) * 180 / .pi
      if deg / Float(t - l.t) < VrStageView.stillDegPerSec { stillSince = stillSince ?? t } else { stillSince = nil }
    }
    lastLook = (t, f)
    guard let tr = trackedSince, let st = stillSince,
          t - tr >= VrStageView.trackedSecs, t - st >= VrStageView.stillSecs,
          planeCount > 0 || t - tr >= VrStageView.noSurfaceSecs, t - lastPlaceTry >= 0.5 else { return }
    lastPlaceTry = t
    placeAtCenter(trackedFor: t - tr)
  }

  @objc private func onHold(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began else { return }
    stereo.toggle()
    recorder?.event("stereo", ["on": stereo])
    game.say(stereo ? "左右眼模式（放進 VR 眼鏡）" : "單一畫面模式（不戴眼鏡測試）", secs: 2)
  }
}
