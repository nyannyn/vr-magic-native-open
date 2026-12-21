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

    // the cardboard box settings saved on the phone (lens gap, bend, colour, size, resolution, head turn)
    Function("lensSettings") { () -> [String: Any] in
      LensSettings.load().dict
    }

    Function("setLensSettings") { (values: [String: Any]) -> [String: Any] in
      let s = LensSettings(dict: values)
      DispatchQueue.main.async { s.save() }
      return s.dict
    }

    Function("resetLensSettings") { () -> [String: Any] in
      let s = LensSettings()
      DispatchQueue.main.async { s.save() }
      return s.dict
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

      // the 眼鏡設定 screen: grid and red cross, no recording
      Prop("calibrate") { (view: VrStageView, on: Bool) in
        view.calibrate = on
      }

      // 節奏模式: "kid" (小朋友) or "adult" (大人); empty is free play
      Prop("mode") { (view: VrStageView, mode: String) in
        view.mode = mode
      }
    }
  }
}
