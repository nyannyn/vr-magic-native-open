import ARKit
import Vision
import QuartzCore
import simd

extension CameraGeometry {
  init(_ frame: ARFrame) {
    self.init(transform: frame.camera.transform, intrinsics: frame.camera.intrinsics, size: frame.camera.imageResolution)
  }
}

/// One hand detection, ready for the game.
struct HandResult {
  /// the player's own hand (at most one); `seen` counts every hand in the picture, others' included
  let hands: [Hand]
  let seen: Int
  let intent: HandIntent
  /// when the camera took the picture, and when detection finished (CACurrentMediaTime clock)
  let frameT: CFTimeInterval
  let doneT: CFTimeInterval
  /// the camera when the picture was taken, and whether ARKit tracked it normally
  let camera: simd_float4x4
  let tracked: Bool
}

/// Runs Apple's hand pose detector on the newest camera picture, off the main thread from start to end:
/// ARKit hands the picture over on its own queue, the detector and the aim run on this queue, and the results
/// wait in a small locked box that the game empties once per screen refresh. Nothing waits for the main thread,
/// so a busy screen does not slow the hands down. If the detector is still busy, a new picture is skipped
/// instead of queued, so there is never a backlog.
final class HandTracker {
  private let queue = DispatchQueue(label: "vrstage.hands", qos: .userInteractive)
  private let lock = NSLock()
  private var busy = false
  private var box: [HandResult] = []
  private var target: simd_float3?
  private let request = HandDetector.makeRequest()
  private var own = OwnHand() // used on the hands queue only
  private var toView: CGAffineTransform = .identity

  /// how camera picture points map into the player's view (set by the main thread when the view knows it)
  func setToView(_ t: CGAffineTransform) {
    lock.lock(); toView = t; lock.unlock()
  }

  /// milliseconds per detection (smoothed) and detections per second (smoothed)
  private(set) var ms: Double = 0
  private(set) var rate: Double = 0
  private var lastDone: CFTimeInterval = 0

  /// where the target stands, for aiming (set by the main thread)
  func setTarget(_ w: simd_float3?) {
    lock.lock(); target = w; lock.unlock()
  }

  /// call with each new camera frame, on any thread
  func process(_ frame: ARFrame) {
    lock.lock()
    if busy { lock.unlock(); return }
    busy = true
    let tc = target
    let tv = toView
    lock.unlock()
    let buffer = frame.capturedImage
    let frameT = frame.timestamp // same clock as CACurrentMediaTime
    let cam = CameraGeometry(frame)
    var tracked = false
    if case .normal = frame.camera.trackingState { tracked = true }
    let w = CGFloat(CVPixelBufferGetWidth(buffer)), h = CGFloat(CVPixelBufferGetHeight(buffer))
    let aspect = h > 0 ? w / h : 4.0 / 3.0
    queue.async { [weak self] in
      guard let self = self else { return }
      let t0 = CACurrentMediaTime()
      // the picture is used as it comes from the sensor (landscape), so the points match ARKit's image coordinates
      let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
      let all = HandDetector.detect(handler, request: self.request, aspect: aspect)
      self.own.toView = tv
      let hands = self.own.pick(all, t: frameT).map { [$0] } ?? []
      var aimTarget: (pic: CGPoint, world: simd_float3, picRadius: CGFloat)?
      if let tc = tc, let pic = cam.picture(tc) {
        let right = simd_normalize(simd_make_float3(cam.transform.columns.0))
        if let edge = cam.picture(tc + right * Game.faceRadius) {
          aimTarget = (pic, tc, hypot((edge.x - pic.x) * aspect, edge.y - pic.y))
        }
      }
      let intent = HandAim.intent(hands, forward: cam.forward, eye: cam.position, target: aimTarget) { p, depth in cam.world(p, depth: depth) }
      let t1 = CACurrentMediaTime()
      let spent = (t1 - t0) * 1000
      self.lock.lock()
      self.ms = self.ms == 0 ? spent : self.ms * 0.8 + spent * 0.2
      if self.lastDone > 0 {
        let r = 1 / max(0.001, t1 - self.lastDone)
        self.rate = self.rate == 0 ? r : self.rate * 0.9 + r * 0.1
      }
      self.lastDone = t1
      self.box.append(HandResult(hands: hands, seen: all.count, intent: intent, frameT: frameT, doneT: t1, camera: cam.transform, tracked: tracked))
      if self.box.count > 8 { self.box.removeFirst(self.box.count - 8) }
      self.busy = false
      self.lock.unlock()
    }
  }

  /// every result since the last call, oldest first (main thread, once per screen refresh)
  func take() -> [HandResult] {
    lock.lock(); defer { lock.unlock() }
    let out = box
    box.removeAll(keepingCapacity: true)
    return out
  }

  /// the smoothed numbers, read together
  func stats() -> (ms: Double, rate: Double) {
    lock.lock(); defer { lock.unlock() }
    return (ms, rate)
  }
}
