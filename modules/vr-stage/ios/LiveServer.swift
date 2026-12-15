import Foundation
import Network

/// Spectator screen on the same Wi-Fi: http://<phone>:8080 shows the player's flat view and the live log.
/// The page asks for /frame.jpg a few times a second and /log.json twice a second.
final class LiveServer {
  static let port: UInt16 = 8080
  private var listener: NWListener?
  private let q = DispatchQueue(label: "vrstage.live.server")
  private var frame = Data()
  private var log = Data("[]".utf8)
  private(set) var running = false
  /// when the spectator page last asked for a picture (any thread; a plain number is fine here)
  private(set) var lastWatched: TimeInterval = 0
  var watched: Bool { Date().timeIntervalSince1970 - lastWatched < 5 }

  func start() {
    guard listener == nil, let port = NWEndpoint.Port(rawValue: LiveServer.port) else { return }
    do {
      let l = try NWListener(using: .tcp, on: port)
      l.newConnectionHandler = { [weak self] c in self?.serve(c) }
      l.stateUpdateHandler = { [weak self] s in
        if case .ready = s { self?.running = true }
        if case .failed = s { self?.running = false }
      }
      l.start(queue: q)
      listener = l
    } catch {
      running = false
    }
  }

  func stop() { listener?.cancel(); listener = nil; running = false }

  func update(frame jpeg: Data?, log json: Data) {
    q.async {
      if let j = jpeg { self.frame = j }
      self.log = json
    }
  }

  private func serve(_ c: NWConnection) {
    c.start(queue: q)
    c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
      guard let self = self, let data = data, let req = String(data: data, encoding: .utf8) else { c.cancel(); return }
      let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
      let clean = path.split(separator: "?").first.map(String.init) ?? "/"
      switch clean {
      case "/frame.jpg":
        self.lastWatched = Date().timeIntervalSince1970
        self.send(c, "image/jpeg", self.frame)
      case "/log.json": self.send(c, "application/json", self.log)
      case "/": self.send(c, "text/html; charset=utf-8", Data(LiveServer.page.utf8))
      default: self.send(c, "text/plain", Data("not found".utf8), status: "404 Not Found")
      }
    }
  }

  private func send(_ c: NWConnection, _ type: String, _ body: Data, status: String = "200 OK") {
    var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
    head += "Cache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
    var out = Data(head.utf8)
    out.append(body)
    c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
  }

  /// the phone's Wi-Fi address, to show the spectator link
  static func wifiAddress() -> String? {
    var addr: String?
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }
    for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let i = ptr.pointee
      guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), String(cString: i.ifa_name) == "en0" else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
        addr = String(cString: host)
      }
    }
    return addr
  }

  static let page = """
<!doctype html><html lang="zh-Hant"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>VR 魔法對戰 觀戰</title>
<style>
body{margin:0;background:#0b0d12;color:#e8ecf4;font:15px -apple-system,system-ui,sans-serif;display:flex;flex-direction:column;height:100vh}
header{padding:8px 14px;display:flex;gap:16px;align-items:center;background:#151923}
header b{font-size:17px}#st{color:#9fb0c8}
main{flex:1;display:flex;min-height:0}
#v{flex:3;display:flex;align-items:center;justify-content:center;background:#000;min-width:0}
#v img{max-width:100%;max-height:100%}
#log{flex:2;overflow:auto;padding:8px 12px;font:13px ui-monospace,Menlo,monospace;white-space:pre-wrap;border-left:1px solid #232a38}
.gesture{color:#ffd36b}.laser,.fireball,.shield,.hit{color:#ff8aa0}.error{color:#ff5a5a}.shot{color:#6f7f99}
@media (max-width:800px){main{flex-direction:column}#log{border-left:0;border-top:1px solid #232a38}}
</style></head><body>
<header><b>VR 魔法對戰．玩家視角</b><span id="st">連線中…</span></header>
<main><div id="v"><img id="img" alt=""></div><div id="log"></div></main>
<script>
const img=document.getElementById('img'),log=document.getElementById('log'),st=document.getElementById('st');
let busy=false,fails=0;
function frame(){if(busy)return;busy=true;const n=new Image();n.onload=()=>{img.src=n.src;busy=false;fails=0;st.textContent='即時'};
n.onerror=()=>{busy=false;fails++;if(fails>5)st.textContent='連不到手機'};n.src='/frame.jpg?'+Date.now()}
async function logs(){try{const r=await fetch('/log.json?'+Date.now());const a=await r.json();
const stick=log.scrollTop+log.clientHeight>=log.scrollHeight-20;
log.innerHTML=a.slice(-200).map(e=>{const t=(e.t||0).toFixed(1);const {t:_,type,...rest}=e;
return '<div class="'+type+'">'+t+'s '+type+' '+JSON.stringify(rest).replace(/[<>&]/g,c=>({'<':'&lt;','>':'&gt;','&':'&amp;'}[c]))+'</div>'}).join('');
if(stick)log.scrollTop=log.scrollHeight}catch(e){}}
setInterval(frame,200);setInterval(logs,500);frame();logs();
</script></body></html>
"""
}
