import Foundation
import Security

/// Sends the newest picture and log to the private GitHub repo nyannyn/vr-magic-live every few seconds,
/// as one file live/latest.json, so the developer can watch a play from anywhere.
/// Off until a token is saved on this phone (Keychain). The token can only write that one repo.
final class LiveUploader {
  static let repo = "nyannyn/vr-magic-live"
  static let path = "live/latest.json"
  static let every: TimeInterval = 3

  private var sha: String?
  private var busy = false
  private var lastSent: TimeInterval = 0
  private var seq = 0
  private(set) var lastStatus = "未設定"
  private(set) var okCount = 0

  var enabled: Bool { LiveUploader.token() != nil }

  /// try to send; returns at once, the upload runs in the background
  func maybeSend(frame: Data?, log: [[String: Any]], state: [String: Any], session: String, now: TimeInterval) {
    guard let token = LiveUploader.token(), !busy, now - lastSent >= LiveUploader.every else { return }
    busy = true
    lastSent = now
    seq += 1
    var body: [String: Any] = ["seq": seq, "session": session, "sentAt": ISO8601DateFormatter().string(from: Date()),
                               "state": state, "log": Array(log.suffix(150))]
    if let f = frame { body["frame"] = f.base64EncodedString() }
    guard JSONSerialization.isValidJSONObject(body),
          let file = try? JSONSerialization.data(withJSONObject: body) else { busy = false; return }
    if sha == nil {
      fetchSha(token) { [weak self] in self?.put(token, file) }
    } else {
      put(token, file)
    }
  }

  private func request(_ token: String, _ method: String) -> URLRequest {
    var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(LiveUploader.repo)/contents/\(LiveUploader.path)")!)
    r.httpMethod = method
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    r.timeoutInterval = 10
    return r
  }

  private func fetchSha(_ token: String, then: @escaping () -> Void) {
    URLSession.shared.dataTask(with: request(token, "GET")) { [weak self] data, resp, _ in
      if let d = data, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { self?.sha = o["sha"] as? String }
      then()
    }.resume()
  }

  private func put(_ token: String, _ file: Data) {
    var r = request(token, "PUT")
    var b: [String: Any] = ["message": "live \(seq)", "content": file.base64EncodedString()]
    if let s = sha { b["sha"] = s }
    r.httpBody = try? JSONSerialization.data(withJSONObject: b)
    URLSession.shared.dataTask(with: r) { [weak self] data, resp, err in
      guard let self = self else { return }
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      DispatchQueue.main.async {
        if code == 200 || code == 201, let d = data,
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let c = o["content"] as? [String: Any] {
          self.sha = c["sha"] as? String
          self.okCount += 1
          self.lastStatus = "上傳中 \(self.okCount)"
        } else {
          self.sha = nil // fetch it again next time
          self.lastStatus = err != nil ? "連不上 GitHub" : code == 401 ? "金鑰無效" : code == 404 ? "找不到 repo 或沒權限" : "上傳失敗 \(code)"
        }
        self.busy = false
      }
    }.resume()
  }

  // ---------- token in the Keychain ----------
  private static let service = "vrstage.live"

  static func token() -> String? {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
          let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
    return s
  }

  @discardableResult
  static func saveToken(_ t: String) -> Bool {
    let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    SecItemDelete(base as CFDictionary)
    let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty { return true }
    var add = base
    add[kSecValueData as String] = Data(clean.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }
}
