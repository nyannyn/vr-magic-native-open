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
    let beat: SKShapeNode
    let lane: SKNode
    let ring: SKShapeNode
    let marks: [(node: SKNode, ring: SKShapeNode, icon: SKLabelNode, word: SKLabelNode)]
    let judge: SKLabelNode
    let combo: SKLabelNode
    let count: SKLabelNode
    let tip: SKLabelNode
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
    // 節奏模式 (asked 12-21 after (33): it must be playable by looking alone): the beat pulses round the edge, and
    // each move is a ring with its hand sign that shrinks onto a circle; when it reaches the circle, do the move
    let beat = SKShapeNode(rectOf: CGSize(width: 10, height: 10))
    beat.fillColor = .clear; beat.strokeColor = .white; beat.lineWidth = 6; beat.alpha = 0
    s.addChild(beat)
    let lane = SKNode()
    lane.isHidden = true
    s.addChild(lane)
    let ring = SKShapeNode(circleOfRadius: Hud.ringR)
    ring.strokeColor = UIColor(white: 1, alpha: 0.85); ring.lineWidth = 3; ring.fillColor = UIColor(white: 0, alpha: 0.25)
    lane.addChild(ring)
    var marks: [(node: SKNode, ring: SKShapeNode, icon: SKLabelNode, word: SKLabelNode)] = []
    for _ in 0..<4 {
      let n = SKNode()
      let r = SKShapeNode(circleOfRadius: Hud.ringR)
      r.lineWidth = 5; r.fillColor = .clear
      n.addChild(r)
      let icon = SKLabelNode(text: "")
      icon.fontSize = 30; icon.verticalAlignmentMode = .center; icon.horizontalAlignmentMode = .center
      n.addChild(icon)
      let word = SKLabelNode(fontNamed: font)
      word.fontSize = 13; word.verticalAlignmentMode = .center; word.horizontalAlignmentMode = .center
      word.position = CGPoint(x: 0, y: -Hud.ringR - 12)
      n.addChild(word)
      n.isHidden = true
      lane.addChild(n)
      marks.append((n, r, icon, word))
    }
    func big(_ size: CGFloat) -> SKLabelNode {
      let l = SKLabelNode(fontNamed: font)
      l.fontSize = size; l.verticalAlignmentMode = .center; l.horizontalAlignmentMode = .center
      lane.addChild(l)
      return l
    }
    let eye = Eye(scene: s,
                  bars: label(13, UIColor(white: 1, alpha: 0.95)),
                  line: label(12, UIColor(red: 0.81, green: 0.88, blue: 1, alpha: 1)),
                  shout: label(22, .white),
                  stats: label(9, UIColor(white: 1, alpha: 0.55)),
                  flash: flash, beat: beat, lane: lane, ring: ring, marks: marks,
                  judge: big(30), combo: big(14), count: big(64), tip: big(16))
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
      e.beat.path = CGPath(rect: CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 3), transform: nil)
      // the circle a little below the middle, under the monster
      e.lane.position = CGPoint(x: cx, y: cy - size.height * 0.12)
      e.judge.position = CGPoint(x: 0, y: Hud.ringR + 26)
      e.combo.position = CGPoint(x: 0, y: Hud.ringR + 50)
      e.count.position = CGPoint(x: 0, y: size.height * 0.14)
      e.tip.position = CGPoint(x: 0, y: Hud.ringR + 78)
    }
  }

  static let ringR: CGFloat = 30

  /// one move coming up: how long until it is due, and how long before that it starts to show
  struct RhythmMark {
    let kind: Rhythm.Kind
    let left: Double
    let approach: Double
  }
  /// what the rhythm overlay shows this frame; nil hides it
  struct RhythmView {
    var marks: [RhythmMark]
    var beatPhase: Double
    /// a move is due within this beat: the edge flashes in its colour
    var dueKind: Rhythm.Kind?
    var countdown: String?
    var judge: String?
    var judgeColor: UIColor = .white
    var judgeAge: Double = 0
    var combo: Int = 0
    /// the lesson's words (what to watch, then what to do)
    var tip: String?
  }

  static func color(_ k: Rhythm.Kind) -> UIColor {
    switch k {
    case .block: return UIColor(red: 0.45, green: 0.75, blue: 1, alpha: 1)
    case .fire: return UIColor(red: 1, green: 0.5, blue: 0.15, alpha: 1)
    case .laser: return UIColor(red: 1, green: 0.4, blue: 0.75, alpha: 1)
    }
  }
  static func sign(_ k: Rhythm.Kind) -> (icon: String, word: String) {
    switch k {
    case .block: return ("✋", "張手擋")
    case .fire: return ("✊", "握拳→張開")
    case .laser: return ("☝️", "比手指")
    }
  }

  func rhythm(_ v: RhythmView?) {
    for e in eyes {
      guard let v = v else {
        if !e.lane.isHidden { e.lane.isHidden = true; e.beat.alpha = 0 }
        continue
      }
      e.lane.isHidden = false
      let fade = CGFloat(pow(1 - v.beatPhase, 2))
      e.beat.strokeColor = v.dueKind.map { Hud.color($0) } ?? .white
      e.beat.alpha = (v.dueKind == nil ? 0.25 : 0.7) * fade
      e.ring.setScale(1 + 0.08 * fade)
      for (i, m) in e.marks.enumerated() {
        guard i < v.marks.count else { m.node.isHidden = true; continue }
        let k = v.marks[i]
        let c = Hud.color(k.kind)
        let s = Hud.sign(k.kind)
        m.node.isHidden = false
        if m.icon.text != s.icon { m.icon.text = s.icon }
        if m.word.text != s.word { m.word.text = s.word; m.word.fontColor = c }
        m.ring.strokeColor = c
        // shrinks from three times the circle onto it as the beat comes; just after, it fades
        let x = max(0, k.left) / max(0.01, k.approach)
        m.ring.setScale(CGFloat(1 + 2.2 * x))
        m.node.alpha = k.left >= 0 ? CGFloat(min(1, (1 - x) * 3)) : CGFloat(max(0, 1 + k.left / 0.2))
        m.node.zPosition = CGFloat(10 - i)
      }
      if let c = v.countdown {
        if e.count.text != c { e.count.text = c; e.count.fontColor = UIColor(red: 1, green: 0.83, blue: 0.42, alpha: 1) }
        e.count.alpha = 1
      } else {
        e.count.alpha = 0
      }
      if let j = v.judge, v.judgeAge < 0.7 {
        if e.judge.text != j { e.judge.text = j }
        e.judge.fontColor = v.judgeColor
        e.judge.alpha = CGFloat(min(1, (0.7 - v.judgeAge) * 4))
        e.judge.setScale(CGFloat(1 + 0.3 * max(0, 0.15 - v.judgeAge) / 0.15))
      } else {
        e.judge.alpha = 0
      }
      let tt = v.tip ?? ""
      if e.tip.text != tt { e.tip.text = tt; e.tip.fontColor = UIColor(red: 0.85, green: 0.92, blue: 1, alpha: 1) }
      let ct = v.combo >= 2 ? "\(v.combo) 連擊" : ""
      if e.combo.text != ct { e.combo.text = ct; e.combo.fontColor = UIColor(white: 1, alpha: 0.9) }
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
