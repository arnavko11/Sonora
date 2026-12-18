#if os(macOS)
  import XCTest
  @testable import SonoraKit

  final class ImporterTests: XCTestCase {
    @MainActor func testMissingCredentialsStopBeforeLaunchAndPreserveURL() async throws {
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = try Store(directory: folder, memory: true)
      let importer = Importer()
      let link = "https://open.spotify.com/playlist/0123456789012345678901?si=test"
      importer.link = link
      await importer.start(store) { try SpotifyKeys(nil, nil) }
      XCTAssertEqual(importer.link, link)
      XCTAssertEqual(importer.failure, .credentials)
      XCTAssertEqual(importer.issues.count, 1)
      XCTAssertFalse(importer.running)
      XCTAssertNil(importer.process)
      await importer.start(store) { try SpotifyKeys("client", "secret") }
      XCTAssertEqual(importer.failure, .resources)
      XCTAssertEqual(importer.issues.count, 1)
    }
    func testCredentialsAndFailures() throws {
      XCTAssertThrowsError(try SpotifyKeys("client", "  "))
      XCTAssertThrowsError(try SpotifyKeys(nil, "secret"))
      let keys = try SpotifyKeys(" a\n", " b ")
      XCTAssertEqual(keys.id, "a")
      XCTAssertEqual(keys.secret, "b")
      XCTAssertEqual(ImportFailure.startup("DNS error"), .network)
      XCTAssertEqual(ImportFailure.startup("no space left on device"), .storage)
      XCTAssertEqual(ImportFailure.startup("failed to install"), .dependencies)
      XCTAssertEqual(ImportFailure.provider("credentials"), .rejected)
      XCTAssertEqual(ImportFailure.provider("access"), .access)
      XCTAssertEqual(ImportFailure.provider("limited"), .limited)
    }
  }
#endif
