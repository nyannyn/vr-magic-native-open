import UIKit
import Vision
import simd

/// Records each play: a flat video of what the left eye sees with the hand joints drawn on,
/// a line-per-event log (gestures, spells, fps, errors) and pictures of the key moments.
/// While playing, the same pictures and log go to the Wi-Fi spectator page (LiveServer).
/// At the end the video and picture sheets go to Photos, and everything stays in Documents/plays/<time>/.
final class Recorder {
  let server = LiveServer()
  private(set) var events: [[String: Any]] = []
  private var lastState: CFTimeInterval = 0
  let session: String
  let folder: URL
  private let logURL: URL
  private let log: FileHandle?
  private let start = Date()
  private var lastShot: CFTimeInterval = 0
  private var lastGesture = ""
  private var lastGestureKey: Double = -10
  private var unreadSince: Double?
  private var unreadMarked = false
  private var pendingKey: [String] = []
  private var keys: [KeyShot] = []
  private let video: PlayVideo
  private let io = DispatchQueue(label: "vrstage.recorder", qos: .userInitiated)
  private var stopped = false
  /// pictures per second for the video and the spectator page
  static let shotEvery: CFTimeInterval = 1.0 / 8
  static let shotWidth: CGFloat = 640
  static let keyWidth: CGFloat = 360

  /// how the last play was saved, for the screen after a play (any thread)
  static var last: [String: Any] {
    get { lastLock.lock(); defer { lastLock.unlock() }; return _last }
    set { lastLock.lock(); _last = newValue; lastLock.unlock() }
  }
  private static var _last: [String: Any] = [:]
  private static let lastLock = NSLock()

  init?() {
    let fm = FileManager.default
    guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
    let plays = docs.appendingPathComponent("plays", isDirectory: true)
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd-HHmmss"
    session = f.string(from: Date())
    folder = plays.appendingPathComponent(session, isDirectory: true)
    do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return nil }
    logURL = folder.appendingPathComponent("log.jsonl")
    fm.createFile(atPath: logURL.path, contents: nil)
    log = try? FileHandle(forWritingTo: logURL)
    video = PlayVideo(url: folder.appendingPathComponent("play.mp4"))
    Recorder.keepNewest(5, in: plays)
    server.start()
    Recorder.last = ["state": "playing", "session": session]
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
    if stopped { return }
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

  /// the next picture is kept as a key moment with this caption
  private func markKey(_ caption: String) {
    if !pendingKey.contains(caption) { pendingKey.append(caption) }
  }

  /// called with every hand result; logs only when the gesture changes
  func note(hands: [Hand], seen: Int = 1, intent: HandIntent) {
    let g = hands.map(HandDetector.label).joined(separator: "+")
    // other people's hands in the picture are left out of the game; the log says how many there were
    let others = seen - hands.count
    let now = (g.isEmpty ? "none" : g) + (others > 0 ? " (+\(others) 別人)" : "")
    if now != lastGesture {
      lastGesture = now
      var o: [String: Any] = ["type": "gesture", "hands": now]
      if let a = intent.aim {
        o["aimFrom"] = [a.from.x, a.from.y, a.from.z].map { (Double($0) * 100).rounded() / 100 }
        o["aimDir"] = [a.dir.x, a.dir.y, a.dir.z].map { (Double($0) * 100).rounded() / 100 }
        o["lockedOn"] = intent.lockedOn
      }
      write(o)
      let unread = !hands.isEmpty && hands.allSatisfy { HandDetector.label($0) == "other" }
      if !unread && !g.isEmpty && t - lastGestureKey >= 0.5 {
        lastGestureKey = t
        markKey("手勢 \(now)")
      }
    }
    // a hand that stays unread for half a second is worth a picture; a passing in-between shape is not
    let unreadNow = !hands.isEmpty && hands.allSatisfy { HandDetector.label($0) == "other" }
    if unreadNow {
      if unreadSince == nil { unreadSince = t; unreadMarked = false }
      if let s = unreadSince, t - s >= 0.5, !unreadMarked {
        unreadMarked = true
        markKey("認不出手勢")
      }
    } else {
      unreadSince = nil
    }
  }

  /// a spell went off or the target was hit
  func cast(_ what: String, ms: Double? = nil, way: String? = nil) {
    var o: [String: Any] = ["type": "cast", "spell": what]
    if let way = way, !way.isEmpty { o["way"] = way } // fireball: "open" (fist opened) or "throw"
    if let ms = ms { o["castMs"] = ms } // camera saw the gesture first -> spell decided
    write(o)
    markKey(what == "hit" ? "命中" : "施放 \(what)")
  }

  func event(_ name: String, _ extra: [String: Any] = [:]) {
    var o = extra
    o["type"] = name
    write(o)
    if name == "error" { markKey("錯誤") }
  }

  /// pictures handed to the background queue and not done yet (main thread only).
  /// When the background falls behind, pictures are skipped instead of piling up in memory.
  private(set) var inFlight = 0
  /// pictures skipped because the background was still busy
  private(set) var skipped = 0

  /// true when it is time for the next picture
  func wantsShot(_ now: CFTimeInterval) -> Bool {
    if stopped { return false }
    let due = now - lastShot >= Recorder.shotEvery || (!pendingKey.isEmpty && now - lastShot >= 0.05)
    if !due { return false }
    if inFlight >= (pendingKey.isEmpty ? 2 : 4) { skipped += 1; lastShot = now; return false }
    return true
  }

  static func r2(_ v: Float) -> Double { (Double(v) * 100).rounded() / 100 }

  /// true once a second, when the game state is due in the log
  func stateDue(_ now: CFTimeInterval) -> Bool { now - lastState >= 1 }

  /// once a second: fps and the game state into the log
  func writeState(_ state: [String: Any], stats: String, now: CFTimeInterval) {
    lastState = now
    var o = state
    o["type"] = "state"
    o["stats"] = stats
    write(o)
  }

  /// one hand, already moved into the picture's coordinates
  private struct Drawn {
    let color: UIColor
    let label: String
    let chains: [[CGPoint]]
    let points: [CGPoint]
    let wrist: CGPoint?
  }

  /// take the picture of this moment: hand joints drawn on, then into the video, the spectator page
  /// and, when something happened, the key moments. `toView` maps camera points into the picture.
  /// `viewSize` is the size of the view `toView` maps into; the picture may be a different size (pixels vs points).
  func shot(_ image: UIImage, viewSize: CGSize, hands: [Hand], toView: (CGPoint) -> CGPoint, stats: String, now: CFTimeInterval) {
    lastShot = now
    let sx = image.size.width / max(1, viewSize.width), sy = image.size.height / max(1, viewSize.height)
    func toPic(_ p: CGPoint) -> CGPoint {
      let v = toView(p)
      return CGPoint(x: v.x * sx, y: v.y * sy)
    }
    let drawn = hands.map { h -> Drawn in
      let color: UIColor = h.isPointing ? .systemPink : h.isFist ? .systemOrange : h.isOpenPalm ? .systemBlue : .white
      return Drawn(color: color, label: HandDetector.label(h),
                   chains: Recorder.bones.map { $0.compactMap { h.p($0) }.map(toPic) },
                   points: h.pts.values.map(toPic), wrist: h.p(.wrist).map(toPic))
    }
    let caption = pendingKey.joined(separator: "、")
    pendingKey.removeAll()
    let when = t
    let watched = server.watched
    let logData = watched ? ((try? JSONSerialization.data(withJSONObject: Array(events.suffix(300)))) ?? Data("[]".utf8)) : nil
    inFlight += 1
    io.async { [weak self] in
      guard let self = self else { return }
      defer { DispatchQueue.main.async { self.inFlight -= 1 } }
      let marked = Recorder.mark(image, drawn, stats: stats)
      if let cg = marked.cgImage { self.video.append(cg, at: now, width: Recorder.shotWidth) }
      if watched { self.server.update(frame: marked.jpegData(compressionQuality: 0.55), log: logData ?? Data("[]".utf8)) }
      if !caption.isEmpty, let small = Recorder.shrink(marked, width: Recorder.keyWidth).jpegData(compressionQuality: 0.7) {
        self.keys.append(KeyShot(t: when, caption: caption, jpeg: small))
        if self.keys.count > 400 { self.keys.removeFirst() }
      }
    }
  }

  private static func mark(_ image: UIImage, _ hands: [Drawn], stats: String) -> UIImage {
    let k = min(1, shotWidth / max(1, image.size.width))
    let size = CGSize(width: (image.size.width * k).rounded(), height: (image.size.height * k).rounded())
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
      image.draw(in: CGRect(origin: .zero, size: size))
      let c = ctx.cgContext
      c.scaleBy(x: k, y: k)
      for h in hands {
        c.setStrokeColor(h.color.cgColor)
        c.setFillColor(h.color.cgColor)
        c.setLineWidth(3 / k)
        for pts in h.chains where pts.count > 1 {
          c.move(to: pts[0])
          for p in pts.dropFirst() { c.addLine(to: p) }
          c.strokePath()
        }
        let r = 4 / k
        for p in h.points { c.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        if let p = h.wrist {
          (h.label as NSString).draw(at: CGPoint(x: p.x + 8 / k, y: p.y + 8 / k), withAttributes: [
            .font: UIFont.boldSystemFont(ofSize: 22 / k), .foregroundColor: h.color])
        }
      }
      c.scaleBy(x: 1 / k, y: 1 / k)
      let lines = CGFloat(stats.components(separatedBy: "\n").count)
      (stats as NSString).draw(at: CGPoint(x: 8, y: size.height - 8 - 18 * lines), withAttributes: [
        .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: UIColor.yellow])
    }
  }

  private static func shrink(_ image: UIImage, width: CGFloat) -> UIImage {
    let k = min(1, width / max(1, image.size.width))
    let size = CGSize(width: (image.size.width * k).rounded(), height: (image.size.height * k).rounded())
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
  }

  /// end of the play: close the video, make the key moment sheets and the readable log, save to Photos
  func stop() {
    if stopped { return }
    write(["type": "stop", "seconds": (t * 10).rounded() / 10])
    stopped = true
    server.stop()
    let seconds = t
    Recorder.last = ["state": "saving", "session": session]
    let app = UIApplication.shared
    var bg = UIBackgroundTaskIdentifier.invalid
    bg = app.beginBackgroundTask(withName: "save play") { app.endBackgroundTask(bg) }
    let folder = self.folder, session = self.session
    io.async { [self] in
      try? log?.synchronize()
      try? log?.close()
      video.finish { [self] hasVideo in
        io.async { [self] in
          let picked = PlayPack.pick(keys)
          let sheets = PlayPack.sheets(picked, title: "VR 魔法對戰 \(session)")
          var sheetURLs: [URL] = []
          for (i, s) in sheets.enumerated() {
            let u = folder.appendingPathComponent("moments-\(i + 1).jpg")
            if let d = s.jpegData(compressionQuality: 0.8), (try? d.write(to: u)) != nil { sheetURLs.append(u) }
          }
          let textURL = folder.appendingPathComponent("log-\(session).txt")
          if let d = try? Data(contentsOf: logURL) {
            try? PlayPack.text(fromJSONL: d).data(using: .utf8)?.write(to: textURL)
          }
          let videoURL = hasVideo ? video.url : nil
          var info: [String: Any] = [
            "state": "done", "session": session, "seconds": Int(seconds.rounded()),
            "frames": video.frames, "moments": picked.count, "sheets": sheetURLs.count,
            "folder": folder.path, "video": hasVideo ? "有" : "沒有（\(video.failed ?? "沒拍到畫面")）",
          ]
          PlayPack.saveToPhotos(video: videoURL, images: sheetURLs) { result in
            info["photos"] = result
            DispatchQueue.main.async {
              Recorder.last = info
              app.endBackgroundTask(bg)
            }
          }
        }
      }
    }
  }

  /// files to hand over through the share sheet: the key moment sheets and the readable log
  static func packFiles(_ folder: URL) -> [URL] {
    let fm = FileManager.default
    let all = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return all.filter { $0.lastPathComponent.hasPrefix("moments-") || $0.pathExtension == "txt" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  static let bones: [[Hand.Joint]] = [
    [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
    [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
    [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
    [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
    [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip],
  ]
}
