import AVFoundation
import CAutoMix
import SonoraCore

struct MixWindow: Codable, Sendable {
  let bpm, phase, confidence, rms, cue: Double
  let key: Int

  init(_ result: AMWindow, offset: Double) {
    bpm = result.bpm
    phase = offset + result.phase
    confidence = result.confidence
    rms = result.rms
    cue = offset + result.cue
    key = Int(result.camelot)
  }
}

// Serialize file reads across skips. Only the two edges used by the current
// pair are decoded. Song IDs are hashes of the audio file, independent of tags.
actor MixAnalyzer {
  static let shared = MixAnalyzer()
  let directory: URL

  init(directory: URL = URL.cachesDirectory.appending(path: "Sonora/AutoMix-v1")) {
    self.directory = directory
  }

  func analyze(_ url: URL, intro: Bool) throws -> MixWindow {
    try Task.checkCancellation()
    let cache = directory.appending(path: url.lastPathComponent + (intro ? ".in" : ".out"))
    if let data = try? Data(contentsOf: cache),
      let saved = try? JSONDecoder().decode(MixWindow.self, from: data)
    {
      return saved
    }

    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    let rate = format.sampleRate
    guard rate >= 4000, rate <= 384000, file.length > 0,
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let channels = buffer.floatChannelData
    else { throw Problem.invalid }
    let frames = min(file.length, AVAudioFramePosition(rate * 24))
    let start = intro ? 0 : file.length - frames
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
    let window = MixWindow(result, offset: Double(start) / rate)
    try Task.checkCancellation()
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? JSONEncoder().encode(window).write(to: cache, options: .atomic)
    return window
  }
}

struct MixPlan: Sendable {
  let start, cue, duration, rate: Double
  let matched: Bool

  static func make(
    out: MixWindow?, into: MixWindow?, length: Double, nextLength: Double, earliest: Double = 0
  ) -> Self {
    let limit = min(length, nextLength) / 3
    let fade = min(3, limit, max(0.05, length - earliest))
    let fallback = Self(start: length - fade, cue: 0, duration: fade, rate: 1, matched: false)
    guard let a = out, let b = into, a.bpm > 0, b.bpm > 0,
      a.confidence >= 0.3, b.confidence >= 0.3, a.key > 0, b.key > 0,
      a.rms > 0, b.rms > 0
    else { return fallback }
    let distance = abs((a.key - 1) % 12 - (b.key - 1) % 12)
    let sameMode = (a.key > 12) == (b.key > 12)
    // Detectors can count the same pulse in half-time or double-time.
    var rate = a.bpm / b.bpm
    if rate > 1.8 { rate /= 2 }
    if rate < 0.55 { rate *= 2 }
    guard distance == 0 || (sameMode && (distance == 1 || distance == 11)),
      abs(rate - 1) <= 0.065
    else { return fallback }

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
}
