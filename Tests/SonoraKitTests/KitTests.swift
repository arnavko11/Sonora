import XCTest
import AVFoundation
import SonoraCore
@testable import SonoraKit

final class KitTests:XCTestCase {
    @MainActor func testIngestionPlaybackAndDeletion() async throws {
        let root = URL.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = try Store(directory:root,memory:true)
        let url = root.appending(path:"tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:44100,channels:1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:44100))
        buffer.frameLength = 44100
        try AVAudioFile(forWriting:url,settings:format.settings).write(from:buffer)
        let song = try await store.install(url)
        _ = try await store.install(url)
        XCTAssertEqual(store.songs.count,1)
        XCTAssertEqual(song.title,"tone")
        XCTAssertTrue(store.lyricsState.isEmpty)
        try FileManager.default.removeItem(at:url)
        XCTAssertEqual(try Media.hash(store.file(song)),song.id)
        let player = Player(store,defaults:UserDefaults(suiteName:UUID().uuidString)!)
        player.play([song],at:song.id)
        XCTAssertTrue(player.playing)
        player.pause()
        XCTAssertEqual(try AVAudioFile(forReading:store.file(song)).length,44100)
        try store.delete([song.id])
        XCTAssertTrue(store.songs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath:store.file(song).path))
    }
}
