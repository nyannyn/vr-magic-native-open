import UIKit
import Photos

/// One picture kept from a play: when something happened (a spell, a gesture change, an error).
struct KeyShot {
  let t: Double
  let caption: String
  let jpeg: Data
}

/// What is left after a play: picture sheets of the key moments, a readable log, and saving to Photos.
enum PlayPack {
  static let columns = 4
  static let perSheet = 16
  static let maxKeys = 48
  static let cell = CGSize(width: 360, height: 0) // height follows the pictures

  /// pick at most `maxKeys`, spread over the whole play
  static func pick(_ all: [KeyShot]) -> [KeyShot] {
    guard all.count > maxKeys else { return all }
    let step = Double(all.count - 1) / Double(maxKeys - 1)
    return (0..<maxKeys).map { all[Int((Double($0) * step).rounded())] }
  }

  /// sheets of pictures with the time and what happened under each
  static func sheets(_ keys: [KeyShot], title: String) -> [UIImage] {
    let pics = keys.compactMap { k -> (KeyShot, UIImage)? in
      guard let img = UIImage(data: k.jpeg) else { return nil }
      return (k, img)
    }
    guard let first = pics.first?.1 else { return [] }
    let cw = cell.width
    let ch = (cw * first.size.height / max(1, first.size.width)).rounded()
    let capH: CGFloat = 30, gap: CGFloat = 6, head: CGFloat = 44
    var out: [UIImage] = []
    var start = 0
    while start < pics.count {
      let part = Array(pics[start..<min(pics.count, start + perSheet)])
      let rows = (part.count + columns - 1) / columns
      let size = CGSize(width: CGFloat(columns) * (cw + gap) + gap,
                        height: head + CGFloat(rows) * (ch + capH + gap) + gap)
      let fmt = UIGraphicsImageRendererFormat()
      fmt.scale = 1
      let page = out.count + 1, pages = (pics.count + perSheet - 1) / perSheet
      let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
        UIColor(white: 0.07, alpha: 1).setFill()
        ctx.fill(CGRect(origin: .zero, size: size))
        ("\(title)  第 \(page)/\(pages) 張" as NSString).draw(at: CGPoint(x: gap + 4, y: 10), withAttributes: [
          .font: UIFont.boldSystemFont(ofSize: 22), .foregroundColor: UIColor.white])
        for (i, (k, pic)) in part.enumerated() {
          let x = gap + CGFloat(i % columns) * (cw + gap)
          let y = head + CGFloat(i / columns) * (ch + capH + gap)
          pic.draw(in: CGRect(x: x, y: y, width: cw, height: ch))
          let cap = String(format: "%6.1f 秒  ", k.t) + k.caption
          var color: UIColor = .systemYellow
          if k.caption.hasPrefix("施放") || k.caption.hasPrefix("命中") { color = .systemGreen }
          if k.caption.hasPrefix("認不出") || k.caption.hasPrefix("錯誤") { color = .systemRed }
          let font = UIFont.monospacedSystemFont(ofSize: 17, weight: .semibold)
          (cap as NSString).draw(in: CGRect(x: x + 2, y: y + ch + 4, width: cw - 4, height: capH - 4),
                                 withAttributes: [.font: font, .foregroundColor: color])
        }
      }
      out.append(img)
      start += perSheet
    }
    return out
  }

  /// the log as plain lines: "  12.3s gesture hands=point aimDir=[..]"
  static func text(fromJSONL data: Data) -> String {
    var lines: [String] = []
    for raw in data.split(separator: UInt8(ascii: "\n")) {
      guard let o = (try? JSONSerialization.jsonObject(with: Data(raw))) as? [String: Any] else { continue }
      let t = (o["t"] as? Double) ?? 0
      let type = (o["type"] as? String) ?? "?"
      let rest = o.keys.filter { $0 != "t" && $0 != "type" }.sorted().map { k -> String in
        "\(k)=\(compact(o[k] as Any))"
      }
      lines.append(String(format: "%7.2fs ", t) + type + (rest.isEmpty ? "" : " " + rest.joined(separator: " ")))
    }
    return lines.joined(separator: "\n") + "\n"
  }

  private static func compact(_ v: Any) -> String {
    if let s = v as? String { return s.contains(" ") ? "\"\(s)\"" : s }
    if JSONSerialization.isValidJSONObject(v),
       let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]),
       let s = String(data: d, encoding: .utf8) { return s }
    return "\(v)"
  }

  /// save the video and the sheets to Photos; `done` gets a short Chinese result
  static func saveToPhotos(video: URL?, images: [URL], done: @escaping (String) -> Void) {
    let go = {
      PHPhotoLibrary.shared().performChanges({
        if let v = video { PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: v) }
        for u in images { PHAssetCreationRequest.creationRequestForAssetFromImage(atFileURL: u) }
      }) { ok, err in
        done(ok ? "已存到照片" : "存到照片失敗：\(err?.localizedDescription ?? "")")
      }
    }
    if #available(iOS 14, *) {
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
        if s == .authorized || s == .limited { go() } else { done("沒有照片權限：請到 設定 > VR 魔法對戰 > 照片 打開「僅加入照片」") }
      }
    } else {
      PHPhotoLibrary.requestAuthorization { s in
        if s == .authorized { go() } else { done("沒有照片權限") }
      }
    }
  }
}
