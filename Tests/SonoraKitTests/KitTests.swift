import AVFoundation
import SonoraCore
import XCTest

@testable import SonoraKit

final class KitTests: XCTestCase {
  #if os(iOS)
    func testFastFlicksAndAccidentalDrags() {
      func flick(_ x: CGFloat, _ y: CGFloat, _ projectedX: CGFloat, _ projectedY: CGFloat) -> PlayerFlick {
        PlayerFlick.resolve(CGSize(width: x, height: y),
                            projected: CGSize(width: projectedX, height: projectedY))
      }
      XCTAssertEqual(flick(-16, 3, -92, 9), .step(1))
      XCTAssertEqual(flick(17, -1, 93, 1), .step(-1))
      XCTAssertEqual(flick(4, -22, 9, -80), .expand)
      XCTAssertEqual(flick(1, 20, 8, 130), .collapse)
      XCTAssertEqual(flick(18, 17, 100, 98), .none)
      XCTAssertEqual(flick(16, 0, -80, 0), .none)
      XCTAssertEqual(flick(17, 2, 19, 2), .none)
    }
  #endif

  @MainActor func testRapidQueueStepsAndHistory() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(directory: root, memory: true)
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
    var tracks: [Song] = []
    for i in 1...3 {
      let url = root.appending(path: "tone-\(i).wav")
      let frames = AVAudioFrameCount(44100 * i)
      let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
      buffer.frameLength = frames
      try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
      tracks.append(try await store.install(url))
    }
    let player = Player(store, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    player.play(tracks, at: tracks[0].id)
    for delta in [1, 1, -1, 1] { player.step(delta) }
    XCTAssertEqual(player.song?.id, tracks[2].id)
    XCTAssertTrue(player.playing)
    XCTAssertTrue(store.songs.allSatisfy { $0.plays == 0 })
    player.pause()
    XCTAssertEqual(tracks.map { store.library.songs[$0.id]?.plays ?? 0 }, [1, 2, 2])
  }

  @MainActor func testIngestionPlaybackAndDeletion() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(directory: root, memory: true)
    let url = root.appending(path: "tone.wav")
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
    buffer.frameLength = 44100
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    let song = try await store.install(url)
    _ = try await store.install(url)
    XCTAssertEqual(store.songs.count, 1)
    XCTAssertEqual(song.title, "tone")
    XCTAssertTrue(store.lyricsState.isEmpty)
    try FileManager.default.removeItem(at: url)
    XCTAssertEqual(try Media.hash(store.file(song)), song.id)
    let player = Player(store, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    player.play([song], at: song.id)
    XCTAssertTrue(player.playing)
    player.pause()
    XCTAssertEqual(try AVAudioFile(forReading: store.file(song)).length, 44100)
    try store.delete([song.id])
    XCTAssertTrue(store.songs.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.file(song).path))
  }
}
