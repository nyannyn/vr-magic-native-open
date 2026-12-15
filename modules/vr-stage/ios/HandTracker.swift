import ARKit
import Vision
import QuartzCore

/// Runs Apple's hand pose detector off the main thread on the newest camera picture.
/// If the detector is still busy, the new picture is skipped instead of queued, so there is never a backlog.
final class HandTracker {
  private let queue = DispatchQueue(label: "vrstage.hands", qos: .userInteractive)
  private var busy = false
  private let request = HandDetector.makeRequest()

  /// hands found, with when the camera took the picture and when detection finished (CACurrentMediaTime clock)
  var onHands: (([Hand], _ frameT: CFTimeInterval, _ doneT: CFTimeInterval) -> Void)?
  /// milliseconds per detection (smoothed) and detections per second
  private(set) var ms: Double = 0
  private(set) var rate: Double = 0
  private var lastDone: CFTimeInterval = 0

  /// call on the main thread with each new camera frame
  func process(_ frame: ARFrame) {
    if busy { return }
    busy = true
    let buffer = frame.capturedImage
    let frameT = frame.timestamp // same clock as CACurrentMediaTime
    let w = CGFloat(CVPixelBufferGetWidth(buffer)), h = CGFloat(CVPixelBufferGetHeight(buffer))
    let aspect = h > 0 ? w / h : 4.0 / 3.0
    queue.async { [weak self] in
      guard let self = self else { return }
      let t0 = CACurrentMediaTime()
      // the picture is used as it comes from the sensor (landscape), so the points match ARKit's image coordinates
      let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
      let hands = HandDetector.detect(handler, request: self.request, aspect: aspect)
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
        self.onHands?(hands, frameT, t1)
      }
    }
  }
}
