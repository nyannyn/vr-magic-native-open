import Foundation

/// 節奏模式 (asked 12-21): a round of about 5 minutes to music. The cutlet monster cues a move a beat or two ahead
/// (a sound and a pose), and she does it on the beat:
/// - block: it raises an oil-drop bomb and throws it; an open palm (shield) on the beat blocks it
/// - fire: it glows red; a fireball (fist then open hand, or a throw) on the beat hits it
/// - laser: it glows blue; pointing a finger (laser) on the beat hits it
/// Each move is judged Perfect / Good / Miss by when the camera first saw her gesture, so the time the phone takes to
/// find the hand does not count against her. 小朋友: slow song, wide timing. 大人: faster song, tight timing,
/// combo multiplier. Waves get harder; the last one is the cutlet king (雞排王).
/// Pure logic with no SceneKit or sound, so the Mac test runs it as is; the game shows it, RhythmMusic plays it.
final class Rhythm {
  enum Kind: String { case block, fire, laser }
  enum Grade: String { case perfect = "Perfect", good = "Good", miss = "Miss" }
  enum Level: String { case kid, adult }

  struct Note {
    let id: Int
    var beat: Int
    let kind: Kind
    let wave: Int
    /// when it is heard (and the move is due), CACurrentMediaTime clock
    var time: Double
    var cueTime: Double
    var grade: Grade?
    var offsetMs: Double?
    var cued = false
    var thrown = false
    /// the lesson before the song (asked 12-21 after (35)): the monster shows the move (demo, not judged), then she
    /// tries it (practice: judged and shown, not scored)
    var practice = false
    var demo = false
  }

  /// one part of the song; `wave` 0 is the count-in, 1...4 the waves, 5 the king, -1 a break, 6 the end,
  /// 10 / 11 / 12 the lesson for the bomb / fireball / laser
  struct Section {
    let name: String
    let wave: Int
    var startBar: Int
    let bars: Int
  }
  static func lessonWave(_ k: Kind) -> Int { k == .block ? 10 : k == .fire ? 11 : 12 }
  static func lessonKind(_ w: Int) -> Kind? { w == 10 ? .block : w == 11 ? .fire : w == 12 ? .laser : nil }

  /// what the game should show, in the order it happened
  enum Event {
    case section(Section)
    case cue(Note)
    case throwBomb(Note, flightSecs: Double)
    case judged(Note, combo: Int)
    case waveEnd(wave: Int, defeated: Bool)
    /// a lesson's tries are over: she got one (passed), or it plays the tries again, or it goes on anyway
    case lesson(kind: Kind, passed: Bool, again: Bool)
    case finished(Result)
  }

  struct Result {
    let level: Level
    let score: Int
    let perfect: Int, good: Int, miss: Int
    let maxCombo: Int
    let defeated: Int
    let seconds: Double
    var total: Int { perfect + good + miss }
    /// share of moves done in time (Perfect or Good)
    var hitRate: Double { total == 0 ? 0 : Double(perfect + good) / Double(total) }
    var dict: [String: Any] {
      ["level": level.rawValue, "score": score, "perfect": perfect, "good": good, "miss": miss,
       "maxCombo": maxCombo, "defeated": defeated, "hitRate": (hitRate * 1000).rounded() / 10,
       "seconds": (seconds * 10).rounded() / 10]
    }
  }

  let level: Level
  let bpm: Double
  var beatSecs: Double { 60 / bpm }
  var barSecs: Double { beatSecs * 4 }
  /// timing windows (seconds either side of the beat)
  let perfectWindow: Double, goodWindow: Double
  /// each move's fixed pattern (asked 12-21 after (34), the monster itself shows when): beats of build-up before the
  /// beat the move is due, the same every time, so she can catch it by watching or by listening
  /// - bomb: 「嘿」 arm up, 「嘿」 arm up, it throws, it lands on her beat (3 beats)
  /// - fireball: 「呼」 puffs up, 「呼」 puffs up red, it opens wide on her beat (fist on the 2nd, open on the 3rd)
  /// - laser: hops left, hops right, freezes on her beat
  static func lead(_ k: Kind) -> Int { k == .block ? 3 : 2 }
  enum Sound { case hey, toss, puff, bigPuff, pop, hopLow, hopHigh, ding, huh }
  /// the sound of each beat of a move's pattern, from the first build-up beat to her beat
  static func pattern(_ k: Kind) -> [Sound?] {
    switch k {
    case .block: return [.hey, .hey, .toss, nil]
    case .fire: return [.puff, .bigPuff, .pop]
    case .laser: return [.hopLow, .hopHigh, .ding]
    }
  }
  /// the king's fake bombs: 「嘿」「嘿」, then it puts the drop away (no move due); their would-be beats
  private(set) var fakeBeats: [Int] = []
  /// how long it waits for a late gesture's picture to arrive before calling it a miss
  static let detectWait: Double = 0.35
  private(set) var notes: [Note] = []
  private(set) var sections: [Section] = []
  /// when bar 0 beat 0 is heard
  private(set) var start: Double
  private(set) var totalBars = 0
  var endTime: Double { start + Double(totalBars) * barSecs }

  private(set) var score = 0
  private(set) var combo = 0
  private(set) var maxCombo = 0
  private(set) var perfect = 0, good = 0, miss = 0
  private(set) var defeated = 0
  private(set) var finished = false
  private var sectionShown = -1
  private var nextCue = 0
  private var nextJudge = 0
  /// the monster's health this wave, 0...1
  private(set) var monsterHealth: Double = 1
  private var waveDamageNeeded: [Int: Double] = [:]
  private var blocksHurt = Set<Int>()
  private(set) var currentWave = 0
  /// guards what the music reads on its own queue (the sections and sounds of a bar) while a lesson is repeated
  private let lock = NSLock()
  /// the last bar the music has already made; a lesson repeated is put in after it
  private var scheduledThrough = -1
  private var lessonsDone = Set<Int>()
  private var lessonAgain: [Int: Int] = [:]
  static let lessonTries = 2, lessonAgainMax = 2

  init(level: Level, start: Double, seed: UInt64 = 20261221) {
    self.level = level
    self.start = start
    switch level {
    case .kid:
      bpm = 84; perfectWindow = 0.15; goodWindow = 0.30
    case .adult:
      bpm = 112; perfectWindow = 0.08; goodWindow = 0.17
    }
    build(seed: seed)
  }

  /// move the whole song (when the sound turns out to start a little later than planned)
  func shift(by secs: Double) {
    start += secs
    for i in notes.indices { notes[i].time += secs; notes[i].cueTime += secs }
  }

  // ---------- the chart ----------
  private func build(seed: UInt64) {
    let kid = level == .kid
    let waveBars = kid ? 14 : 18
    let bossBars = kid ? 20 : 28
    var bar = 0
    func add(_ name: String, _ wave: Int, _ bars: Int) {
      sections.append(Section(name: name, wave: wave, startBar: bar, bars: bars)); bar += bars
    }
    var lessonId = 100_000
    add("預備", 0, 2)
    // the lesson, one move at a time: the monster shows it, then she tries it twice (8 bars each)
    for k in [Kind.block, .fire, .laser] {
      let names: [Kind: String] = [.block: "教學：擋炸彈", .fire: "教學：火球", .laser: "教學：雷射"]
      let w = Rhythm.lessonWave(k)
      let b0 = bar
      add(names[k] ?? "教學", w, 8)
      for (r, isDemo) in [(6, true), (14, false), (22, false)] {
        let beat = b0 * 4 + r
        let t = start + Double(beat) * beatSecs
        var n = Note(id: lessonId, beat: beat, kind: k, wave: w, time: t, cueTime: t - Double(Rhythm.lead(k)) * beatSecs)
        n.practice = true; n.demo = isDemo
        notes.append(n)
        lessonId += 1
      }
    }
    add("正式開始", 0, 2)
    for w in 1...4 {
      add("第 \(w) 波", w, waveBars)
      add(w == 4 ? "雞排王來了" : "休息一下", -1, w == 4 ? 4 : 2)
    }
    add("雞排王", 5, bossBars)
    add("結束", 6, 4)
    totalBars = bar

    var rng = SplitMix(seed: seed ^ (kid ? 1 : 2))
    var id = 0
    for s in sections where (1...5).contains(s.wave) {
      // beats between moves (at least the next move's build-up and one more): longer early on and for children
      let gaps: [Int]
      switch (s.wave, kid) {
      case (1, true), (2, true), (3, true): gaps = [8]
      case (4, true): gaps = [6, 4]
      case (5, true): gaps = [4, 6]
      case (1, false), (2, false), (3, false): gaps = [4, 6]
      case (4, false): gaps = [4]
      default: gaps = [4, 3]
      }
      let first = s.startBar * 4 + 4 // a bar to get going
      let last = (s.startBar + s.bars) * 4 - 2
      var beat = first
      var kinds: [Kind] = []
      var prev: Int?
      while beat <= last {
        // each wave teaches one move; then mixed (never three of the same in a row); the king mixes and fakes
        let kind: Kind
        switch s.wave {
        case 1: kind = .block
        case 2: kind = .fire
        case 3: kind = .laser
        default:
          var k = [Kind.block, .fire, .laser][Int(rng.next() % 3)]
          if kinds.count >= 2, kinds[kinds.count - 1] == k, kinds[kinds.count - 2] == k {
            k = k == .block ? .fire : .block
          }
          kind = k
        }
        if let p = prev { beat = max(beat, p + Rhythm.lead(kind) + 1) }
        if beat > last { break }
        if s.wave == 5, prev != nil, rng.next() % 5 == 0, beat + 5 <= last {
          // a fake bomb here, then the real move after it
          fakeBeats.append(beat)
          prev = beat
          beat += 5
          continue
        }
        kinds.append(kind)
        let t = start + Double(beat) * beatSecs
        notes.append(Note(id: id, beat: beat, kind: kind, wave: s.wave, time: t,
                          cueTime: t - Double(Rhythm.lead(kind)) * beatSecs))
        id += 1
        prev = beat
        beat += gaps[Int(rng.next() % UInt64(gaps.count))]
      }
      // to bring it down, about 60% of its attack moves done well (Perfect counts 1, Good 0.6); the king 70%
      // in the bomb-only wave, blocking its bombs well wears it down instead
      var attacks = Double(notes.filter { $0.wave == s.wave && $0.kind != .block }.count)
      if attacks == 0 { blocksHurt.insert(s.wave); attacks = Double(notes.filter { $0.wave == s.wave }.count) }
      waveDamageNeeded[s.wave] = max(1, attacks * (s.wave == 5 ? 0.7 : 0.6))
    }
  }

  func section(at t: Double) -> Section? {
    let bar = Int(floor((t - start) / barSecs))
    return sections.last { $0.startBar <= bar }
  }

  /// for the music (its own queue): how full this bar's music is and the pattern sounds in it; marks it as made
  func musicBar(_ bar: Int) -> (wave: Int, sounds: [(beat: Int, sound: Sound)]) {
    lock.lock(); defer { lock.unlock() }
    scheduledThrough = max(scheduledThrough, bar)
    let w = sections.last { $0.startBar <= bar }?.wave ?? 0
    return (w >= 10 ? 1 : w, barSounds(bar))
  }

  /// the pattern sounds that fall in this bar (beat 0...3 in the bar); the demo plays its sounds too
  func barSounds(_ bar: Int) -> [(beat: Int, sound: Sound)] {
    let lo = bar * 4, hi = lo + 4
    var out: [(beat: Int, sound: Sound)] = []
    for n in notes where n.beat + 1 >= lo && n.beat - 3 < hi {
      let pat = Rhythm.pattern(n.kind)
      for (i, snd) in pat.enumerated() {
        let b = n.beat - (pat.count - 1) + i
        if let snd = snd, b >= lo, b < hi { out.append((beat: b - lo, sound: snd)) }
      }
    }
    for f in fakeBeats {
      let steps: [Sound] = [.hey, .hey, .huh]
      for (i, snd) in steps.enumerated() {
        let b = f - 3 + i
        if b >= lo && b < hi { out.append((beat: b - lo, sound: snd)) }
      }
    }
    return out
  }

  /// the bomb flies one beat: thrown on the beat before hers, it lands on hers
  var flightSecs: Double { beatSecs }

  /// the king's fake bomb going on now: its would-be beat time and how far in (beats, -3 ... 0), if any
  func fake(at t: Double) -> (time: Double, step: Double)? {
    for f in fakeBeats {
      let ft = start + Double(f) * beatSecs
      let step = (t - ft) / beatSecs
      if step >= -3 && step < 0.3 { return (ft, step) }
    }
    return nil
  }

  // ---------- as time goes ----------
  func update(_ now: Double) -> [Event] {
    var out: [Event] = []
    if finished { return out }
    // a new part of the song
    if let s = section(at: now), let idx = sections.firstIndex(where: { $0.startBar == s.startBar }), idx != sectionShown, now >= start {
      // the wave that just ended
      if sectionShown >= 0, (1...5).contains(sections[sectionShown].wave) {
        let w = sections[sectionShown].wave
        let down = monsterHealth <= 0.001
        if down { defeated += 1 }
        out.append(.waveEnd(wave: w, defeated: down))
      }
      sectionShown = idx
      if (1...5).contains(s.wave) { currentWave = s.wave; monsterHealth = 1 }
      out.append(.section(s))
    }
    // cues
    while nextCue < notes.count, notes[nextCue].cueTime <= now {
      notes[nextCue].cued = true
      out.append(.cue(notes[nextCue]))
      nextCue += 1
    }
    // bombs are thrown so they land on the beat
    for i in notes.indices where notes[i].kind == .block && !notes[i].thrown && notes[i].time - flightSecs <= now {
      notes[i].thrown = true
      out.append(.throwBomb(notes[i], flightSecs: max(0.2, notes[i].time - now)))
    }
    // a move not done in time is a miss (after waiting for the camera's late pictures)
    while nextJudge < notes.count, notes[nextJudge].grade != nil || notes[nextJudge].time + goodWindow + Rhythm.detectWait < now {
      if notes[nextJudge].grade == nil {
        if notes[nextJudge].demo {
          notes[nextJudge].grade = .perfect // the monster's own showing: nothing to judge
        } else {
          out.append(judge(nextJudge, grade: .miss, offset: nil))
        }
      }
      nextJudge += 1
    }
    checkLessons(&out)
    if now >= endTime {
      finished = true
      out.append(.finished(result(now)))
    }
    return out
  }

  /// she did a move; `at` is when the camera first saw it. Returns the judgement if it matched a move due.
  func act(_ kind: Kind, at: Double) -> Event? {
    if finished { return nil }
    // the nearest move of this kind not judged yet, within the Good window
    var best: Int?
    var bestD = Double.infinity
    for i in nextJudge..<notes.count {
      let n = notes[i]
      if n.time - goodWindow > at { break }
      guard n.grade == nil, n.kind == kind, !n.demo else { continue }
      let d = abs(at - n.time)
      if d <= goodWindow && d < bestD { best = i; bestD = d }
    }
    guard let i = best else { return nil }
    let off = (at - notes[i].time) * 1000
    return judge(i, grade: abs(off) / 1000 <= perfectWindow ? .perfect : .good, offset: off.rounded())
  }

  /// a lesson whose tries are all judged: one done in time passes it; none, and it plays the tries again (twice at
  /// most, then it goes on anyway), put in right after the lesson so the song after it simply comes later
  private func checkLessons(_ out: inout [Event]) {
    for w in 10...12 where !lessonsDone.contains(w) {
      guard let k = Rhythm.lessonKind(w) else { continue }
      let tries = notes.filter { $0.wave == w && $0.practice && !$0.demo }
      guard !tries.isEmpty, tries.allSatisfy({ $0.grade != nil }) else { continue }
      let lastTries = tries.suffix(Rhythm.lessonTries)
      let passed = lastTries.contains { $0.grade != .miss }
      let again = lessonAgain[w, default: 0]
      if passed || again >= Rhythm.lessonAgainMax || !repeatLesson(w, k) {
        lessonsDone.insert(w)
        out.append(.lesson(kind: k, passed: passed, again: false))
      } else {
        lessonAgain[w] = again + 1
        out.append(.lesson(kind: k, passed: false, again: true))
      }
    }
  }

  /// six more bars of the lesson after its last part: two more tries. False when the music has already made those
  /// bars (then it goes on).
  private func repeatLesson(_ w: Int, _ k: Kind) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard let last = sections.lastIndex(where: { $0.wave == w }) else { return false }
    let at = sections[last].startBar + sections[last].bars
    if at <= scheduledThrough { return false }
    let n = 6
    let shift = n * 4
    let secs = Double(n) * barSecs
    for i in notes.indices where notes[i].beat >= at * 4 {
      notes[i].beat += shift; notes[i].time += secs; notes[i].cueTime += secs
    }
    for i in sections.indices where sections[i].startBar >= at { sections[i].startBar += n }
    fakeBeats = fakeBeats.map { $0 >= at * 4 ? $0 + shift : $0 }
    sections.insert(Section(name: "再練一次", wave: w, startBar: at, bars: n), at: last + 1)
    totalBars += n
    let nextId = (notes.map { $0.id }.max() ?? 0) + 1
    for (j, r) in [6, 14].enumerated() {
      let beat = at * 4 + r
      let t = start + Double(beat) * beatSecs
      var note = Note(id: nextId + j, beat: beat, kind: k, wave: w, time: t, cueTime: t - Double(Rhythm.lead(k)) * beatSecs)
      note.practice = true
      notes.append(note)
    }
    // keep the moves in order (the ones already cued or judged are all before `at`, so their places stay)
    notes.sort { $0.beat < $1.beat }
    return true
  }

  /// a move held through its beat (an open hand kept up since `since`): Perfect for children, Good for adults
  /// (raising it on the beat is what gets an adult Perfect)
  func held(_ kind: Kind, since: Double, now: Double) -> Event? {
    if finished { return nil }
    for i in nextJudge..<notes.count {
      let n = notes[i]
      if n.time > now { break }
      guard n.grade == nil, n.kind == kind, !n.demo, since <= n.time, now - n.time <= goodWindow else { continue }
      return judge(i, grade: level == .kid ? .perfect : .good, offset: ((since - n.time) * 1000).rounded())
    }
    return nil
  }

  private func judge(_ i: Int, grade: Grade, offset: Double?) -> Event {
    notes[i].grade = grade
    notes[i].offsetMs = offset
    if notes[i].practice { return .judged(notes[i], combo: 0) } // shown, not scored
    switch grade {
    case .perfect: perfect += 1; combo += 1
    case .good: good += 1; combo += 1
    case .miss: miss += 1; combo = 0
    }
    maxCombo = max(maxCombo, combo)
    let base = grade == .perfect ? 100 : grade == .good ? 50 : 0
    score += base * multiplier
    if notes[i].kind != .block || blocksHurt.contains(notes[i].wave), grade != .miss, let need = waveDamageNeeded[notes[i].wave], notes[i].wave == currentWave {
      monsterHealth = max(0, monsterHealth - (grade == .perfect ? 1 : 0.6) / need)
    }
    return .judged(notes[i], combo: combo)
  }

  /// 大人 only: ×2 from 10 in a row, ×3 from 30, ×4 from 50
  var multiplier: Int {
    guard level == .adult else { return 1 }
    return combo >= 50 ? 4 : combo >= 30 ? 3 : combo >= 10 ? 2 : 1
  }

  func result(_ now: Double) -> Result {
    Result(level: level, score: score, perfect: perfect, good: good, miss: miss, maxCombo: maxCombo,
           defeated: defeated, seconds: now - start)
  }

  /// the cue showing now, if any (from the cue until the beat it is due)
  func showing(_ now: Double) -> Note? {
    notes.first { $0.cueTime <= now && now < $0.time + 0.15 && $0.grade == nil }
  }

  /// 0...1 within the beat, for bouncing to the music
  func beatPhase(_ now: Double) -> Double {
    let b = (now - start) / beatSecs
    return b - floor(b)
  }
}

/// a small seeded random source, so a level's chart is the same every time
struct SplitMix {
  private var s: UInt64
  init(seed: UInt64) { s = seed }
  mutating func next() -> UInt64 {
    s &+= 0x9E3779B97F4A7C15
    var z = s
    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
    return z ^ (z >> 31)
  }
}
