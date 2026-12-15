import ExpoModulesCore

public class VrStageModule: Module {
  public func definition() -> ModuleDefinition {
    Name("VrStage")

    // where spectators on the same Wi-Fi can watch, and whether the GitHub feed is on
    Function("liveInfo") { () -> [String: Any] in
      var o: [String: Any] = ["github": LiveUploader.token() != nil]
      if let ip = LiveServer.wifiAddress() { o["url"] = "http://\(ip):\(LiveServer.port)" }
      return o
    }

    // save (or clear, with an empty string) the GitHub token for the live feed; it stays in this phone's Keychain
    Function("setLiveToken") { (token: String) -> Bool in
      LiveUploader.saveToken(token)
    }

    View(VrStageView.self) {
      Events("onStatus")

      Prop("stereo") { (view: VrStageView, stereo: Bool) in
        view.stereo = stereo
      }
    }
  }
}
