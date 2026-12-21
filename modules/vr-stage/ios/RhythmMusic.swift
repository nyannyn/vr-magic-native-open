import AVFoundation
import QuartzCore

/// The 節奏模式 song, made on the phone as it plays (our own: drums, a bass line and a little tune over four
/// plain chords, nothing from anyone else's music, so nothing to license). Each bar is drawn just ahead of time,
/// with the cue sounds of that bar mixed in on their beats, so what she hears and what the monster does share
/// one clock.
enum RhythmSynth {
  static let rate: Double = 44_100

  /// how full the music is: 0 count-in, 1...4 waves, 5 the king, -1 a break, 6 the end
  static func bar(index: Int, wave: Int, bpm: Double, cues: [(beat: Int, sound: Rhythm.Sound)]) -> [Float] {
    let beat = 60 / bpm
    let n = Int((beat * 4 * rate).rounded())
    var out = [Float](repeating: 0, count: n)
    func at(_ b: Double) -> Int { Int((b * beat * rate).rounded()) }
    // chords: C G Am F, the king's part Am F C G
    let roots: [Double] = wave == 5 ? [45, 41, 48, 43] : [48, 43, 45, 41]
    let root = roots[index % 4]
    let minor = wave == 5 ? index % 4 == 0 : index % 4 == 2
    let tones = [root, root + (minor ? 3 : 4), root + 7, root + 12]
    var noise = SplitMix(seed: UInt64(index) &* 7919 &+ 17)
    func rnd() -> Float { Float(Double(noise.next() % 20001) / 10000 - 1) }

    func add(_ start: Int, _ len: Int, _ f: (Int) -> Float) {
      guard start < n else { return }
      for i in 0..<min(len, n - start) { out[start + i] += f(i) }
    }
    func kick(_ b: Double, _ g: Float) {
      var ph: Double = 0
      add(at(b), Int(0.35 * rate)) { i in
        let t = Double(i) / rate
        let f: Double = 45 + 75 * exp(-t * 28)
        ph += 2 * Double.pi * f / rate
        let v: Double = sin(ph) * exp(-t * 9)
        return g * Float(v)
      }
    }
    func snare(_ b: Double, _ g: Float) {
      add(at(b), Int(0.2 * rate)) { i in
        let t = Double(i) / rate
        let noisy: Float = 0.7 * rnd() * Float(exp(-t * 22))
        let body: Double = 0.4 * sin(2 * Double.pi * 190 * t) * exp(-t * 30)
        return g * (noisy + Float(body))
      }
    }
    func hat(_ b: Double, _ g: Float) {
      var last: Float = 0
      add(at(b), Int(0.05 * rate)) { i in
        let t = Double(i) / rate
        let x = rnd(); let hp = x - last; last = x
        let e: Double = exp(-t * 90)
        return g * hp * Float(e)
      }
    }
    func click(_ b: Double, _ g: Float) {
      add(at(b), Int(0.06 * rate)) { i in
        let t = Double(i) / rate
        let v: Double = sin(2 * Double.pi * 1800 * t) * exp(-t * 70)
        return g * Float(v)
      }
    }
    func midi(_ m: Double) -> Double { let e: Double = (m - 69) / 12; return 440 * pow(2, e) }
    func tone(_ b: Double, len: Double, note: Double, g: Float, square: Bool = false) {
      let f = midi(note)
      let total = Int(len * beat * rate)
      add(at(b), total) { i in
        let t = Double(i) / rate
        let p: Double = (f * t).truncatingRemainder(dividingBy: 1)
        let tri: Double = p < 0.5 ? 4 * p - 1 : 3 - 4 * p
        let shape: Double = square ? (p < 0.5 ? 0.6 : -0.6) : tri
        let attack: Double = min(1, t / 0.008)
        let release: Double = min(1, Double(total - i) / (0.03 * rate))
        let decay: Double = exp(-t * (square ? 5 : 1.5))
        return g * Float(shape * attack * release * decay)
      }
    }

    func buzz(_ b: Double, note: Double, len: Double, g: Float) {
      let f = midi(note)
      let total = Int(len * rate)
      add(at(b), total) { i in
        let t = Double(i) / rate
        let p: Double = (f * t).truncatingRemainder(dividingBy: 1)
        let saw: Double = 2 * p - 1
        let wob: Double = 1 + 0.4 * sin(2 * Double.pi * 7 * t)
        let env: Double = min(1, t / 0.01) * min(1, Double(total - i) / (0.04 * rate))
        return g * Float(saw * wob * env * 0.6)
      }
    }
    func whoosh(_ b: Double, up: Bool, g: Float) {
      var last: Float = 0
      let total = Int(0.22 * rate)
      add(at(b), total) { i in
        let x = rnd(); let hp = x - last * (up ? 0.6 : 0.9); last = x
        let k: Double = Double(i) / Double(total)
        let env: Double = sin(Double.pi * k)
        return g * hp * Float(env)
      }
    }
    func breath(_ b: Double, g: Float) {
      let total = Int(0.3 * rate)
      add(at(b), total) { i in
        let k: Double = Double(i) / Double(total)
        let env: Double = min(1, k * 8) * (1 - k)
        return g * rnd() * Float(env)
      }
    }
    func boing(_ b: Double, from: Double, to: Double, g: Float) {
      let total = Int(0.18 * rate)
      var ph: Double = 0
      add(at(b), total) { i in
        let k: Double = Double(i) / Double(total)
        let f: Double = midi(from + (to - from) * k)
        ph += 2 * Double.pi * f / rate
        let env: Double = (1 - k) * min(1, k * 20)
        return g * Float(sin(ph) * env)
      }
    }

    switch wave {
    case 0: // count-in: a click on each beat, a kick on the first
      for b in 0..<4 { click(Double(b), b == 0 ? 0.5 : 0.3) }
      if index >= 2 { kick(0, 0.7) }
    case 6: // the end: a long chord fading out
      for m in tones { tone(0, len: 3.8, note: m + 12, g: 0.08) }
      kick(0, 0.8)
    default:
      let busy = max(1, wave) // a break plays like wave 1
      for b in 0..<4 { kick(Double(b) * 1, b % 2 == 0 ? 0.9 : (busy >= 3 ? 0.55 : 0)) }
      if busy >= 2 || wave == -1 { snare(1, 0.45); snare(3, 0.45) }
      let hats = busy >= 5 ? 16 : 8
      for h in 0..<hats { hat(Double(h) * 4 / Double(hats), h % 2 == 0 ? 0.25 : 0.15) }
      // bass on each beat, a step up on the last eighth
      for b in 0..<4 { tone(Double(b), len: 0.9, note: root - 12, g: 0.32) }
      if busy >= 2 { tone(3.5, len: 0.45, note: root - 12 + 7, g: 0.25) }
      // the little tune: the chord's notes up and down in eighths, an octave higher for the king
      if busy >= 3 && wave != -1 {
        let order = [0, 1, 2, 3, 2, 1, 2, 3]
        for e in 0..<8 { tone(Double(e) / 2, len: 0.45, note: tones[order[e]] + (wave == 5 ? 24 : 12), g: 0.07, square: true) }
      }
      if wave == 1 || wave == 2 { tone(0, len: 3.6, note: tones[1] + 12, g: 0.05) } // a soft long note
    }
    // the monster's pattern sounds, on their beats: 「嘿」 a short low voice-like buzz, the toss a quick whoosh,
    // 「呼」 a breath of noise (bigger the second time), the pop, two hops (low, then higher) and the freeze ding,
    // and the king's puzzled 「嗯？」 when it fakes
    for c in cues {
      let b = Double(c.beat)
      switch c.sound {
      case .hey: buzz(b, note: 57, len: 0.16, g: 0.22)
      case .toss: whoosh(b, up: true, g: 0.2)
      case .puff: breath(b, g: 0.16)
      case .bigPuff: breath(b, g: 0.26)
      case .pop: tone(b, len: 0.12, note: 79, g: 0.2); breath(b, g: 0.1)
      case .hopLow: boing(b, from: 50, to: 62, g: 0.22)
      case .hopHigh: boing(b, from: 57, to: 69, g: 0.22)
      case .ding: tone(b, len: 0.35, note: 96, g: 0.18); tone(b, len: 0.35, note: 103, g: 0.08)
      case .huh: boing(b, from: 64, to: 58, g: 0.2)
      }
    }
    // soft limit
    for i in 0..<n { out[i] = tanh(out[i] * 0.9) }
    return out
  }

  /// louder sounds for hits and misses, played at once over the music
  static func blip(good: Bool) -> [Float] {
    let len = Int(0.18 * rate)
    return (0..<len).map { i in
      let t = Double(i) / rate
      let f: Double = good ? 1320 + 3000 * t : 220 - 400 * t
      let v: Double = 0.22 * sin(2 * Double.pi * f * t) * exp(-t * 18)
      return Float(v)
    }
  }
}

/// Plays the song bar by bar from a set start time.
final class RhythmMusic {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let fx = AVAudioPlayerNode()
  private let format = AVAudioFormat(standardFormatWithSampleRate: RhythmSynth.rate, channels: 1)!
  private let queue = DispatchQueue(label: "vrstage.music", qos: .userInitiated)
  private var nextBar = 0
  private var stopped = false
  private let rhythm: Rhythm
  /// how much later than scheduled the sound comes out of the speaker (seconds)
  private(set) var outputDelay: Double = 0

  init(rhythm: Rhythm) { self.rhythm = rhythm }

  /// start so that bar 0 is heard at `rhythm.start`; returns false when the sound could not start
  func start() -> Bool {
    do {
      let s = AVAudioSession.sharedInstance()
      try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try s.setActive(true)
      outputDelay = s.outputLatency + s.ioBufferDuration
    } catch {
      return false
    }
    engine.attach(player)
    engine.attach(fx)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    engine.connect(fx, to: engine.mainMixerNode, format: format)
    do { try engine.start() } catch { return false }
    queue.sync { for _ in 0..<2 { scheduleNext() } }
    // played this much earlier, so it is heard on time
    let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: max(CACurrentMediaTime() + 0.05, rhythm.start - outputDelay)))
    player.play(at: when)
    fx.play()
    return true
  }

  func stop() {
    queue.sync { stopped = true }
    player.stop(); fx.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
  }

  func blip(good: Bool) {
    guard !stopped, let b = buffer(RhythmSynth.blip(good: good)) else { return }
    fx.scheduleBuffer(b, at: nil, options: .interrupts)
  }

  private func scheduleNext() {
    guard !stopped, nextBar < rhythm.totalBars else { return }
    let i = nextBar
    nextBar += 1
    let wave = rhythm.sections.last { $0.startBar <= i }?.wave ?? 0
    let samples = RhythmSynth.bar(index: i, wave: wave, bpm: rhythm.bpm, cues: rhythm.barSounds(i))
    guard let b = buffer(samples) else { return }
    player.scheduleBuffer(b) { [weak self] in
      self?.queue.async { self?.scheduleNext() }
    }
  }

  private func buffer(_ s: [Float]) -> AVAudioPCMBuffer? {
    guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(s.count)) else { return nil }
    b.frameLength = AVAudioFrameCount(s.count)
    s.withUnsafeBufferPointer { p in b.floatChannelData![0].update(from: p.baseAddress!, count: s.count) }
    return b
  }
}
