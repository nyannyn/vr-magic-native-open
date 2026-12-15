import ExpoModulesCore

public class VrStageModule: Module {
  public func definition() -> ModuleDefinition {
    Name("VrStage")

    View(VrStageView.self) {
      Events("onStatus")

      Prop("stereo") { (view: VrStageView, stereo: Bool) in
        view.stereo = stereo
      }
    }
  }
}
