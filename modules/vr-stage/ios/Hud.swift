import SpriteKit
import UIKit

/// Text drawn over each eye's picture: health, mana, the target's health, a message line and big shouts.
/// Each eye has its own SpriteKit scene (a scene can only show in one view), and both always show the same text.
final class Hud {
  private struct Eye {
    let scene: SKScene
    let bars: SKLabelNode
    let line: SKLabelNode
    let shout: SKLabelNode
    let stats: SKLabelNode
    let flash: SKShapeNode
  }
  private var eyes: [Eye] = []
  private let font = "PingFangTC-Semibold"

  func makeScene() -> SKScene {
    let s = SKScene(size: CGSize(width: 400, height: 400))
    s.scaleMode = .resizeFill
    s.backgroundColor = .clear
    func label(_ size: CGFloat, _ color: UIColor) -> SKLabelNode {
      let l = SKLabelNode(fontNamed: font)
      l.fontSize = size
      l.fontColor = color
      l.horizontalAlignmentMode = .center
      l.verticalAlignmentMode = .center
      l.text = ""
      s.addChild(l)
      return l
    }
    let flash = SKShapeNode(rectOf: CGSize(width: 10, height: 10))
    flash.fillColor = .red
    flash.strokeColor = .clear
    flash.alpha = 0
    s.addChild(flash)
    let eye = Eye(scene: s,
                  bars: label(13, UIColor(white: 1, alpha: 0.95)),
                  line: label(12, UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1)),
                  shout: label(22, .white),
                  stats: label(9, UIColor(white: 1, alpha: 0.55)),
                  flash: flash)
    eyes.append(eye)
    return s
  }

  /// left and right eye: where the lens centre is across the eye's picture (0...1). The text goes there so both eyes'
  /// text lines up through the lenses like the rest of the picture. Other scenes (the recording) stay in the middle.
  var lensX: [CGFloat] = []

  /// put the text where the lenses show it well: a bit below and above the lens centre
  func layout(size: CGSize) {
    for (i, e) in eyes.enumerated() {
      e.scene.size = size
      let cx = size.width * (i < lensX.count ? lensX[i] : 0.5), cy = size.height / 2
      e.bars.position = CGPoint(x: cx, y: cy - size.height * 0.30)
      e.line.position = CGPoint(x: cx, y: cy - size.height * 0.36)
      e.stats.position = CGPoint(x: cx, y: cy - size.height * 0.41)
      e.shout.position = CGPoint(x: cx, y: cy + size.height * 0.28)
      e.flash.path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
    }
  }

  func set(bars: String, line: String, lineColor: UIColor, stats: String) {
    for e in eyes {
      if e.bars.text != bars { e.bars.text = bars }
      if e.line.text != line { e.line.text = line }
      if e.line.fontColor != lineColor { e.line.fontColor = lineColor }
      if e.stats.text != stats { e.stats.text = stats }
    }
  }

  func shout(_ text: String, color: UIColor, secs: TimeInterval) {
    for e in eyes {
      e.shout.removeAllActions()
      e.shout.text = text
      e.shout.fontColor = color
      e.shout.alpha = 1
      e.shout.setScale(0.6)
      e.shout.run(.sequence([.scale(to: 1, duration: 0.15), .wait(forDuration: secs), .fadeOut(withDuration: 0.3)]))
    }
  }

  func flash(_ color: UIColor, strength: CGFloat = 0.3) {
    for e in eyes {
      e.flash.removeAllActions()
      e.flash.fillColor = color
      e.flash.alpha = strength
      e.flash.run(.fadeOut(withDuration: 0.5))
    }
  }
}
