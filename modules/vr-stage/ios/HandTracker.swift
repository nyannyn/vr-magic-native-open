import ARKit
import Vision
import QuartzCore

/// One hand as Apple Vision sees it in the camera picture.
/// Points are normalised in the captured image as ARKit delivers it (landscape, origin top left).
struct Hand {
  typealias Joint = VNHumanHandPoseObservation.JointName
  var pts: [Joint: CGPoint]
  /// width / height of the camera picture, to measure distances without stretching
  var aspect: CGFloat

  func p(_ j: Joint) -> CGPoint? { pts[j] }

  /// distance in picture units where x and y count the same
  func dist(_ a: Joint, _ b: Joint) -> CGFloat? {
    guard let pa = pts[a], let pb = pts[b] else { return nil }
    return hypot((pa.x - pb.x) * aspect, pa.y - pb.y)
  }

  /// tip clearly further from the wrist than the middle joint: the finger is straight
  func straight(_ tip: Joint, _ pip: Joint) -> Bool {
    guard let t = dist(.wrist, tip), let m = dist(.wrist, pip) else { return false }
    return t > m * 1.12
  }

  /// tip back near the palm: the finger is folded
  func folded(_ tip: Joint, _ pip: Joint) -> Bool {
    guard let t = dist(.wrist, tip), let m = dist(.wrist, pip) else { return false }
    return t < m * 1.05
  }

  var isPointing: Bool {
    straight(.indexTip, .indexPIP) && folded(.middleTip, .middlePIP)
      && folded(.ringTip, .ringPIP) && folded(.littleTip, .littlePIP)
  }

  var isFist: Bool {
    folded(.indexTip, .indexPIP) && folded(.middleTip, .middlePIP)
      && folded(.ringTip, .ringPIP) && folded(.littleTip, .littlePIP)
  }

  var isOpenPalm: Bool {
    straight(.indexTip, .indexPIP) && straight(.middleTip, .middlePIP)
      && straight(.ringTip, .ringPIP) && straight(.littleTip, .littlePIP)
  }
}

/// Runs Apple's hand pose detector off the main thread on the newest camera picture.
/// If the detector is still busy, the new picture is skipped instead of queued, so there is never a backlog.
final class HandTracker {
  private let queue = DispatchQueue(label: "vrstage.hands", qos: .userInteractive)
  private var busy = false
  private let request: VNDetectHumanHandPoseRequest = {
    let r = VNDetectHumanHandPoseRequest()
    r.maximumHandCount = 2
    return r
  }()

  var onHands: (([Hand]) -> Void)?
  /// milliseconds per detection (smoothed) and detections per second
  private(set) var ms: Double = 0
  private(set) var rate: Double = 0
  private var lastDone: CFTimeInterval = 0

  /// call on the main thread with each new camera frame
  func process(_ frame: ARFrame) {
    if busy { return }
    busy = true
    let buffer = frame.capturedImage
    let w = CGFloat(CVPixelBufferGetWidth(buffer)), h = CGFloat(CVPixelBufferGetHeight(buffer))
    let aspect = h > 0 ? w / h : 4.0 / 3.0
    queue.async { [weak self] in
      guard let self = self else { return }
      let t0 = CACurrentMediaTime()
      var hands: [Hand] = []
      // the picture is used as it comes from the sensor (landscape), so the points match ARKit's image coordinates
      let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
      do {
        try handler.perform([self.request])
        for obs in self.request.results ?? [] {
          guard let all = try? obs.recognizedPoints(.all) else { continue }
          var pts: [Hand.Joint: CGPoint] = [:]
          for (name, point) in all where point.confidence > 0.3 {
            pts[name] = CGPoint(x: point.location.x, y: 1 - point.location.y) // Vision counts y from the bottom
          }
          if pts.count >= 12 { hands.append(Hand(pts: pts, aspect: aspect)) }
        }
      } catch {
        // a failed picture is simply skipped
      }
      let t1 = CACurrentMediaTime()
      let spent = (t1 - t0) * 1000
      DispatchQueue.main.async {
        self.ms = self.ms == 0 ? spent : self.ms * 0.8 + spent * 0.2
        if self.lastDone > 0 {
          let r = 1 / max(0.001, t1 - self.lastDone)
          self.rate = self.rate == 0 ? r : self.rate * 0.9 + r * 0.1
        }
        self.lastDone = t1
        self.busy = false
        self.onHands?(hands)
      }
    }
  }
}
