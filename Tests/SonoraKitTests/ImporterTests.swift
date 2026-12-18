#if os(macOS)
  import XCTest
  @testable import SonoraKit

  final class ImporterTests: XCTestCase {
    @MainActor func testPublicLinkReachesRuntimeCheckWithoutCredentials() async throws {
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = try Store(directory: folder, memory: true)
      let importer = Importer()
      let link = "https://open.spotify.com/playlist/0123456789012345678901?si=test"
      importer.link = link
      await importer.start(store)
      XCTAssertEqual(importer.link, link)
      XCTAssertEqual(importer.failure, .resources)
      XCTAssertEqual(importer.issues.count, 1)
      XCTAssertFalse(importer.running)
      XCTAssertNil(importer.process)
    }
    func testStartupFailures() {
      XCTAssertEqual(ImportFailure.startup("DNS error"), .network)
      XCTAssertEqual(ImportFailure.startup("no space left on device"), .storage)
      XCTAssertEqual(ImportFailure.startup("failed to install"), .dependencies)
      XCTAssertEqual(ImportFailure.provider("metadata"), .metadata)
      XCTAssertEqual(ImportFailure.provider("access"), .access)
      XCTAssertEqual(ImportFailure.provider("limited"), .limited)
    }
  }
#endif
