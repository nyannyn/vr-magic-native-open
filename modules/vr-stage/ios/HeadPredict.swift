import Foundation
import simd

/// The camera picture is already a few hundredths of a second old when it reaches the screen, so turning the head
/// makes the whole view lag behind and swim. The gyro (CoreMotion, about 100 to 200 times a second) knows how far
/// the head has turned since the picture was taken; the lens pass turns the picture by that much, plus a little
/// further for the time until the screen shows it.
///
/// The gyro measures in the phone's own axes and ARKit's camera uses other axes. Instead of trusting one
/// convention, every camera picture compares ARKit's own turn between two pictures with what the gyro says for
/// the same two moments, under each of 8 possible axis layouts; only the one that matches is used. If none
/// matches, nothing is turned.
/// All calls are safe from any thread.
final class HeadPredict {
  private struct Sample { var t: Double; var q: simd_quatd }
  private struct Frame { var t: Double; var cam: simd_double3x3 }

  private let lock = NSLock()
  private var samples: [Sample] = []
  private var frames: [Frame] = []
  private var err = [Double](repeating: 0, count: 8)
  private var moved = 0.0
  private var checks = 0
  private var chosen: Int?

  /// how many pictures moved enough to be compared, which layout matched, and its error against ARKit's turn
  var report: [String: Any] {
    lock.lock(); defer { lock.unlock() }
    var o: [String: Any] = ["warpChecks": checks]
    if let c = chosen {
      o["warpMode"] = c
      o["warpMatch"] = moved > 0 ? (err[c] / moved * 1000).rounded() / 1000 : 0
    }
    return o
  }

  var ready: Bool { lock.lock(); defer { lock.unlock() }; return chosen != nil }

  // phone axes (x right in portrait, y to the top, z out of the screen) -> ARKit camera axes
  // (x along the long side toward the home end, y up in landscape, z toward the viewer)
  private static let base = simd_double3x3(rows: [simd_double3(0, -1, 0), simd_double3(1, 0, 0), simd_double3(0, 0, 1)])

  private static func layout(_ i: Int) -> simd_double3x3 {
    let k = Double(i / 2) * Double.pi / 2
    let rz = simd_double3x3(rows: [simd_double3(cos(k), -sin(k), 0), simd_double3(sin(k), cos(k), 0), simd_double3(0, 0, 1)])
    return rz * base
  }

  /// turn from the later attitude to the earlier one, in the phone's axes, under each way of reading a quaternion
  private static func between(_ a: simd_quatd, _ b: simd_quatd, _ i: Int) -> simd_double3x3 {
    let ra = simd_double3x3(a), rb = simd_double3x3(b)
    return i % 2 == 0 ? ra.transpose * rb : ra * rb.transpose
  }

  static func angle(_ r: simd_double3x3) -> Double {
    let c = (r[0][0] + r[1][1] + r[2][2] - 1) / 2
    return acos(max(-1, min(1, c)))
  }

  /// one gyro reading: time (seconds since the phone started, same clock as ARKit) and attitude
  func add(t: Double, q: simd_quatd) {
    lock.lock(); defer { lock.unlock() }
    if let last = samples.last, t <= last.t { return }
    samples.append(Sample(t: t, q: simd_normalize(q)))
    if let first = samples.first, t - first.t > 0.6 { samples.removeFirst(min(samples.count - 2, 16)) }
  }

  private func attitudeLocked(_ t: Double) -> simd_quatd? {
    guard let first = samples.first, let last = samples.last, t >= first.t else { return nil }
    if t >= last.t { return predictedLocked(t) }
    var lo = 0, hi = samples.count - 1
    while hi - lo > 1 { let m = (lo + hi) / 2; if samples[m].t <= t { lo = m } else { hi = m } }
    let a = samples[lo], b = samples[hi]
    let u = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
    return simd_slerp(a.q, b.q, u)
  }

  /// the attitude at a moment just after the last reading, going on at the speed of the last 15 ms or more
  private func predictedLocked(_ t: Double) -> simd_quatd? {
    guard let last = samples.last else { return nil }
    let ahead = min(0.05, max(0, t - last.t))
    if ahead == 0 { return last.q }
    var i = samples.count - 2
    while i >= 0 && last.t - samples[i].t < 0.015 { i -= 1 }
    guard i >= 0 else { return last.q }
    let prev = samples[i]
    var d = prev.q.inverse * last.q
    if d.real < 0 { d = simd_quatd(real: -d.real, imag: -d.imag) }
    let a = d.angle
    if a < 1e-7 { return last.q }
    let s = ahead / (last.t - prev.t)
    return simd_normalize(last.q * simd_quatd(angle: a * s, axis: d.axis))
  }

  /// every camera picture (ARKit's queue): its time and the camera's turn in the room
  func frameSeen(t: Double, cam: simd_double3x3) {
    lock.lock(); defer { lock.unlock() }
    if let p = frames.last, t > p.t, t - p.t < 0.1,
       let qa = attitudeLocked(p.t), let qb = attitudeLocked(t), samples.last.map({ $0.t >= t - 0.01 }) == true {
      let ar = p.cam.transpose * cam
      let turned = HeadPredict.angle(ar)
      if turned > 0.004 { // about 0.25°: still pictures say nothing about the axes
        for i in 0..<8 {
          let a = HeadPredict.layout(i)
          let g = a * HeadPredict.between(qa, qb, i) * a.transpose
          err[i] = err[i] * 0.98 + HeadPredict.angle(ar.transpose * g)
        }
        moved = moved * 0.98 + turned
        checks += 1
        let best = (0..<8).min { err[$0] < err[$1] }!
        chosen = checks >= 20 && err[best] < 0.3 * moved ? best : nil
      }
    }
    frames.append(Frame(t: t, cam: cam))
    if frames.count > 10 { frames.removeFirst() }
  }

  /// For the picture being drawn now: pov is the eye camera's turn in the room as SceneKit has it,
  /// show is when the screen will show it. Returns the turn from "as it should look then" to "as drawn",
  /// the size of that turn in degrees, and how old the camera picture is at that moment.
  func turn(pov: simd_double3x3, show: Double) -> (r: simd_float3x3, deg: Double, ageMs: Double)? {
    lock.lock(); defer { lock.unlock() }
    guard let c = chosen, let latest = frames.last else { return nil }
    // SceneKit's eye camera is ARKit's camera turned for the screen (0 or 180° in landscape): find that turn
    let raw = latest.cam.transpose * pov
    let s = simd_double3x3(columns: (raw[0].rounded(.toNearestOrAwayFromZero),
                                     raw[1].rounded(.toNearestOrAwayFromZero),
                                     raw[2].rounded(.toNearestOrAwayFromZero)))
    guard abs(s.determinant - 1) < 0.01 else { return nil }
    // which picture SceneKit is drawing: the one whose camera matches the eye camera
    var best: Frame?, bestA = Double.infinity
    for f in frames {
      let a = HeadPredict.angle((f.cam * s).transpose * pov)
      if a < bestA { bestA = a; best = f }
    }
    guard let f = best, bestA < 0.035, let qf = attitudeLocked(f.t), let qp = attitudeLocked(show) else { return nil }
    let toPov = s.transpose * HeadPredict.layout(c)
    let r = toPov * HeadPredict.between(qf, qp, c) * toPov.transpose
    let deg = HeadPredict.angle(r) * 180 / .pi
    guard deg < 20 else { return nil }
    let m = simd_float3x3(columns: (simd_float3(r[0]), simd_float3(r[1]), simd_float3(r[2])))
    return (m, deg, (show - f.t) * 1000)
  }
}
