import CAutoMix
import XCTest

final class AutoMixTests: XCTestCase {
  func testAudioRingWrapPauseAndSeek() throws {
    let stream = try XCTUnwrap(am_stream_create())
    defer { am_stream_destroy(stream) }
    let capacity = am_space(stream)
    var left = [Float](repeating: 0, count: 4096)
    var right = left
    am_play(stream, 1)
    // Deliberately misalign writes and reads across the circular boundary.
    var produced = 0
    for block in 0..<120 {
      while produced < (block + 1) * left.count {
        let source = (0..<4093).map { Float(produced + $0) }
        am_write(stream, source, source.map { -$0 }, Int32(source.count))
        produced += source.count
      }
      XCTAssertEqual(am_render(stream, &left, &right, 4096), 4096)
      let start = block * 4096
      XCTAssertTrue(left.enumerated().allSatisfy { $1 == Float(start + $0) })
      XCTAssertTrue(right.enumerated().allSatisfy { $1 == -Float(start + $0) })
    }
    am_play(stream, 0)
    let paused = am_position(stream)
    XCTAssertEqual(am_render(stream, &left, &right, 4096), 0)
    XCTAssertTrue(left.allSatisfy { $0 == 0 })
    XCTAssertEqual(am_position(stream), paused)
    am_reset(stream)
    XCTAssertEqual(am_space(stream), capacity)
    XCTAssertEqual(am_position(stream), 0)
    XCTAssertEqual(am_signal_buffers(stream), 0)
  }

  func testTempoGridAndKey() {
    for bpm in [90.0, 116, 120, 124, 128, 140] {
      var samples = [Float]()
      for i in 0..<(12000 * 16) {
        let t = Double(i) / 12000
        let beat = (t - 0.2).truncatingRemainder(dividingBy: 60 / bpm)
        let kick = beat < 0 ? 0 : 0.5 * exp(-20 * beat) * sin(2 * .pi * 80 * beat)
        let chord = sin(1643.85 * t) + sin(2071.1 * t) + sin(2463.0 * t)
        samples.append(Float(kick + 0.08 * chord))
      }
      let window = am_analyze(samples, Int32(samples.count), 12000, 1)
      XCTAssertEqual(window.bpm, bpm, accuracy: 0.2)
      XCTAssertEqual(window.phase, 0.2, accuracy: 0.02)
      XCTAssertEqual(window.camelot, 20)  // C major (8B)
      XCTAssertGreaterThan(window.rms, 0.05)
      XCTAssertLessThan(window.contrast, 0.25)
      XCTAssertGreaterThan(window.barCue, 0)
      let beat = (window.barCue - 0.2) * bpm / 60
      XCTAssertEqual(beat, beat.rounded(), accuracy: 0.05)
      if bpm == 120 {
        // A single missing kick must not be mistaken for a breakdown.
        for i in 96000..<102000 { samples[i] = 0 }
        XCTAssertLessThan(am_analyze(samples, Int32(samples.count), 12000, 0).contrast, 0.25)
        for i in 98400..<samples.count { samples[i] *= 0.22 }
        let section = am_analyze(samples, Int32(samples.count), 12000, 0)
        XCTAssertGreaterThan(section.contrast, 0.6)
        XCTAssertEqual(section.boundary, 8.2, accuracy: 0.55)
      }
    }
  }

  func testUnpitchedNoiseDoesNotSupplyABeatGrid() {
    var state: UInt32 = 42
    let samples = (0..<144000).map { _ -> Float in
      state = state &* 1_664_525 &+ 1_013_904_223
      return Float(state) / Float(UInt32.max) - 0.5
    }
    let window = am_analyze(samples, Int32(samples.count), 12000, 0)
    XCTAssertLessThan(window.confidence, 0.3)
  }

  func testEdgeDetectionIgnoresPaddingAndAnIsolatedClick() {
    var audio = [Float](repeating: 0, count: 96000)
    audio[120] = 0.6
    for i in 24000..<84000 { audio[i] = Float(sin(Double(i) * 0.15)) * 0.2 }
    XCTAssertEqual(am_analyze(audio, 96000, 12000, 1).audible, 2, accuracy: 0.1)
    XCTAssertEqual(am_analyze(audio, 96000, 12000, 0).audible, 7, accuracy: 0.1)
  }

  func testSilenceAndCrossfader() {
    let silence = [Float](repeating: 0, count: 60000)
    XCTAssertEqual(am_analyze(silence, 60000, 12000, 0).bpm, 0)
    for i in 0...100 {
      let t = Float(i) / 100
      let a = am_gain(t, 0, 1)
      let b = am_gain(t, 1, 1)
      XCTAssertEqual(a.gain * a.gain + b.gain * b.gain, 1, accuracy: 0.0001)
      XCTAssertLessThan(min(a.low, b.low), 0.2)
    }
    XCTAssertEqual(am_gain(1, 1, 1).low, 1)
    XCTAssertEqual(am_gain(0, 0, 1).low, 1)
    XCTAssertEqual(am_gain(0.5, 1, 0).low, 1)
  }
}
