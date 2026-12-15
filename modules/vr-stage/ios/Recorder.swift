import UIKit
import Vision
import simd

/// Spectator feed and play log: a flat picture of what the left eye sees with the hand joints drawn on,
/// plus a line-per-event log (gestures, spells, fps, errors).
/// The picture and log go to the Wi-Fi spectator page (LiveServer) several times a second and to the
/// private GitHub repo (LiveUploader) every few seconds. The log is also saved under Documents/plays/<time>/.
final class Recorder {
  let server = LiveServer()
  let uploader = LiveUploader()
  private(set) var events: [[String: Any]] = []
  private var lastState: CFTimeInterval = 0
  let session: String
  let folder: URL
  private let log: FileHandle?
  private let start = Date()
  private var lastShot: CFTimeInterval = 0
  private var lastGesture = ""
  private let io = DispatchQueue(label: "vrstage.recorder", qos: .utility)
  /// pictures per second for the spectator page
  static let shotEvery: CFTimeInterval = 0.25
  static let shotWidth: CGFloat = 640

  init?() {
    let fm = FileManager.default
    guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
    let plays = docs.appendingPathComponent("plays", isDirectory: true)
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    session = f.string(from: Date())
    folder = plays.appendingPathComponent(session, isDirectory: true)
    do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return nil }
    let logURL = folder.appendingPathComponent("log.jsonl")
    fm.createFile(atPath: logURL.path, contents: nil)
    log = try? FileHandle(forWritingTo: logURL)
    Recorder.keepNewest(5, in: plays)
    server.start()
    let d = UIDevice.current
    write(["type": "start", "device": d.model, "ios": d.systemVersion,
           "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
           "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""])
  }

  private static func keepNewest(_ n: Int, in dir: URL) {
    let fm = FileManager.default
    guard let all = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
    let sorted = all.sorted { $0.lastPathComponent > $1.lastPathComponent }
    for old in sorted.dropFirst(n) { try? fm.removeItem(at: old) }
  }

  private var t: Double { Date().timeIntervalSince(start) }

  func write(_ obj: [String: Any]) {
    var o = obj
    o["t"] = (t * 1000).rounded() / 1000
    guard JSONSerialization.isValidJSONObject(o),
          let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
    let keep = { [weak self] in
      guard let self = self else { return }
      self.events.append(o)
      if self.events.count > 500 { self.events.removeFirst(self.events.count - 500) }
    }
    if Thread.isMainThread { keep() } else { DispatchQueue.main.async(execute: keep) }
    io.async { [log] in
      log?.write(data)
      log?.write("\n".data(using: .utf8)!)
    }
  }

  /// called with every hand result; logs only when the gesture changes
  func note(hands: [Hand], intent: HandIntent) {
    let g = hands.map(HandDetector.label).joined(separator: "+")
    let now = g.isEmpty ? "none" : g
    if now != lastGesture {
      lastGesture = now
      var o: [String: Any] = ["type": "gesture", "hands": now]
      if let a = intent.aim {
        o["aimFrom"] = [a.from.x, a.from.y, a.from.z].map { ($0 * 100).rounded() / 100 }
        o["aimDir"] = [a.dir.x, a.dir.y, a.dir.z].map { ($0 * 100).rounded() / 100 }
      }
      write(o)
    }
  }

  func event(_ name: String, _ extra: [String: Any] = [:]) {
    var o = extra
    o["type"] = name
    write(o)
  }

  /// true when it is time for the next picture
  func wantsShot(_ now: CFTimeInterval) -> Bool {
    if server.watched { return now - lastShot >= Recorder.shotEvery }
    if uploader.enabled { return now - lastShot >= LiveUploader.every }
    return false
  }

  func stop() {
    write(["type": "stop"])
    server.stop()
  }

  /// once a second: fps and the game state into the log
  func maybeState(_ state: [String: Any], stats: String, now: CFTimeInterval) {
    guard now - lastState >= 1 else { return }
    lastState = now
    var o = state
    o["type"] = "state"
    o["stats"] = stats
    o["live"] = uploader.enabled ? uploader.lastStatus : "未設定金鑰"
    write(o)
  }

  /// make the spectator picture with the hand joints drawn on and send it out.
  /// `toView` maps picture points into the snapshot's coordinates.
  func shot(_ image: UIImage, hands: [Hand], toView: (CGPoint) -> CGPoint, state: [String: Any], stats: String, now: CFTimeInterval) {
    lastShot = now
    let k = min(1, Recorder.shotWidth / max(1, image.size.width))
    let size = CGSize(width: (image.size.width * k).rounded(), height: (image.size.height * k).rounded())
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    let marked = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
      image.draw(in: CGRect(origin: .zero, size: size))
      let c = ctx.cgContext
      c.scaleBy(x: k, y: k)
      for h in hands {
        let color: UIColor = h.isPointing ? .systemPink : h.isFist ? .systemOrange : h.isOpenPalm ? .systemBlue : .white
        c.setStrokeColor(color.cgColor)
        c.setFillColor(color.cgColor)
        c.setLineWidth(3 / k)
        for chain in Recorder.bones {
          let pts = chain.compactMap { h.p($0) }.map(toView)
          guard pts.count > 1 else { continue }
          c.move(to: pts[0])
          for p in pts.dropFirst() { c.addLine(to: p) }
          c.strokePath()
        }
        let r = 4 / k
        for p in h.pts.values.map(toView) { c.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        if let w = h.p(.wrist) {
          let p = toView(w)
          (HandDetector.label(h) as NSString).draw(at: CGPoint(x: p.x + 8 / k, y: p.y + 8 / k), withAttributes: [
            .font: UIFont.boldSystemFont(ofSize: 22 / k), .foregroundColor: color])
        }
      }
      c.scaleBy(x: 1 / k, y: 1 / k)
      (stats as NSString).draw(at: CGPoint(x: 8, y: size.height - 26), withAttributes: [
        .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: UIColor.yellow])
    }
    let jpeg = marked.jpegData(compressionQuality: 0.55)
    let log = (try? JSONSerialization.data(withJSONObject: Array(events.suffix(300)))) ?? Data("[]".utf8)
    server.update(frame: jpeg, log: log)
    var st = state
    st["stats"] = stats
    st["hands"] = hands.map(HandDetector.label)
    uploader.maybeSend(frame: jpeg, log: events, state: st, session: session, now: now)
  }

  static let bones: [[Hand.Joint]] = [
    [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
    [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
    [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
    [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
    [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip],
  ]
}
