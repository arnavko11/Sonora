import AVFoundation
import CAutoMix
import SonoraCore

struct MixWindow: Codable, Sendable {
  let bpm, phase, confidence, rms, cue: Double
  let boundary, contrast, loudRMS: Double
  let audible, edgeRMS: Double
  let accent, barCue: Double?
  let key: Int

  init(_ result: AMWindow, offset: Double) {
    bpm = result.bpm
    phase = offset + result.phase
    confidence = result.confidence
    rms = result.rms
    cue = offset + result.cue
    boundary = offset + result.boundary
    contrast = result.contrast
    loudRMS = result.loudRMS
    audible = offset + result.audible
    edgeRMS = result.edgeRMS
    barCue = result.barCue > 0 ? offset + result.barCue : nil
    accent = result.accent > 0 ? offset + result.accent : nil
    key = Int(result.camelot)
  }
}

struct MixProfile: Codable, Sendable {
  let edge: MixWindow
  let sections: [MixWindow]
}

// Serialize reads across skips and retain only summaries of the overlapping
// windows. The cache key is the content hash used for the local audio file.
actor MixAnalyzer {
  static let shared = MixAnalyzer()
  let directory: URL

  init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Sonora/AutoMix-v4")) {
    self.directory = directory
  }

  func analyze(_ url: URL, intro: Bool) throws -> MixProfile {
    try Task.checkCancellation()
    let cache = directory.appendingPathComponent(url.lastPathComponent + (intro ? ".in" : ".out"))
    if let data = try? Data(contentsOf: cache),
      let saved = try? JSONDecoder().decode(MixProfile.self, from: data)
    {
      return saved
    }

    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let rate = file.processingFormat.sampleRate
    guard rate >= 4000, rate <= 384000, file.length > 0 else { throw Problem.invalid }
    let length = Double(file.length) / rate
    let frames = min(file.length, AVAudioFramePosition(rate * 24))
    let start = intro ? 0 : file.length - frames
    let edge = try read(file, start: start, frames: frames, intro: intro)
    var sections = [edge]
    if length >= 45 {
      // Scan the opening third and the latter half. Bound the number of
      // windows even for hour-long mixes. Decode only one window at a time.
      let span = intro ? min(32, max(0, length / 3 - 16)) : length / 2 - 16
      let steps = min(intro ? 3 : 9, Int(ceil(span / 12)))
      for i in 0..<steps {
        try Task.checkCancellation()
        let distance = span * Double(i + 1) / Double(steps)
        let offset = AVAudioFramePosition(distance * rate)
        let at = intro ? offset : start - offset
        if let window = try? read(file, start: at, frames: frames, intro: intro) {
          sections.append(window)
        }
      }
    }
    let profile = MixProfile(edge: edge, sections: sections.filter { $0.contrast > 0 || $0.barCue != nil })
    try Task.checkCancellation()
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? JSONEncoder().encode(profile).write(to: cache, options: .atomic)
    return profile
  }

  private func read(
    _ file: AVAudioFile, start: AVAudioFramePosition,
    frames: AVAudioFramePosition, intro: Bool
  ) throws -> MixWindow {
    let format = file.processingFormat
    let rate = format.sampleRate
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let channels = buffer.floatChannelData
    else { throw Problem.invalid }
    file.framePosition = start
    let stride = max(1, Int((rate / 12000).rounded()))
    let channelCount = min(2, Int(format.channelCount))
    var mono = [Float]()
    mono.reserveCapacity(Int(frames) / stride)
    var remaining = frames
    var sum: Float = 0
    var count = 0
    while remaining > 0 {
      try Task.checkCancellation()
      try file.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, 8192)))
      guard buffer.frameLength > 0 else { break }
      remaining -= AVAudioFramePosition(buffer.frameLength)
      for i in 0..<Int(buffer.frameLength) {
        for c in 0..<channelCount { sum += channels[c][i] }
        count += 1
        if count == stride {
          mono.append(sum / Float(stride * channelCount))
          sum = 0
          count = 0
        }
      }
    }
    guard !mono.isEmpty else { throw Problem.invalid }
    let result = am_analyze(mono, Int32(mono.count), rate / Double(stride), intro ? 1 : 0)
    return MixWindow(result, offset: Double(start) / rate)
  }
}

struct MixPlan: Sendable {
  // Start and duration use the outgoing media clock. Cue uses the incoming one.
  let start, cue, duration: Double
  let ratio: Double
  let outgoingRate, leadIn: Double
  var rate: Double { ratio * outgoingRate }
  var overlap: Double { duration / outgoingRate }
  enum Style { case blend, exchange, pivot, fade }
  let style: Style
  let section: Bool
  var matched: Bool { style == .blend || style == .exchange }
  var usesEQ: Bool { style != .fade }

  private init(
    start: Double, cue: Double, duration: Double, ratio: Double = 1,
    earliest: Double, style: Style, section: Bool = false, steadyOutgoing: Bool = false
  ) {
    self.start = start
    self.cue = cue
    self.duration = duration
    self.style = style
    self.section = section
    // Move both decks to the geometric mean tempo. Leave a steady interval
    // for host-time scheduling. A late seek may leave no room for a ramp.
    let room = start - earliest - 0.8
    leadIn = !steadyOutgoing && room >= 2 && ratio != 1 ? min(6, room) : 0
    outgoingRate = leadIn > 0 ? 1 / sqrt(ratio) : 1
    self.ratio = ratio
  }

  func speed(at time: Double) -> Double {
    guard leadIn > 0 else { return 1 }
    let x = min(1, max(0, 1 + (time - start + 0.8) / leadIn))
    return 1 + (outgoingRate - 1) * x * x * (3 - 2 * x)
  }

  static func make(
    out: MixProfile?, into: MixProfile?, length: Double, nextLength: Double, earliest: Double = 0,
    steadyOutgoing: Bool = false
  ) -> Self {
    let limit = min(length, nextLength) / 3
    let fade = min(6, limit, max(0.05, length - earliest))
    let fallback = Self(
      start: length - fade, cue: 0, duration: fade, earliest: earliest, style: .fade)
    guard let out, let into else { return fallback }
    if let plan = sectionMix(
      out: out, into: into, length: length, nextLength: nextLength,
      earliest: earliest, steadyOutgoing: steadyOutgoing)
    {
      return plan
    }

    let a = out.edge
    let b = into.edge
    guard a.rms > 0, b.rms > 0, a.audible > earliest + 0.8, a.audible <= length + 0.05,
      b.audible < nextLength / 3
    else { return fallback }
    if let ratio = beatRatio(a, b), a.cue >= a.audible - 2.1, a.cue <= a.audible,
      b.cue >= b.audible, b.cue <= b.audible + 2.1
    {
      let blend = harmonic(a, b) && abs(log2(a.rms / b.rms)) < 0.85
      let bar = 240 / a.bpm
      let room = min(limit, a.cue - earliest, (nextLength / 2 - b.cue) / ratio)
      // Prefer complete four- or eight-bar phrases. Short songs and seeks
      // can still use fewer bars without truncating a beat.
      let reliable = min(a.confidence, b.confidence) >= 0.5 && abs(ratio - 1) <= 0.08
      let cap: Double = blend ? 18 : reliable ? 16 : 12
      for bars in [8, 4, 3, 2, 1] {
        let duration = Double(bars) * bar
        guard duration <= room, duration <= cap,
          bars != 1 || room < 4
        else { continue }
        let plan = Self(
          start: a.cue - duration, cue: b.cue, duration: duration, ratio: ratio,
          earliest: earliest, style: blend ? .blend : .exchange, steadyOutgoing: steadyOutgoing)
        if abs(plan.rate - 1) <= 0.11 { return plan }
      }
    }

    // For widely separated tempos, share one accent near the center of a
    // filtered blend. Move the anchors inward by whole beats to leave room
    // for both sides of the transition without cutting off the first attack.
    if var exit = a.accent, var entry = b.accent, a.confidence >= 0.30, b.confidence >= 0.30,
      a.bpm > 0, b.bpm > 0, abs(log2(a.rms / b.rms)) < 1.5
    {
      let half = min(4, limit / 2, (a.audible - earliest) / 2)
      let ratio = pivotRatio(a, b)
      let stepA = 60 / a.bpm
      let stepB = 60 / b.bpm
      exit -= max(0, ceil((exit + half - a.audible) / stepA)) * stepA
      entry += max(0, ceil((b.audible + half * ratio - entry) / stepB)) * stepB
      if half >= 2, exit - half >= earliest, entry + half * ratio < nextLength / 2 {
        return Self(
          start: exit - half, cue: entry - half * ratio, duration: 2 * half,
          ratio: ratio, earliest: earliest, style: .pivot, steadyOutgoing: steadyOutgoing)
      }
    }

    let density = min(1, max(0, (a.edgeRMS / a.rms + b.edgeRMS / b.rms) / 2))
    let duration = min(9 - 3 * density, limit, a.audible - earliest)
    return Self(
      start: a.audible - duration, cue: b.audible, duration: duration,
      earliest: earliest, style: .fade)
  }

  private static func harmonic(_ a: MixWindow, _ b: MixWindow) -> Bool {
    guard a.key > 0, b.key > 0 else { return false }
    let distance = abs((a.key - 1) % 12 - (b.key - 1) % 12)
    return distance == 0 || ((a.key > 12) == (b.key > 12) && (distance == 1 || distance == 11))
  }

  // Compare half/double time on a logarithmic scale so the choice is
  // symmetric when the queue order is reversed.
  private static func relativeTempo(_ a: MixWindow, _ b: MixWindow) -> Double {
    let octaves = log2(a.bpm / b.bpm)
    return exp2(octaves - octaves.rounded())
  }

  private static func beatRatio(_ a: MixWindow, _ b: MixWindow) -> Double? {
    guard a.bpm > 0, b.bpm > 0, a.confidence >= 0.3, b.confidence >= 0.3,
      a.rms > 0, b.rms > 0
    else { return nil }
    let ratio = relativeTempo(a, b)
    return max(ratio, 1 / ratio) <= 1.21 ? ratio : nil
  }

  private static func pivotRatio(_ a: MixWindow, _ b: MixWindow) -> Double {
    min(1.10, max(1 / 1.10, relativeTempo(a, b)))
  }

  private static func sectionMix(
    out: MixProfile, into: MixProfile, length: Double,
    nextLength: Double, earliest: Double, steadyOutgoing: Bool
  ) -> Self? {
    guard length >= 45, nextLength >= 30 else { return nil }
    var best: Self?
    var bestScore = -Double.infinity
    for a in out.sections where a.bpm > 0 && a.confidence >= 0.3 {
      // Prefer a genuine break. On steady tracks, consider a repeated
      // bar accent too, so the last loud section need not run to the end.
      var exits = [(time: Double, strength: Double, level: Double)]()
      if a.contrast >= 0.14 { exits.append((a.boundary, a.contrast, a.loudRMS)) }
      // A seek past halfway should not trigger an immediate early exit
      // on a steady beat. Still honor a real upcoming breakdown.
      if earliest < length / 2, let bar = a.barCue, a.confidence >= 0.4 {
        exits.append((bar, 0, a.rms))
      }
      for exit in exits {
        let fraction = exit.time / length
        guard (0.50...0.78).contains(fraction), exit.time - earliest >= 5 else { continue }
        for b in into.sections where b.bpm > 0 && b.confidence >= 0.3 {
          let matched = beatRatio(a, b).flatMap { speed -> Double? in
            let rate = steadyOutgoing ? speed : sqrt(speed)
            return abs(rate - 1) <= 0.11 ? speed : nil
          }
          let ratio = matched ?? pivotRatio(a, b)
          let style: Style = matched == nil ? .pivot : harmonic(a, b) ? .blend : .exchange
          var entries = [(time: Double, strength: Double, level: Double)]()
          if b.contrast >= 0.14 { entries.append((b.boundary, b.contrast, b.loudRMS)) }
          if let bar = b.barCue { entries.append((bar, 0, b.rms)) }
          for entry in entries {
            // For different tempos align a single accented handoff and
            // keep the competing drum patterns out of the foreground.
            let bar = 240 / a.bpm
            let room = min(exit.time - earliest, length - exit.time - 2,
                           (entry.time - into.edge.audible) / ratio,
                           (nextLength / 2 - entry.time) / ratio)
            let bars = style == .pivot ? [2, 1] : [4, 2]
            guard let count = bars.first(where: { Double($0) * bar <= min(room, 10) })
            else { continue }
            let half = Double(count) * bar
            guard half >= (style == .pivot ? 2.5 : 3) else { continue }
            let cue = entry.time - half * ratio
            guard cue >= into.edge.audible, cue <= min(36, nextLength / 3) else { continue }
            let imbalance = abs(log2(exit.level / entry.level))
            guard imbalance <= 1.6 else { continue }
            let plan = Self(
              start: exit.time - half, cue: cue, duration: 2 * half, ratio: ratio,
              earliest: earliest, style: style, section: true, steadyOutgoing: steadyOutgoing)
            guard abs(plan.rate - 1) <= 0.11 else { continue }
            let quality = exit.strength + entry.strength * 0.65 + min(a.confidence, b.confidence) * 0.2
            let fit = style == .blend ? 0.42 : style == .exchange ? 0.25 : 0
            let cost = abs(fraction - 0.65) + imbalance * 0.16 + cue / nextLength * 0.35
            let score = quality + fit + half * 0.035 - cost - abs(ratio - 1)
            if score > bestScore {
              bestScore = score
              best = plan
            }
          }
        }
      }
    }
    return best
  }
}
