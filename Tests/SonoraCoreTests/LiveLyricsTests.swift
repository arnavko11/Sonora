import Foundation
import XCTest
import SonoraCore

final class LiveLyricsTests: XCTestCase {
  func testPublicSearch() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["SONORA_LIVE_LYRICS"] == "1")
    var song = Song(id: "sample", ext: "mp3", bytes: 1, title: "Never Gonna Give You Up")
    song.artist = "Rick Astley"
    song.duration = 213
    let lyrics = try await PublicLyricsProvider().fetch(song)
    XCTAssertFalse(lyrics.lines.isEmpty)
    song.title = "How Bout Now"
    song.artist = "Drake"
    song.album = "Care Package"
    song.duration = 235
    let second = try await PublicLyricsProvider().fetch(song)
    XCTAssertFalse(second.lines.isEmpty)
  }
}
