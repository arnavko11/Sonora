import CryptoKit
import Foundation
import Network
import SonoraCore

// The comparison number and remembered credential have independent HKDF labels.
struct PairingMaterial {
  let comparison: String
  let credential: Data
}


struct Cipher {
  let send, receive: SymmetricKey
  let pairing: PairingMaterial
  var outbound: UInt64 = 0
  var inbound: UInt64 = 0
  init(local: Curve25519.KeyAgreement.PrivateKey, remote: Data, key: Data, server: Bool) throws {
    guard key.count == 32 else { throw Problem.invalid }
    let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
    let secret = try local.sharedSecretFromKeyAgreement(with: peer)
    let own = local.publicKey.rawRepresentation
    let transcript = server ? own + remote : remote + own
    func derive(_ label: String) -> SymmetricKey {
      secret.hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: key, sharedInfo: Data(label.utf8) + transcript,
        outputByteCount: 32)
    }
    let number = derive("sonora-v2-compare").withUnsafeBytes {
      $0.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    pairing = PairingMaterial(
      comparison: String(format: "%06u", number % 1_000_000),
      credential: derive("sonora-v2-trust").withUnsafeBytes { Data($0) })
    send = derive(server ? "sonora-v2-mac" : "sonora-v2-phone")
    receive = derive(server ? "sonora-v2-phone" : "sonora-v2-mac")
  }
  mutating func seal(_ data: Data) throws -> Data {
    let counter = Data(String(outbound).utf8)
    let box = try ChaChaPoly.seal(data, using: send, authenticating: counter)
    outbound += 1
    return box.combined
  }
  mutating func open(_ data: Data) throws -> Data {
    let box = try ChaChaPoly.SealedBox(combined: data)
    let clear = try ChaChaPoly.open(box, using: receive, authenticating: Data(String(inbound).utf8))
    inbound += 1
    return clear
  }
}

enum Packet: Codable {
  case hello(String)
  case approved
  case ready
  case begin
  case manifest(Manifest)
  case song(Song)
  case offset(Int64)
  case chunk(Data)
  case verified, finish
}
@MainActor final class Wire {
  let connection: NWConnection
  private var cipher: Cipher?
  init(_ connection: NWConnection) { self.connection = connection }
  func write(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { error in
          if let error { c.resume(throwing: error) } else { c.resume() }
        })
    }
  }
  func read(_ count: Int) async throws -> Data {
    guard (1...8_388_608).contains(count) else { throw Problem.invalid }
    return try await withCheckedThrowingContinuation { c in
      connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
        if let data, data.count == count {
          c.resume(returning: data)
        } else {
          c.resume(throwing: Problem.disconnected)
        }
      }
    }
  }
  func authenticate(trust: Data?, server: Bool) async throws -> PairingMaterial? {
    let local = Curve25519.KeyAgreement.PrivateKey()
    let own = local.publicKey.rawRepresentation
    // Commit before revealing either public key so neither party can choose a
    // key after seeing the other's contribution to the comparison number.
    let prefix = Data("SONORA2".utf8)
    try await write(prefix + Data(SHA256.hash(data: own)))
    guard try await read(prefix.count) == prefix else { throw Problem.mismatch }
    let commitment = try await read(32)
    try await write(own)
    let remote = try await read(32)
    guard remote != own, Data(SHA256.hash(data: remote)) == commitment else {
      throw Problem.mismatch
    }
    let transcript = server ? own + remote : remote + own
    let key = SymmetricKey(data: trust ?? Data(repeating: 0, count: 32))
    func challenge(_ mac: Bool) -> Data {
      Data((mac ? "sonora-v2-mac-proof" : "sonora-v2-phone-proof").utf8) + transcript
    }
    let proof = HMAC<SHA256>.authenticationCode(for: challenge(server), using: key)
    try await write(Data(proof))
    let response = try await read(32)
    let known = trust != nil && HMAC<SHA256>.isValidAuthenticationCode(
      response, authenticating: challenge(!server), using: key)
    let session = try Cipher(local: local, remote: remote,
                             key: known ? (trust ?? Data()) : Data(repeating: 0, count: 32),
                             server: server)
    cipher = session
    return known ? nil : session.pairing
  }
  func send(_ message: Packet) async throws {
    guard let data = try cipher?.seal(JSONEncoder().encode(message)), data.count <= 8_388_608 else {
      throw Problem.invalid
    }
    var length = UInt32(data.count).bigEndian
    let prefix = withUnsafeBytes(of: &length) { Data($0) }
    try await write(prefix + data)
  }
  func next() async throws -> Packet {
    let header = try await read(4)
    let size = header.reduce(0) { ($0 << 8) + Int($1) }
    let data = try await read(size)
    guard let clear = try cipher?.open(data) else { throw Problem.invalid }
    return try JSONDecoder().decode(Packet.self, from: clear)
  }
}

enum Receiver {
  static func offset(_ partial: URL, bytes: Int64) throws -> Int64 {
    if Media.size(partial) > bytes { try FileManager.default.removeItem(at: partial) }
    return Media.size(partial)
  }
  static func finish(_ partial: URL, target: URL, song: Song) throws {
    guard Media.size(partial) == song.bytes, try Media.hash(partial) == song.id else {
      try? FileManager.default.removeItem(at: partial)
      throw Problem.mismatch
    }
    if FileManager.default.fileExists(atPath: target.path) {
      _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
    } else {
      try FileManager.default.moveItem(at: partial, to: target)
    }
  }
}
