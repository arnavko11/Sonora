import AVFoundation
import SonoraCore
import XCTest

@testable import SonoraKit

final class MixPlaybackTests: XCTestCase {
  // Write actual PCM files and import them via the same path as the library.
  private func write(
    _ bpm: Double, to url: URL, seconds: Int = 18, level: (Double) -> Float = { _ in 1 }
  ) throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let frames = AVAudioFrameCount(48000 * seconds)
    let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    pcm.frameLength = frames
    let samples = try XCTUnwrap(pcm.floatChannelData)[0]
    for i in 0..<Int(frames) {
      let t = Double(i) / 48000
      let beat = (t - 0.2).truncatingRemainder(dividingBy: 60 / bpm)
      let kick = beat < 0 ? 0 : 0.5 * exp(-20 * beat) * sin(2 * .pi * 80 * beat)
      let chord = sin(1643.85 * t) + sin(2071.1 * t) + sin(2463.0 * t)
      samples[i] = Float(kick + 0.08 * chord) * level(t)
    }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: pcm)
  }

  func testCacheAndFallback() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let analyzer = MixAnalyzer(directory: dir)
    let file = dir.appending(path: "a.wav")
    try write(120, to: file)
    let a = try await analyzer.analyze(file, intro: false)
    try FileManager.default.removeItem(at: file)
    let cached = try await analyzer.analyze(file, intro: false)
    XCTAssertEqual(a.edge.cue, cached.edge.cue)
    let other = dir.appending(path: "b.wav")
    try write(90, to: other)
    let b = try await analyzer.analyze(other, intro: true)
    let pivot = MixPlan.make(out: a, into: b, length: 18, nextLength: 18)
    XCTAssertEqual(pivot.style, .pivot)
    XCTAssertEqual(pivot.rate, 1)
    XCTAssertEqual(pivot.start + pivot.duration / 2, try XCTUnwrap(a.edge.accent), accuracy: 0.001)
    XCTAssertEqual(pivot.cue + pivot.duration / 2, try XCTUnwrap(b.edge.accent), accuracy: 0.001)

    let closer = dir.appending(path: "c.wav")
    try write(110, to: closer)
    let c = try await analyzer.analyze(closer, intro: true)
    let exchange = MixPlan.make(out: a, into: c, length: 18, nextLength: 18)
    XCTAssertEqual(exchange.style, .exchange)
    XCTAssertEqual(exchange.duration, 2, accuracy: 0.01)
    XCTAssertEqual(exchange.rate, 120.0 / 110, accuracy: 0.002)

    let quiet = dir.appending(path: "padding.wav")
    try write(90, to: quiet) { time in time >= 2 && time < 15 ? 1 : 0 }
    let padded = try await analyzer.analyze(quiet, intro: true)
    let paddedEnd = try await analyzer.analyze(quiet, intro: false)
    let trimmed = MixPlan.make(out: paddedEnd, into: padded, length: 18, nextLength: 18)
    XCTAssertGreaterThan(trimmed.cue, 1.8)
    XCTAssertLessThan(trimmed.start + trimmed.duration, 15.2)
    let fallback = MixPlan.make(out: a, into: nil, length: 18, nextLength: 18)
    XCTAssertEqual(fallback.style, .fade)
    XCTAssertEqual(fallback.rate, 1)
    XCTAssertEqual(fallback.start, 15)
  }

  @MainActor func testLivePivotBetweenDifferentTempos() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    let first = dir.appending(path: "a.wav")
    let second = dir.appending(path: "b.wav")
    try write(120, to: first)
    try write(90, to: second)
    let a = try await store.install(first)
    let b = try await store.install(second)
    let player = Player(store, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
    defer { player.pause() }
    player.autoMix = true
    player.play([a, b], at: a.id)
    player.seek(13)
    let mix = try XCTUnwrap(player.mix)
    var overlapped = false
    for _ in 0..<150 {
      try await Task.sleep(for: .milliseconds(50))
      if player.queue.index == 1 { break }
      if mix.active && mix.incoming.volume > 0.1 && mix.incoming.volume < 0.95 {
        overlapped = true
        XCTAssertEqual(mix.incoming.rate, 1)
      }
    }
    let plan = try XCTUnwrap(mix.plan)
    XCTAssertEqual(plan.style, .pivot)
    XCTAssertTrue(overlapped)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertEqual(player.song?.id, b.id)
    XCTAssertEqual(player.position, plan.cue + plan.duration, accuracy: 0.5)
  }

  @MainActor func testMidSongBreakMeetsPickup() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    let first = dir.appending(path: "break.wav")
    let second = dir.appending(path: "lift.wav")
    try write(120, to: first, seconds: 64) { $0 < 36.2 ? 1 : 0.22 }
    try write(124, to: second, seconds: 64) { $0 < 0.2 + 16 * 60.0 / 124 ? 0.22 : 1 }
    let a = try await store.install(first)
    let b = try await store.install(second)
    let out = try await MixAnalyzer.shared.analyze(store.file(a), intro: false)
    let into = try await MixAnalyzer.shared.analyze(store.file(b), intro: true)
    let plan = MixPlan.make(out: out, into: into, length: a.duration, nextLength: b.duration)
    XCTAssertTrue(plan.section)
    XCTAssertEqual(plan.start, 34.2, accuracy: 0.1)
    XCTAssertEqual(plan.cue, 0.2 + 12 * 60.0 / 124, accuracy: 0.1)
    XCTAssertFalse(
      MixPlan.make(out: out, into: into, length: 64, nextLength: 64, earliest: 36).section)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    let player = Player(store, defaults: defaults)
    defer { player.pause() }
    player.autoMix = true
    player.play([a, b], at: a.id)
    player.seek(31)
    let mix = try XCTUnwrap(player.mix)
    var sawOverlap = false
    var lastOutgoing = 0.0
    for _ in 0..<140 {
      try await Task.sleep(for: .milliseconds(100))
      if player.queue.index == 1 { break }
      lastOutgoing = player.position
      if mix.active && mix.incoming.volume > 0.1 && mix.incoming.volume < 0.95 {
        sawOverlap = true
      }
    }
    XCTAssertTrue(sawOverlap)
    XCTAssertEqual(lastOutgoing, 38.2, accuracy: 0.7)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertEqual(player.song?.id, b.id)
    XCTAssertEqual(player.position, plan.cue + plan.duration * plan.rate, accuracy: 0.6)
    print(
      "AutoMix last outgoing position \(lastOutgoing) of \(a.duration)s, incoming at \(player.position)s"
    )
  }

  @MainActor func testLiveOverlapAndHandoff() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    var songs = [Song]()
    for bpm in [120.0, 124] {
      let file = dir.appending(path: "song-\(bpm).wav")
      try write(bpm, to: file)
      songs.append(try await store.install(file))
    }
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    let player = Player(store, defaults: defaults)
    defer { player.pause() }
    XCTAssertFalse(player.autoMix)
    player.autoMix = true
    XCTAssertTrue(defaults.bool(forKey: "autoMix"))
    player.play(songs, at: songs[0].id)
    player.queue.mode = .one
    XCTAssertNil(player.mix)
    player.queue.mode = .off
    player.seek(11)
    let mix = try XCTUnwrap(player.mix)
    var overlap = false
    for _ in 0..<160 {
      try await Task.sleep(for: .milliseconds(100))
      if player.queue.index == 1 { break }
      if mix.active, mix.incoming.volume > 0.15, mix.incoming.volume < 0.95,
        mix.incoming.currentTime().seconds > 0.5
      {
        overlap = true
        XCTAssertEqual(mix.incoming.rate, Float(120.0 / 124), accuracy: 0.002)
        XCTAssertNotNil(
          mix.incoming.currentItem?.audioMix?.inputParameters.first?.audioTapProcessor)
        player.pause()
        XCTAssertEqual(mix.incoming.rate, 0)
        player.resume()
        break
      }
    }
    XCTAssertTrue(overlap)
    XCTAssertEqual(
      mix.plan?.matched, true, "Unexpected transition: \(String(describing: mix.plan))")
    for _ in 0..<100 where player.queue.index == 0 {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(player.song?.id, songs[1].id)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertGreaterThan(player.position, 1.5)
    XCTAssertEqual(player.queue.ids, songs.map(\.id))
    let start = player.position
    var intermediate = false
    for _ in 0..<90 where mix.incoming.rate < 0.99999 {
      if (0.973...0.995).contains(mix.incoming.rate) { intermediate = true }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(intermediate)
    XCTAssertGreaterThan(player.position, start + 4)
    XCTAssertEqual(mix.incoming.rate, 1, accuracy: 0.0001)
    player.step(-1)
    XCTAssertEqual(player.queue.index, 0)
    // With less than a bar left, use a plain fade. Scrubbing during
    // that fade must stop the standby player and restore normal gain.
    player.seek(16.3)
    let late = try XCTUnwrap(player.mix)
    for _ in 0..<40 {
      try await Task.sleep(for: .milliseconds(50))
      if late.active && late.incoming.volume > 0 { break }
    }
    XCTAssertEqual(late.plan?.matched, false)
    XCTAssertEqual(late.incoming.rate, 1)
    player.seek(2)
    XCTAssertFalse(late.active)
    XCTAssertEqual(late.incoming.rate, 0)
    XCTAssertEqual(player.queue.index, 0)
    player.autoMix = false
    XCTAssertNil(player.mix)
  }
}
