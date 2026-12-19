import AVFoundation
import SonoraCore
import XCTest

@testable import SonoraKit

final class MixPlaybackTests: XCTestCase {
  // Write actual PCM files and import them via the same path as the library.
  private func write(_ bpm: Double, to url: URL) throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let frames: AVAudioFrameCount = 48000 * 18
    let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    pcm.frameLength = frames
    let samples = try XCTUnwrap(pcm.floatChannelData)[0]
    for i in 0..<Int(frames) {
      let t = Double(i) / 48000
      let beat = (t - 0.2).truncatingRemainder(dividingBy: 60 / bpm)
      let kick = beat < 0 ? 0 : 0.5 * exp(-20 * beat) * sin(2 * .pi * 80 * beat)
      let chord = sin(1643.85 * t) + sin(2071.1 * t) + sin(2463.0 * t)
      samples[i] = Float(kick + 0.08 * chord)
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
    XCTAssertEqual(a.cue, cached.cue)
    let other = dir.appending(path: "b.wav")
    try write(90, to: other)
    let b = try await analyzer.analyze(other, intro: true)
    for input in [b, nil] {
      let plan = MixPlan.make(out: a, into: input, length: 18, nextLength: 18)
      XCTAssertFalse(plan.matched)
      XCTAssertEqual(plan.rate, 1)
      XCTAssertEqual(plan.start, 15)
    }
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
