import Vision
import CoreGraphics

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

  // Gestures forgive one finger the detector could not read well (half hidden, seen end on),
  // because in play the hand is moving and often turned. A finger counts once, as straight or folded.
  private static let others: [(Joint, Joint)] = [(.middleTip, .middlePIP), (.ringTip, .ringPIP), (.littleTip, .littlePIP)]
  private static let four: [(Joint, Joint)] = [(.indexTip, .indexPIP)] + others

  var isPointing: Bool {
    guard straight(.indexTip, .indexPIP), !straight(.middleTip, .middlePIP) else { return false }
    let foldedOthers = Hand.others.filter { folded($0.0, $0.1) }.count
    let straightOthers = Hand.others.filter { straight($0.0, $0.1) }.count
    return foldedOthers >= 2 && straightOthers == 0
  }

  var isFist: Bool {
    guard folded(.indexTip, .indexPIP), folded(.middleTip, .middlePIP) else { return false }
    return Hand.four.filter { straight($0.0, $0.1) }.isEmpty
      && Hand.others.filter { folded($0.0, $0.1) }.count >= 2
  }

  var isOpenPalm: Bool {
    guard straight(.indexTip, .indexPIP), straight(.middleTip, .middlePIP) else { return false }
    let straightFour = Hand.four.filter { straight($0.0, $0.1) }.count
    let foldedFour = Hand.four.filter { folded($0.0, $0.1) }.count
    return straightFour >= 3 && foldedFour == 0
  }
}

/// Turns one camera picture into hands. Shared by the app and the Mac test so both see the same thing.
enum HandDetector {
  static func makeRequest() -> VNDetectHumanHandPoseRequest {
    let r = VNDetectHumanHandPoseRequest()
    r.maximumHandCount = 1 // the game reads one gesture at a time; looking for two is slower
    return r
  }

  /// `aspect` is width / height of the picture
  static func detect(_ handler: VNImageRequestHandler, request: VNDetectHumanHandPoseRequest, aspect: CGFloat) -> [Hand] {
    var hands: [Hand] = []
    do {
      try handler.perform([request])
      for obs in request.results ?? [] {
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
    return hands
  }

  /// gesture name for logs
  static func label(_ h: Hand) -> String {
    if h.isPointing { return "point" }
    if h.isFist { return "fist" }
    if h.isOpenPalm { return "palm" }
    return "other"
  }
}
