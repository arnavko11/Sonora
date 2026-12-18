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
