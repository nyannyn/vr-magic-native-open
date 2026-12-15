import ExpoModulesCore
import UIKit

public class VrStageModule: Module {
  public func definition() -> ModuleDefinition {
    Name("VrStage")

    // where spectators on the same Wi-Fi can watch
    Function("liveInfo") { () -> [String: Any] in
      var o: [String: Any] = [:]
      if let ip = LiveServer.wifiAddress() { o["url"] = "http://\(ip):\(LiveServer.port)" }
      return o
    }

    // how the last play was saved: state playing / saving / done, plus counts and the Photos result
    Function("lastPlay") { () -> [String: Any] in
      Recorder.last
    }

    // open the share sheet with the last play's key moment sheets and readable log
    AsyncFunction("shareLastPlay") { (promise: Promise) in
      guard let path = Recorder.last["folder"] as? String else { promise.resolve(false); return }
      let files = Recorder.packFiles(URL(fileURLWithPath: path, isDirectory: true))
      guard !files.isEmpty, let top = self.appContext?.utilities?.currentViewController() else { promise.resolve(false); return }
      let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
      if let pop = sheet.popoverPresentationController {
        pop.sourceView = top.view
        pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
      }
      sheet.completionWithItemsHandler = { _, done, _, _ in promise.resolve(done) }
      top.present(sheet, animated: true)
    }.runOnQueue(.main)

    View(VrStageView.self) {
      Events("onStatus")

      Prop("stereo") { (view: VrStageView, stereo: Bool) in
        view.stereo = stereo
      }
    }
  }
}
