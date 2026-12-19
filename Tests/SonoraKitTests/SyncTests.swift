import CryptoKit
import Network
import SonoraCore
import XCTest

@testable import SonoraKit

final class SyncTests: XCTestCase {
  func testPairingTamperReplayAndWrongKey() throws {
    let a = Curve25519.KeyAgreement.PrivateKey()
    let b = Curve25519.KeyAgreement.PrivateKey()
    let key = Data(repeating: 42, count: 32)
    var mac = try Cipher(local: a, remote: b.publicKey.rawRepresentation, key: key, server: true)
    var phone = try Cipher(local: b, remote: a.publicKey.rawRepresentation, key: key, server: false)
    var unknown = try Cipher(
      local: b, remote: a.publicKey.rawRepresentation, key: Data(repeating: 1, count: 32),
      server: false)
    let clear = Data("SONORA".utf8)
    let message = try mac.seal(clear)
    XCTAssertThrowsError(try unknown.open(message))
    XCTAssertThrowsError(try phone.open(message + Data([1])))
    XCTAssertEqual(try phone.open(message), clear)
    XCTAssertThrowsError(try phone.open(message))
    XCTAssertEqual(try mac.open(phone.seal(clear)), clear)
  }

  @MainActor func testLaunchDefersPairingLookup() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory, memory: true)
    var reads: [Bool] = []
    let sync = Sync(store, restoreTrust: { reads.append($0); return nil })
    XCTAssertTrue(reads.isEmpty)
    sync.start()
    sync.stop()
    #if os(macOS)
      XCTAssertTrue(reads.isEmpty, "Starting a Mac listener must not touch Keychain")
    #else
      XCTAssertEqual(reads, [false])
    #endif
  }

  @MainActor func testLockedPairingRequiresExplicitReconnect() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try Store(directory: directory, memory: true)
    var reads: [Bool] = []
    let sync = Sync(store, restoreTrust: { allowPrompt in
      reads.append(allowPrompt)
      guard allowPrompt else { throw Problem.setup }
      return TrustedDevice(name: "Phone", credential: Data(repeating: 3, count: 32))
    })
    XCTAssertFalse(sync.restorePairing())
    XCTAssertTrue(sync.pairingLocked)
    XCTAssertNil(sync.request)
    sync.start(allowKeychainPrompt: true)
    defer { sync.stop() }
    XCTAssertEqual(sync.trusted?.name, "Phone")
    XCTAssertFalse(sync.pairingLocked)
    XCTAssertTrue(sync.restorePairing())
    XCTAssertEqual(reads, [false, true])
  }

  @MainActor func testDiscoveryIdentity() async {
    let endpoint = NWEndpoint.service(
      name: "Studio", type: Sync.service, domain: "local.", interface: nil)
    XCTAssertEqual(Sync.name(endpoint), "Studio")
  }

  func testInterruptResumeVerifyAndRejectCorruption() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let temp = root.appending(path: "partial")
    let target = root.appending(path: "target")
    let data = Data("abc".utf8)
    let id = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let song = Song(id: id, ext: "mp3", bytes: 3, title: "Resume")
    try data.prefix(1).write(to: temp)
    let offset = try Receiver.offset(temp, bytes: 3)
    XCTAssertEqual(offset, 1)
    let handle = try FileHandle(forWritingTo: temp)
    try handle.seekToEnd()
    try handle.write(contentsOf: data.dropFirst(Int(offset)))
    try handle.close()
    try Receiver.finish(temp, target: target, song: song)
    XCTAssertEqual(try Data(contentsOf: target), data)
    try Data([1, 2, 3]).write(to: temp)
    XCTAssertThrowsError(try Receiver.finish(temp, target: target, song: song))
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    XCTAssertEqual(try Data(contentsOf: target), data)
  }
}

private struct SampleLyrics: LyricsProvider {
  func fetch(_ song: Song) async throws -> Lyrics {
    Lyrics(source: "Test", lines: [Line("Test line", 3)])
  }
}

extension SyncTests {
  @MainActor func testEncryptedLoopbackSync() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try Store(directory: root.appending(path: "Mac"), memory: true)
    let destination = try Store(directory: root.appending(path: "Phone"), memory: true)
    let bytes = Data(repeating: 33, count: 700000)
    let staging = root.appending(path: "sample")
    try bytes.write(to: staging)
    var song = Song(
      id: try Media.hash(staging), ext: "mp3", bytes: Int64(bytes.count), title: "Protocol test")
    song.duration = 10
    let expected = try await SampleLyrics().fetch(song)
    try FileManager.default.moveItem(at: staging, to: source.file(song))
    try bytes.prefix(100).write(to: destination.partial(song))
    try source.commit { db in
      db.insert(song)
      var playlist = Playlist("Loopback")
      playlist.add(song.id)
      db.lists.append(playlist)
      db.selection.lists.insert(playlist.id)
      db.selection.auto = true
    }
    try destination.commit { $0.selection.wifiOnly = false }
    var macTrust: TrustedDevice?
    var phoneTrust: TrustedDevice?
    let mac = Sync(source, restoreTrust: { _ in macTrust },
                   lyricsProvider: SampleLyrics(), remember: { macTrust = $0 })
    let phone = Sync(destination, restoreTrust: { _ in phoneTrust }, remember: { phoneTrust = $0 })
    mac.enabled = true
    phone.enabled = true
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "Listener has bound a TCP port")
    listener.stateUpdateHandler = { state in
      if case .ready = state { ready.fulfill() }
      if case .failed(let error) = state { XCTFail(error.localizedDescription) }
    }
    defer {
      mac.stop()
      phone.stop()
      listener.cancel()
    }
    listener.newConnectionHandler = { connection in
      Task { @MainActor in mac.connect(connection, server: true) }
    }
    listener.start(queue: DispatchQueue(label: "test.server"))
    await fulfillment(of: [ready], timeout: 15)
    let port = try XCTUnwrap(listener.port)
    XCTAssertGreaterThan(port.rawValue, 0)
    print("Loopback server listening on", port.rawValue)
    let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
    phone.join(endpoint, using: .tcp)
    for _ in 0..<200 where mac.request == nil || phone.request == nil {
      try await Task.sleep(for: .milliseconds(25))
    }
    let rejected = try XCTUnwrap(mac.request)
    phone.confirm(try XCTUnwrap(phone.request).id)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(source.library.lastSync)
    XCTAssertTrue(destination.songs.isEmpty)
    XCTAssertNil(macTrust)
    XCTAssertNil(phoneTrust)
    mac.decline(rejected.id)
    for _ in 0..<200 where phone.connecting {
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertNil(phone.request)
    phone.join(endpoint, using: .tcp)
    for _ in 0..<200 where mac.request == nil || phone.request == nil {
      try await Task.sleep(for: .milliseconds(25))
    }
    let first = try XCTUnwrap(mac.request)
    let second = try XCTUnwrap(phone.request)
    XCTAssertEqual(first.comparison, second.comparison)
    XCTAssertEqual(first.comparison.count, 6)
    mac.confirm(rejected.id)
    XCTAssertFalse(mac.confirming)
    mac.confirm(first.id)
    phone.confirm(second.id)
    for _ in 0..<200 where source.library.lastSync == nil {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertNotNil(source.library.lastSync, "\(mac.status) / \(phone.status)")
    XCTAssertEqual(source.songs.first?.lyrics, expected)
    XCTAssertEqual(destination.songs.first?.lyrics, expected)
    XCTAssertNotNil(macTrust)
    XCTAssertEqual(macTrust?.credential, phoneTrust?.credential)
    XCTAssertEqual(destination.library.lists.first?.ids, [song.id])
    XCTAssertEqual(try Data(contentsOf: destination.file(song)), bytes)
    XCTAssertTrue(destination.songs.first?.synced == true)

    // A trusted reconnect must refresh lyrics even when no audio bytes are missing.
    mac.stop()
    phone.stop()
    try destination.commit { $0.songs[song.id]?.lyrics = nil }
    try source.commit { $0.lastSync = nil }
    mac.enabled = true
    phone.enabled = true
    phone.join(endpoint, using: .tcp)
    for _ in 0..<200 where source.library.lastSync == nil {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertNil(mac.request)
    XCTAssertNil(phone.request)
    XCTAssertNotNil(source.library.lastSync)
    XCTAssertEqual(destination.songs.first?.lyrics, expected)
    phone.stop()
    phone.forget()
    XCTAssertNil(phoneTrust)
  }
}
