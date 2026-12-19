import Foundation
import XCTest

@testable import SonoraCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private final class ProviderProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let url = request.url!
    let payload: String
    if url.host == "api.genius.com" {
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
      payload =
        #"{"response":{"hits":[{"result":{"primary_artist":{"name":"Nova"},"title":"Sound","id":12}}]}}"#
    } else {
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      XCTAssertTrue(url.query?.contains("geniusID=12") == true)
      let granted = url.path == "/allowed"
      payload = """
        {"title":"Sound","artist":"Nova","offlineAndTransferAllowed":\(granted),
         "lyrics":{"source":"licensed","lines":[{"text":"Line","seconds":2}]}}
        """
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(payload.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class ProviderTests: XCTestCase {
  func testSearchAndPermission() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ProviderProtocol.self]
    let session = URLSession(configuration: config)
    var provider = LicensedProvider(
      endpoint: "https://provider.invalid/allowed", token: "token", session: session)
    var song = Song(id: "id", ext: "wav", bytes: 1, title: "Sound")
    song.artist = "Nova"
    song.duration = 6
    let lyrics = try await provider.fetch(song)
    XCTAssertEqual(lyrics.active(2), 0)
    provider.endpoint = "https://provider.invalid/denied"
    do {
      _ = try await provider.fetch(song)
      XCTFail("Missing license")
    } catch Problem.missing {}
  }
}

extension ProviderTests {
  func testPublicLyrics() throws {
    var song = Song(id: "id", ext: "mp3", bytes: 1, title: "Sound")
    song.artist = "Nova"
    song.duration = 100
    let data = Data(#"""
      [{"trackName":"Sound","artistName":"Other","duration":100,"plainLyrics":"Wrong"},
       {"trackName":"Sound","artistName":"Nova","duration":100,"syncedLyrics":"[00:02.05] First\n[01:03.20] Next"}]
      """#.utf8)
    let lyrics = try PublicLyricsProvider.parse(data, song: song)
    XCTAssertEqual(lyrics.lines, [Line("First", 2.05), Line("Next", 63.2)])
    let plain = Data(#"[{"trackName":"Sound","artistName":"Nova","duration":102,"plainLyrics":"One\nTwo"}]"#.utf8)
    XCTAssertEqual(try PublicLyricsProvider.parse(plain, song: song).lines, [Line("One"), Line("Two")])
    song.duration = 200
    XCTAssertThrowsError(try PublicLyricsProvider.parse(data, song: song))
  }
}

extension ProviderTests {
  func testFeaturedLyricsKeepVersionAndPreferTiming() throws {
    var song = Song(id: "song", ext: "mp3", bytes: 1, title: "Echo (Remix) (feat. Rae)")
    song.artist = "Nova, Rae"
    song.duration = 100
    XCTAssertEqual(PublicLyricsProvider.title(song.title), "Echo (Remix)")
    XCTAssertEqual(PublicLyricsProvider.primary(song.artist), "Nova")
    let data = Data(#"""
      [{"trackName":"Echo","artistName":"Nova","duration":100,"syncedLyrics":"[00:01.00] Original"},
       {"trackName":"Echo (Remix)","artistName":"Nova","duration":100,"plainLyrics":"Plain"},
       {"trackName":"Echo (Remix)","artistName":"Nova & Rae","duration":101,"syncedLyrics":"[00:03.00] Timed"}]
      """#.utf8)
    XCTAssertEqual(try PublicLyricsProvider.parse(data, song: song).lines, [Line("Timed", 3)])
  }
}

extension ProviderTests {
  func testSkipIncompleteLyricsResults() throws {
    var song = Song(id: "song", ext: "mp3", bytes: 1, title: "How Bout Now")
    song.artist = "Drake"
    song.duration = 235
    let data = Data(#"""
      [null, {}, {"duration":null,"artistName":"Drake","trackName":"How Bout Now"},
       {"duration":235,"trackName":"How Bout Now","artistName":"Drake","syncedLyrics":false},
       {"duration":"235","trackName":"How Bout Now","artistName":"Drake","plainLyrics":"Sample"}]
      """#.utf8)
    XCTAssertEqual(try PublicLyricsProvider.parse(data, song: song).lines, [Line("Sample")])
  }
}
