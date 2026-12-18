import Network
import CryptoKit
import Foundation
import SonoraCore

// A new ephemeral exchange on every connection. The shared random pairing
// secret authenticates both peers through the first encrypted messages.
struct Cipher {
    let send, receive: SymmetricKey
    var outbound: UInt64 = 0
    var inbound: UInt64 = 0
    init(local:Curve25519.KeyAgreement.PrivateKey, remote:Data, key:Data, server:Bool) throws {
        guard key.count == 32 else { throw Problem.invalid }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation:remote)
        let secret = try local.sharedSecretFromKeyAgreement(with:peer)
        let own = local.publicKey.rawRepresentation
        let transcript = server ? own + remote : remote + own
        func derive(_ label:String) -> SymmetricKey {
            secret.hkdfDerivedSymmetricKey(using:SHA256.self,salt:key,sharedInfo:Data(label.utf8)+transcript,outputByteCount:32)
        }
        send = derive(server ? "sonora-v1-mac" : "sonora-v1-phone")
        receive = derive(server ? "sonora-v1-phone" : "sonora-v1-mac")
    }
    mutating func seal(_ data:Data) throws -> Data {
        let counter = Data(String(outbound).utf8)
        let box = try ChaChaPoly.seal(data,using:send,authenticating:counter)
        outbound += 1
        return box.combined
    }
    mutating func open(_ data:Data) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined:data)
        let clear = try ChaChaPoly.open(box,using:receive,authenticating:Data(String(inbound).utf8))
        inbound += 1
        return clear
    }
}

enum Packet: Codable {
    case hello(String), ready, manifest(Manifest), song(Song), offset(Int64), chunk(Data), verified, finish
}
final class Wire {
    let connection:NWConnection
    private var cipher:Cipher?
    init(_ connection:NWConnection) { self.connection = connection }
    func write(_ data:Data) async throws {
        try await withCheckedThrowingContinuation { (c:CheckedContinuation<Void,Error>) in
            connection.send(content:data,completion:.contentProcessed { error in
                if let error { c.resume(throwing:error) } else { c.resume() }
            })
        }
    }
    func read(_ count:Int) async throws -> Data {
        guard (1...8_388_608).contains(count) else { throw Problem.invalid }
        return try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength:count,maximumLength:count) { data,_,_,_ in
                if let data, data.count == count { c.resume(returning:data) }
                else { c.resume(throwing:Problem.disconnected) }
            }
        }
    }
    func authenticate(key:Data,server:Bool) async throws {
        let local = Curve25519.KeyAgreement.PrivateKey()
        try await write(local.publicKey.rawRepresentation)
        let remote = try await read(32)
        cipher = try Cipher(local:local,remote:remote,key:key,server:server)
    }
    func send(_ message:Packet) async throws {
        guard let data = try cipher?.seal(JSONEncoder().encode(message)),data.count <= 8_388_608 else { throw Problem.invalid }
        var length = UInt32(data.count).bigEndian
        let prefix = withUnsafeBytes(of:&length) { Data($0) }
        try await write(prefix+data)
    }
    func next() async throws -> Packet {
        let header = try await read(4)
        let size = header.reduce(0) { ($0 << 8) + Int($1) }
        let data = try await read(size)
        guard let clear = try cipher?.open(data) else { throw Problem.invalid }
        return try JSONDecoder().decode(Packet.self,from:clear)
    }
}

enum Receiver {
    static func offset(_ partial:URL,bytes:Int64) throws -> Int64 {
        if Media.size(partial) > bytes { try FileManager.default.removeItem(at:partial) }
        return Media.size(partial)
    }
    static func finish(_ partial:URL, target:URL, song:Song) throws {
        guard Media.size(partial) == song.bytes, try Media.hash(partial) == song.id else {
            try? FileManager.default.removeItem(at:partial)
            throw Problem.mismatch
        }
        if FileManager.default.fileExists(atPath:target.path) {
            _ = try FileManager.default.replaceItemAt(target,withItemAt:partial)
        } else { try FileManager.default.moveItem(at:partial,to:target) }
    }
}
