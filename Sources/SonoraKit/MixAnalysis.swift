import AVFoundation
import CAutoMix
import SonoraCore

struct MixWindow: Codable, Sendable {
  let bpm, phase, confidence, rms, cue: Double
  let boundary, contrast, loudRMS: Double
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

  init(directory: URL = URL.cachesDirectory.appending(path: "Sonora/AutoMix-v2")) {
    self.directory = directory
  }

  func analyze(_ url: URL, intro: Bool) throws -> MixProfile {
    try Task.checkCancellation()
    let cache = directory.appending(path: url.lastPathComponent + (intro ? ".in" : ".out"))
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
    let profile = MixProfile(edge: edge, sections: sections.filter { $0.contrast > 0 })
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
  let start, cue, duration, rate: Double
  let matched: Bool
  var section = false

  static func make(
    out: MixProfile?, into: MixProfile?, length: Double, nextLength: Double, earliest: Double = 0
  ) -> Self {
    let limit = min(length, nextLength) / 3
    let fade = min(3, limit, max(0.05, length - earliest))
    let fallback = Self(start: length - fade, cue: 0, duration: fade, rate: 1, matched: false)
    guard let out, let into else { return fallback }
    if let plan = sectionMix(
      out: out, into: into, length: length, nextLength: nextLength,
      earliest: earliest)
    {
      return plan
    }
    let a = out.edge
    let b = into.edge
    guard let rate = compatibleRate(a, b) else { return fallback }
    let distance = abs((a.key - 1) % 12 - (b.key - 1) % 12)
    let balanced = abs(log2(a.rms / b.rms)) < 0.75
    let beats = balanced && distance == 0 ? 16 : 8
    let beat = 60 / a.bpm
    let bars = min(Double(beats / 4), floor(min(10, limit, a.cue - earliest) / (4 * beat)))
    let duration = bars * 4 * beat
    guard duration >= 1, a.cue <= length + 0.05, a.cue >= length - 2.2,
      b.cue >= 0, b.cue <= 2, b.cue + duration * rate < nextLength / 2,
      a.cue - duration > 0
    else { return fallback }
    return Self(start: a.cue - duration, cue: b.cue, duration: duration, rate: rate, matched: true)
  }

  private static func compatibleRate(_ a: MixWindow, _ b: MixWindow) -> Double? {
    guard a.bpm > 0, b.bpm > 0,
      a.confidence >= 0.3, b.confidence >= 0.3, a.key > 0, b.key > 0,
      a.rms > 0, b.rms > 0
    else { return nil }
    let distance = abs((a.key - 1) % 12 - (b.key - 1) % 12)
    let sameMode = (a.key > 12) == (b.key > 12)
    // Detectors can count the same pulse in half-time or double-time.
    var rate = a.bpm / b.bpm
    if rate > 1.8 { rate /= 2 }
    if rate < 0.55 { rate *= 2 }
    guard distance == 0 || (sameMode && (distance == 1 || distance == 11)),
      abs(rate - 1) <= 0.065
    else { return nil }

    return rate
  }

  // Center the bass swap on a sustained breakdown. Prefer a complementary
  // lift in the new track. A strong exit can also meet a steady first beat.
  private static func sectionMix(
    out: MixProfile, into: MixProfile, length: Double,
    nextLength: Double, earliest: Double
  ) -> Self? {
    guard length >= 45, nextLength >= 30 else { return nil }
    var best: Self?
    var bestScore = -Double.infinity
    for a in out.sections where a.contrast >= 0.25 && a.confidence >= 0.35 {
      let bar = 240 / a.bpm
      let start = a.boundary - bar
      guard a.boundary >= length * 0.5, a.boundary + bar <= length - 5,
        start >= earliest
      else { continue }
      for (i, b) in ([into.edge] + into.sections).enumerated() {
        guard let rate = compatibleRate(a, b), b.confidence >= 0.35 else { continue }
        let pickup = b.boundary - bar * rate
        let lift = i != 0
        if lift {
          guard b.contrast >= 0.2, pickup >= 0, pickup <= min(32, nextLength / 3) else { continue }
        } else if a.contrast < 0.36 {
          continue
        }
        let cue = lift ? pickup : b.cue
        let imbalance = abs(log2(a.loudRMS / (lift ? b.loudRMS : b.rms)))
        guard imbalance < 1, cue + 2 * bar * rate < nextLength / 2 else { continue }
        // Penalize large speed/level changes and unnecessary skipped music.
        let quality = a.contrast + (lift ? b.contrast * 0.6 : 0)
        let cost = abs(rate - 1) * 2 + imbalance * 0.15 + cue / nextLength * 0.25
        let score = quality - cost + a.boundary / length * 0.15
        if score > bestScore {
          bestScore = score
          best = Self(
            start: start, cue: cue, duration: 2 * bar, rate: rate, matched: true, section: true)
        }
      }
    }
    return best
  }
}
