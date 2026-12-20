import AVFoundation
import SonoraCore
import XCTest

@testable import SonoraKit

final class MixPlaybackTests: XCTestCase {
  // Write actual PCM files and import them via the same path as the library.
  private func write(
    _ bpm: Double, to url: URL, seconds: Int = 18, minorRoot: Double? = nil,
    level: (Double) -> Float = { _ in 1 }
  ) throws {
    let compressed = url.pathExtension == "m4a"
    let rate = compressed ? 44100.0 : 48000.0
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: compressed ? 2 : 1))
    let frames = AVAudioFrameCount(Int(rate) * seconds)
    let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    pcm.frameLength = frames
    let samples = try XCTUnwrap(pcm.floatChannelData)[0]
    let root = (minorRoot ?? 0) * 2 * Double.pi
    let third = root * exp2(3.0 / 12)
    let fifth = root * exp2(7.0 / 12)
    for i in 0..<Int(frames) {
      let t = Double(i) / rate
      let beat = (t - 0.2).truncatingRemainder(dividingBy: 60 / bpm)
      let kick = beat < 0 ? 0 : 0.5 * exp(-20 * beat) * sin(2 * .pi * 80 * beat)
      let chord =
        minorRoot == nil
        ? sin(1643.85 * t) + sin(2071.1 * t) + sin(2463.0 * t)
        : sin(root * t) + sin(third * t) + sin(fifth * t)
      samples[i] = Float(kick + 0.08 * chord) * level(t)
    }
    if compressed {
      pcm.floatChannelData![1].update(from: samples, count: Int(frames))
      let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192000]
      try AVAudioFile(forWriting: url, settings: settings).write(from: pcm)
    } else {
      try AVAudioFile(forWriting: url, settings: format.settings).write(from: pcm)
    }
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
    XCTAssertGreaterThan(pivot.overlap, 5)
    // The chosen hits may move by whole beats so each side has room.
    let aBeats = (try XCTUnwrap(a.edge.accent) - pivot.start - pivot.duration / 2) * a.edge.bpm / 60
    let bBeats =
      (pivot.cue + pivot.duration * pivot.ratio / 2 - (try XCTUnwrap(b.edge.accent))) * b.edge.bpm
      / 60
    XCTAssertEqual(aBeats, aBeats.rounded(), accuracy: 0.001)
    XCTAssertEqual(bBeats, bBeats.rounded(), accuracy: 0.001)

    let closer = dir.appending(path: "c.wav")
    try write(110, to: closer)
    let c = try await analyzer.analyze(closer, intro: true)
    let exchange = MixPlan.make(out: a, into: c, length: 18, nextLength: 18)
    XCTAssertTrue(exchange.matched)
    XCTAssertGreaterThan(exchange.overlap, 5)
    XCTAssertLessThan(exchange.outgoingRate, 1)
    XCTAssertGreaterThan(exchange.rate, 1)
    XCTAssertEqual(exchange.outgoingRate * 120, exchange.rate * 110, accuracy: 0.1)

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
    XCTAssertEqual(fallback.start, 12)
  }

  @MainActor func testNoDoubleFadeAtBassAndVocalExchange() {
    for style in [MixPlan.Style.exchange, .pivot] {
      for step in 0...100 {
        let (a, b) = AutoMix.gains(at: Float(step) / 100, style: style)
        for (left, right) in [(a.low, b.low), (a.mid, b.mid)] {
          let x = left * a.gain
          let y = right * b.gain
          XCTAssertEqual(x * x + y * y, 1, accuracy: 0.001)
        }
      }
    }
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
    player.seek(5)
    let mix = try XCTUnwrap(player.mix)
    var overlapped = false
    var sawRamp = false
    for _ in 0..<360 {
      try await Task.sleep(for: .milliseconds(50))
      if player.queue.index == 1 { break }
      if !mix.active && (0.96...0.99).contains(mix.outgoingSpeed) { sawRamp = true }
      if mix.active && mix.incoming.volume > 0.1 && mix.incoming.volume < 0.95 {
        overlapped = true
        XCTAssertGreaterThan(mix.incoming.rate, 1)
        XCTAssertLessThan(mix.outgoingSpeed, 1)
      }
    }
    let plan = try XCTUnwrap(mix.plan)
    XCTAssertEqual(plan.style, .pivot)
    XCTAssertTrue(overlapped)
    XCTAssertTrue(sawRamp)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertEqual(player.song?.id, b.id)
    XCTAssertEqual(player.position, plan.cue + plan.duration * plan.ratio, accuracy: 0.5)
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
    XCTAssertGreaterThan(plan.overlap, 10)
    XCTAssertEqual(plan.start + plan.duration / 2, 36.2, accuracy: 0.1)
    XCTAssertEqual(plan.cue + plan.duration * plan.ratio / 2, 0.2 + 16 * 60.0 / 124, accuracy: 0.1)
    XCTAssertFalse(
      MixPlan.make(out: out, into: into, length: 64, nextLength: 64, earliest: 36).section)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    let player = Player(store, defaults: defaults)
    defer { player.pause() }
    player.autoMix = true
    player.play([a, b], at: a.id)
    player.seek(23)
    let mix = try XCTUnwrap(player.mix)
    var sawOverlap = false
    var lastOutgoing = 0.0
    var samples = 0
    var maxDrift = 0.0
    for _ in 0..<290 {
      try await Task.sleep(for: .milliseconds(100))
      if player.queue.index == 1 { break }
      lastOutgoing = player.position
      if mix.active && mix.incoming.volume > 0.1 && mix.incoming.volume < 0.95 {
        sawOverlap = true
        let expected = plan.cue + (mix.outgoingTime - plan.start) * plan.ratio
        maxDrift = max(maxDrift, abs(mix.incoming.seconds - expected))
        samples += 1
        XCTAssertEqual(mix.outgoingSpeed * 120, mix.incoming.rate * 124, accuracy: 0.15)
      }
    }
    XCTAssertTrue(sawOverlap)
    XCTAssertGreaterThan(samples, 55)
    XCTAssertLessThan(maxDrift, 0.10)
    XCTAssertEqual(lastOutgoing, plan.start + plan.duration, accuracy: 0.7)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertEqual(player.song?.id, b.id)
    XCTAssertEqual(player.position, plan.cue + plan.duration * plan.ratio, accuracy: 0.6)
    print(
      "AutoMix overlap \(plan.overlap)s, max drift \(maxDrift)s, last outgoing position \(lastOutgoing) of \(a.duration)s, incoming at \(player.position)s"
    )
  }

  // Steady G minor and B-flat minor triads with kicks. Different keys
  // should change the EQ strategy without forcing a one-bar cut.
  @MainActor func testLiveEightBarExchangeAcrossKeys() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    let first = dir.appending(path: "g-minor.wav")
    let second = dir.appending(path: "bb-minor.wav")
    try write(137, to: first, seconds: 64, minorRoot: 196)
    try write(132, to: second, seconds: 64, minorRoot: 233.082)
    let a = try await store.install(first)
    let b = try await store.install(second)
    let out = try await MixAnalyzer.shared.analyze(store.file(a), intro: false)
    let into = try await MixAnalyzer.shared.analyze(store.file(b), intro: true)
    XCTAssertEqual(out.edge.key, 6)
    XCTAssertEqual(into.edge.key, 3)
    let player = Player(store, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
    defer { player.pause() }
    player.autoMix = true
    player.play([a, b], at: a.id)
    player.seek(27)
    let mix = try XCTUnwrap(player.mix)
    var maxDrift = 0.0
    var overlapStart: Date?
    var buffers: UInt64 = 0
    var lastSignal = Date()
    var longestGap = 0.0
    for _ in 0..<300 {
      try await Task.sleep(for: .milliseconds(100))
      if player.queue.index == 1 { break }
      // Count non-silent PCM buffers on the louder player, including
      // the tempo lead-in. Playback clocks alone can advance in silence.
      let signal = mix.outgoingVolume >= mix.incoming.volume
        ? mix.outgoingSignalBuffers : mix.incomingSignalBuffers
      if signal != buffers || mix.plan == nil {
        buffers = signal
        lastSignal = Date()
      }
      longestGap = max(longestGap, Date().timeIntervalSince(lastSignal))
      guard let plan = mix.plan, mix.active, mix.incoming.volume > 0.02 else { continue }
      if overlapStart == nil { overlapStart = Date() }
      let error =
        mix.incoming.seconds - plan.cue - (mix.outgoingTime - plan.start) * plan.ratio
      maxDrift = max(maxDrift, abs(error))
      XCTAssertEqual(mix.outgoingSpeed * 137, 134.48, accuracy: 0.1)
      XCTAssertEqual(mix.incoming.rate * 132, 134.48, accuracy: 0.1)
    }
    let elapsed = Date().timeIntervalSince(try XCTUnwrap(overlapStart))
    let plan = try XCTUnwrap(mix.plan)
    XCTAssertLessThan(longestGap, 1.5)
    print("AutoMix longest interval without new non-silent PCM buffers \(longestGap)s")
    XCTAssertEqual(plan.style, .exchange)
    XCTAssertTrue(plan.section)
    XCTAssertLessThan(plan.start + plan.duration, a.duration - 6)
    print("AutoMix steady track handoff at \(plan.start + plan.duration)s of \(a.duration)s")
    XCTAssertEqual(plan.duration * out.edge.bpm / 60, 32, accuracy: 0.01)
    XCTAssertEqual(elapsed, plan.overlap, accuracy: 0.8)
    XCTAssertLessThan(maxDrift, 0.10)
    XCTAssertTrue(mix.renderedEQ)
    XCTAssertEqual(player.song?.id, b.id)
    print("AutoMix 137 to 132 BPM, observed overlap \(elapsed)s, max drift \(maxDrift)s")
  }

  @MainActor func testQueueEditsDuringStartupKeepAudioFlowing() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    var songs = [Song]()
    for bpm in [120.0, 124, 128] {
      let url = dir.appending(path: "queue-\(bpm).wav")
      try write(bpm, to: url)
      songs.append(try await store.install(url))
    }
    let player = Player(store, defaults: defaults)
    defer { player.pause() }
    player.autoMix = true
    player.play(songs, at: songs[0].id)
    let first = try XCTUnwrap(player.mix)
    for _ in 0..<100 where first.outgoingTime < 0.1 || first.outgoingSignalBuffers == 0 {
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTAssertGreaterThan(first.outgoingSignalBuffers, 0)
    let start = first.outgoingTime
    var buffers = first.outgoingSignalBuffers
    var last = Date()
    var longest = 0.0
    for tick in 0..<80 {
      if tick == 10 {
        player.moveUpcoming([1], to: 0)
        XCTAssertEqual(player.mix?.id, songs[2].id)
      }
      if tick == 35 {
        player.removeUpcoming([0])
        XCTAssertEqual(player.mix?.id, songs[1].id)
      }
      try await Task.sleep(for: .milliseconds(50))
      let count = first.outgoingSignalBuffers
      XCTAssertGreaterThanOrEqual(count, buffers)
      longest = max(longest, Date().timeIntervalSince(last))
      if count > buffers { last = Date() }
      buffers = count
    }
    XCTAssertNotNil(player.mix?.plan)
    XCTAssertEqual(player.song?.id, songs[0].id)
    XCTAssertGreaterThan(first.outgoingTime - start, 3.6)
    XCTAssertLessThan(longest, 0.6)
    print("AutoMix startup and queue edits, longest PCM buffer interval \(longest)s")
  }

  @MainActor func testSecondTrackKeepsRenderingWhenThirdIsPrepared() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    var songs = [Song]()
    for bpm in [90.0, 120, 124] {
      let url = dir.appending(path: "handoff-\(bpm).wav")
      try write(bpm, to: url)
      songs.append(try await store.install(url))
    }
    let player = Player(store, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
    defer { player.pause() }
    player.autoMix = true
    player.play(songs, at: songs[0].id)
    // Force a plain first fade. The next pair needs EQ, so attaching it
    // after promotion would rebuild the audio path during song two.
    player.seek(15.8)
    let first = try XCTUnwrap(player.mix)
    for _ in 0..<80 where player.queue.index == 0 {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(first.plan?.usesEQ, false)
    XCTAssertEqual(player.queue.index, 1)
    let second = try XCTUnwrap(player.mix)
    XCTAssertEqual(second.id, songs[2].id)
    let start = second.outgoingTime
    var count = second.outgoingSignalBuffers
    XCTAssertGreaterThan(count, 0)
    var last = Date()
    var longest = 0.0
    for _ in 0..<80 {
      try await Task.sleep(for: .milliseconds(50))
      let next = second.outgoingSignalBuffers
      XCTAssertGreaterThanOrEqual(first.incomingSignalBuffers, next)
      XCTAssertGreaterThanOrEqual(next, count)
      longest = max(longest, Date().timeIntervalSince(last))
      if next > count { last = Date() }
      count = next
    }
    XCTAssertEqual(second.plan?.usesEQ, true)
    XCTAssertGreaterThan(second.outgoingTime - start, 3.6)
    XCTAssertLessThan(longest, 0.6)
    print("AutoMix song two, longest PCM buffer interval \(longest)s")
  }

  @MainActor func testMixerOutputThroughTempoRecovery() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    var songs = [Song]()
    for bpm in [120.0, 124, 128] {
      let ext = bpm == 124 ? "m4a" : "wav"
      let url = dir.appending(path: "continuous-\(bpm).\(ext)")
      try write(bpm, to: url, seconds: bpm == 124 ? 32 : 18)
      songs.append(try await store.install(url))
    }
    let player = Player(store, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
    player.autoMix = true
    let mixer = player.output.graph.mainMixerNode
    let meter = OutputMeter()
    mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in meter.record(buffer) }
    defer {
      player.pause()
      mixer.removeTap(onBus: 0)
    }
    player.play(songs, at: songs[0].id)
    player.seek(11)
    let first = try XCTUnwrap(player.mix)
    for _ in 0..<120 where player.queue.index == 0 {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(player.queue.index, 1)
    XCTAssertEqual(first.plan?.matched, true)
    XCTAssertLessThan(first.incoming.rate, 0.99)
    let handoff = meter.result
    XCTAssertGreaterThan(handoff.seconds, 5)
    try await Task.sleep(for: .seconds(7))
    let result = meter.result
    XCTAssertEqual(first.incoming.rate, 1, accuracy: 0.001)
    XCTAssertEqual(player.queue.index, 1)
    XCTAssertGreaterThan(result.seconds - handoff.seconds, 6.4)
    XCTAssertLessThan(result.silence, 0.04)
    print("AutoMix mixer output \(result.seconds)s, longest silent run \(result.silence)s")
  }

  @MainActor func testBluetoothMixKeepsPlayingWhenIncomingStalls() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store(directory: dir, memory: true)
    let first = dir.appending(path: "first.wav")
    let second = dir.appending(path: "second.wav")
    try write(120, to: first)
    try write(124, to: second)
    let a = try await store.install(first)
    let b = try await store.install(second)
    let output = AudioOutput()
    try output.start()
    defer { output.graph.stop() }
    let outgoing = output.first
    let mix = AutoMix(
      outgoing: outgoing, incoming: output.second, from: store.file(a), to: store.file(b), song: a, next: b,
      volume: 0.8, position: 0, steadyOutgoing: true
    ) { XCTFail("Promoted a stalled player") }
    defer { mix.cancel(); outgoing.pause() }
    for _ in 0..<100 where mix.plan == nil { try await Task.sleep(for: .milliseconds(50)) }
    let plan = try XCTUnwrap(mix.plan)
    XCTAssertTrue(plan.matched)
    XCTAssertEqual(plan.outgoingRate, 1)
    XCTAssertEqual(plan.rate, 120.0 / 124, accuracy: 0.002)
    outgoing.load(store.file(a), at: plan.start - 2)
    outgoing.rate = 1
    for _ in 0..<120 {
      try await Task.sleep(for: .milliseconds(50))
      mix.tick(mix.outgoingTime)
      XCTAssertEqual(outgoing.rate, 1)
      if mix.incoming.volume > 0.15 { break }
    }
    XCTAssertTrue(mix.canPromote)
    XCTAssertGreaterThan(mix.incomingSignalBuffers, 0)
    let before = mix.outgoingSignalBuffers
    let time = mix.outgoingTime
    mix.incoming.pause()
    try await Task.sleep(for: .seconds(2))
    XCTAssertFalse(mix.canPromote)
    XCTAssertFalse(mix.active)
    XCTAssertEqual(outgoing.volume, 0.8, accuracy: 0.001)
    XCTAssertGreaterThan(mix.outgoingTime, time + 1.5)
    XCTAssertGreaterThan(mix.outgoingSignalBuffers, before)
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
        mix.incoming.seconds > 0.5
      {
        overlap = true
        XCTAssertEqual(mix.incoming.rate, Float(120.0 / 124), accuracy: 0.002)
        XCTAssertTrue(mix.incoming.pitch.engine === player.output.graph)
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

// Observe actual samples downstream of both pitch units, EQ and gains.
private final class OutputMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var frames = 0, quiet = 0, longest = 0
  private var rate = 48000.0
  func record(_ buffer: AVAudioPCMBuffer) {
    guard let samples = buffer.floatChannelData?[0] else { return }
    lock.lock()
    defer { lock.unlock() }
    rate = buffer.format.sampleRate
    for i in 0..<Int(buffer.frameLength) {
      if abs(samples[i]) < 0.00001 {
        if frames == 0 { continue }
        quiet += 1
        longest = max(longest, quiet)
      } else { quiet = 0 }
      frames += 1
    }
  }
  var result: (seconds: Double, silence: Double) {
    lock.lock()
    defer { lock.unlock() }
    return (Double(frames) / rate, Double(longest) / rate)
  }
}
