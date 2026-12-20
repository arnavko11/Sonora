import AVFoundation
import Observation
import SonoraCore
import XCTest
#if os(iOS)
import SwiftUI
#endif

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

  @MainActor func testAlbumCacheAfterEditAndDelete() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(directory: root, memory: true)
    var a = Song(id: "a", ext: "mp3", bytes: 1, title: "LEAVE THIS MOMENT")
    a.artist = "Don Toliver/Malcolm Todd"
    a.album = "NITROUS"
    var b = a
    b.id = "b"
    b.title = "SURREAL"
    b.artist = "Don Toliver/SAILORR"
    try store.commit { db in
      db.insert(a)
      db.insert(b)
    }
    XCTAssertEqual(store.albums.groups[a.albumKey]?.count, 2)
    try store.commit { $0.songs[b.id]?.album = "Another release" }
    XCTAssertEqual(store.albums.recent.count, 2)
    try store.delete([a.id])
    XCTAssertNil(store.albums.groups[a.albumKey])
    XCTAssertEqual(store.songs.map(\.id), [b.id])
  }

  @MainActor func testProgressDoesNotInvalidateQueueOrSong() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(directory: root, memory: true)
    var song = Song(id: "a", ext: "mp3", bytes: 1, title: "Song")
    song.duration = 120
    store.library.insert(song)
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let player = Player(store, defaults: defaults)
    player.queue.ids = [song.id]
    withObservationTracking {
      _ = player.song
      _ = player.queue.ids
    } onChange: {
      XCTFail("Progress invalidated the queue or song")
    }
    player.seek(23)
    XCTAssertEqual(player.position, 23)
    let data = try XCTUnwrap(defaults.data(forKey: "queue"))
    XCTAssertEqual(try JSONDecoder().decode(Queue.self, from: data).position, 23)
  }

  @MainActor func testEditingUpcomingOnlyChangesQueuedOccurrences() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(directory: root, memory: true)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    let player = Player(store, defaults: defaults)
    let a = Song(id: "a", ext: "wav", bytes: 1, title: "A")
    let b = Song(id: "b", ext: "wav", bytes: 1, title: "B")
    store.library.insert(a)
    store.library.insert(b)
    player.queue.ids = ["history", "a", "b", "a", "b"]
    player.queue.index = 1
    player.queue.mode = .all
    player.moveUpcoming([0], to: 3)
    XCTAssertEqual(player.queue.ids, ["history", "a", "a", "b", "b"])
    player.removeUpcoming([0, 2])
    XCTAssertEqual(player.queue.ids, ["history", "a", "b"])
    player.enqueue([b, a], next: true)
    player.enqueue([a], next: false)
    XCTAssertEqual(player.queue.ids, ["history", "a", "b", "a", "b", "a"])
    player.removeUpcoming([99])
    player.moveUpcoming([0], to: 100)
    let saved = try JSONDecoder().decode(Queue.self, from: XCTUnwrap(defaults.data(forKey: "queue")))
    XCTAssertEqual(saved.ids, player.queue.ids)
    XCTAssertEqual(saved.index, 1)
    XCTAssertEqual(saved.mode, .all)
    player.removeUpcoming(IndexSet(integersIn: 0..<4))
    XCTAssertEqual(player.queue.ids, ["history", "a"])
    XCTAssertEqual(player.song?.id, "a")
    XCTAssertNotNil(store.library.songs["b"])
  }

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
    player.seek(0.5)
    for delta in [1, 1, -1, 1] { player.step(delta) }
    XCTAssertEqual(player.song?.id, tracks[2].id)
    XCTAssertEqual(player.position, 0)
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

#if os(iOS)
extension KitTests {
  @MainActor func testAlbumReopensImmediatelyWithItsOwnArtworkBounds() async {
    let album = AlbumPresentation()
    let first = CGRect(x: 10, y: 200, width: 160, height: 160)
    let next = CGRect(x: 180, y: 200, width: 160, height: 160)
    let recent = AlbumCovers()
    let albums = AlbumCovers()
    recent.frames = ["a": first, "b": next]
    albums.frames = ["a": next]
    album.open("a", from: recent)
    recent.frames["a"] = first.offsetBy(dx: 0, dy: -40)
    XCTAssertEqual(album.source, first)
    album.selection = nil
    album.open("b", from: recent)
    XCTAssertEqual(album.selection, "b")
    XCTAssertEqual(album.source, next)
    album.selection = nil
    album.open("a", from: albums)
    XCTAssertEqual(album.source, next)
  }

  func testZoomBackgroundExtendsThroughSafeAreas() {
    let margins = EdgeInsets(top: 62, leading: 12, bottom: 144, trailing: 20)
    XCTAssertEqual(margins.backgroundOutsets,
                   EdgeInsets(top: -62, leading: -12, bottom: -144, trailing: -20))
  }

  func testAlbumDismissalKeepsScrollAndEdgeSwipesSeparate() {
    let down = CGSize(width: 2, height: 22)
    let fast = CGSize(width: 5, height: 140)
    XCTAssertFalse(AlbumSwipe.direction(startX: 120, delta: down, atTop: false)
      .dismiss(down, projected: fast))
    let pull = AlbumSwipe.direction(startX: 120, delta: down, atTop: true)
    XCTAssertFalse(pull.dismiss(down, projected: down))
    XCTAssertTrue(pull.dismiss(down, projected: fast))
    let right = CGSize(width: 95, height: 4)
    XCTAssertTrue(AlbumSwipe.direction(startX: 12, delta: right, atTop: false)
      .dismiss(right, projected: right))
    XCTAssertFalse(AlbumSwipe.direction(startX: 120, delta: right, atTop: true)
      .dismiss(right, projected: right))
    XCTAssertFalse(pull.dismiss(right, projected: right))
  }
}
#endif
