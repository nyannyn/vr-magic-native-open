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

  /// folded, or (seen side on, where the tip does not come back toward the wrist in the picture) the tip pulled
  /// in close to its own knuckle
  func curled(_ tip: Joint, _ pip: Joint, _ mcp: Joint) -> Bool {
    if folded(tip, pip) { return true }
    guard let palm = dist(.wrist, .middleMCP), let d = dist(tip, mcp) else { return false }
    return d < palm * 0.55
  }
  private static let fourWithKnuckle: [(Joint, Joint, Joint)] = [(.indexTip, .indexPIP, .indexMCP), (.middleTip, .middlePIP, .middleMCP),
                                                                 (.ringTip, .ringPIP, .ringMCP), (.littleTip, .littlePIP, .littleMCP)]

  /// 3 of the 4 fingers curled and none straight (after (34) 12-21: fists seen side on often read as nothing)
  var isFist: Bool {
    if Hand.four.contains(where: { straight($0.0, $0.1) }) { return false }
    return Hand.fourWithKnuckle.filter { curled($0.0, $0.1, $0.2) }.count >= 3
  }

  var isOpenPalm: Bool {
    guard straight(.indexTip, .indexPIP), straight(.middleTip, .middlePIP) else { return false }
    // 3 of 4 straight is enough: the 4th is often misread in a moving, turned hand (the shield kept dropping)
    return Hand.four.filter { straight($0.0, $0.1) }.count >= 3
  }
}

/// Turns one camera picture into hands. Shared by the app and the Mac test so both see the same thing.
enum HandDetector {
  static func makeRequest() -> VNDetectHumanHandPoseRequest {
    let r = VNDetectHumanHandPoseRequest()
    // up to 3, so that someone else's hand in the picture cannot hide the player's; `OwnHand` then picks hers
    r.maximumHandCount = 3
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

/// Picks the player's own hand among the hands in one picture, and keeps to it.
/// Her own hand is big (at arm's length), low in her view, with the fingers above the wrist (the arm comes in
/// from below). Someone else's hand across a counter is smaller, often higher, and its fingers point at her.
/// Once a hand is picked, the hand near the same spot in the next pictures counts more, and while it was seen
/// in the last `keepSecs` another hand elsewhere has to look clearly more like hers to take over.
struct OwnHand {
  /// picture point (0...1, top left) -> point in the player's view (0...1, top left); identity for an upright picture
  var toView: CGAffineTransform = .identity
  private var last: (at: CGPoint, score: CGFloat, t: Double)?
  /// smaller than this (picture heights, across all its points) and a hand is someone further away
  static let minSize: CGFloat = 0.07
  static let keepSecs = 0.6, keepNear: CGFloat = 0.18, keepBonus: CGFloat = 1.6, takeOver: CGFloat = 1.25

  /// across the whole hand, in picture heights
  static func size(_ h: Hand) -> CGFloat {
    let xs = h.pts.values.map { $0.x * h.aspect }, ys = h.pts.values.map { $0.y }
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return 0 }
    return hypot(x1 - x0, y1 - y0)
  }

  static func middle(_ h: Hand) -> CGPoint {
    let xs = h.pts.values.map { $0.x }, ys = h.pts.values.map { $0.y }
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .zero }
    return CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2)
  }

  /// how much this hand looks like the player's own, before keeping to the last one
  func looksOwn(_ h: Hand) -> CGFloat {
    let s = OwnHand.size(h)
    let v = OwnHand.middle(h).applying(toView)
    var score = s * (0.7 + 0.3 * min(1, max(0, v.y))) // lower in her view
    if let w = h.p(.wrist), let m = h.p(.middleMCP) {
      let wv = w.applying(toView), mv = m.applying(toView)
      let dx = mv.x - wv.x, dy = mv.y - wv.y
      let l = hypot(dx, dy)
      if l > 0.001 { score *= 0.6 + 0.4 * (1 - dy / l) / 2 } // fingers up from the wrist
    }
    return score
  }

  mutating func pick(_ hands: [Hand], t: Double) -> Hand? {
    let recent = last.flatMap { t - $0.t <= OwnHand.keepSecs ? $0 : nil }
    var best: (h: Hand, score: CGFloat, at: CGPoint)?
    for h in hands where OwnHand.size(h) >= OwnHand.minSize {
      let at = OwnHand.middle(h)
      var score = looksOwn(h)
      if let r = recent {
        if hypot((at.x - r.at.x) * h.aspect, at.y - r.at.y) < OwnHand.keepNear {
          score *= OwnHand.keepBonus
        } else if score < r.score * OwnHand.takeOver {
          continue // her hand just went out of sight for a moment: do not jump to another one
        }
      }
      if best == nil || score > best!.score { best = (h, score, at) }
    }
    guard let b = best else { return nil }
    last = (b.at, looksOwn(b.h), t)
    return b.h
  }
}
