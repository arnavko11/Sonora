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
