import Network
import SonoraCore
import SwiftUI

struct PairingRequest: Identifiable {
  let id = UUID()
  let name: String
  let comparison: String
}

struct TrustedDevice: Codable {
  let name: String
  let credential: Data

  static func load(allowPrompt: Bool = false) throws -> TrustedDevice? {
    guard let text = try Vault.readCredential("trusted-device-v2", allowPrompt: allowPrompt)
    else { return nil }
    let device = try JSONDecoder().decode(Self?.self, from: Data(text.utf8))
    if let device, device.credential.count != 32 { throw Problem.setup }
    return device
  }

  static func save(_ device: TrustedDevice?) throws {
    let data = try JSONEncoder().encode(device)
    try Vault.save(String(decoding: data, as: UTF8.self), "trusted-device-v2")
  }
}

#if !SONORA_IOS15
@Observable
#endif
@MainActor final class Sync {
  static let service = "_sonora._tcp"
  let store: Store
  #if SONORA_IOS15
  @Published
  #endif
  var status = "Disconnected"
  #if SONORA_IOS15
  @Published
  #endif
  var peer = ""
  #if SONORA_IOS15
  @Published
  #endif
  private(set) var request: PairingRequest?
  #if SONORA_IOS15
  @Published
  #endif
  private(set) var confirming = false
  #if SONORA_IOS15
  @Published
  #endif
  private(set) var trusted: TrustedDevice?
  var connecting: Bool { wire != nil && peer.isEmpty }
  private var localApproval: CheckedContinuation<Void, Error>?
  private var approved = false
  private var autoJoin = true
  #if SONORA_IOS15
  @Published
  #endif
  var nearby: [NWEndpoint] = []
  #if SONORA_IOS15
  @Published
  #endif
  var pending: Set<String> = []
  #if SONORA_IOS15
  @Published
  #endif
  var busy = false
  #if SONORA_IOS15
  @Published
  #endif
  var enabled = false
  private var listener: NWListener?
  private var browser: NWBrowser?
  #if SONORA_IOS15
  @Published
  #endif
  private var wire: Wire?
  private var retry: Task<Void, Never>?
  private var attempts = 0
  private var endpoint: NWEndpoint?
  private let network = DispatchQueue(label: "sonora.network")
  private let lyricsProvider: LyricsProvider?
  private let restoreTrust: (Bool) throws -> TrustedDevice?
  private let remember: (TrustedDevice?) throws -> Void
  init(
    _ store: Store, restoreTrust: @escaping (Bool) throws -> TrustedDevice? = TrustedDevice.load,
    lyricsProvider: LyricsProvider? = nil,
    remember: @escaping (TrustedDevice?) throws -> Void = TrustedDevice.save
  ) {
    self.store = store
    self.lyricsProvider = lyricsProvider
    self.restoreTrust = restoreTrust
    self.remember = remember
  }

  func forget() {
    do { try remember(nil) } catch {
      status = "Couldn’t forget device. Check Keychain access."
      return
    }
    let restart = enabled
    trusted = nil
    stop()
    if restart { start() }
  }

  private func clearRequest() {
    request = nil
    confirming = false
    approved = false
    localApproval?.resume(throwing: Problem.disconnected)
    localApproval = nil
  }

  func confirm(_ id: UUID) {
    guard let channel = wire, request?.id == id, !confirming else { return }
    confirming = true
    status = "Waiting for the other device…"
    Task {
      do {
        try await channel.send(.approved)
        guard wire === channel, request?.id == id else { return }
        approved = true
        localApproval?.resume()
        localApproval = nil
      } catch { fail(channel, error) }
    }
  }

  func decline(_ id: UUID) {
    guard request?.id == id, let channel = wire else { return }
    fail(channel, Problem.disconnected)
    status = "Pairing cancelled"
  }

  private func handshake(_ channel: Wire, server: Bool) async throws -> String {
    let pairing = try await channel.authenticate(trust: trusted?.credential, server: server)
    #if os(macOS)
      let localName = server ? Host.current().localizedName ?? "Mac" : "iPhone"
    #else
      let localName = server ? "Mac" : UIDevice.current.name
    #endif
    try await channel.send(.hello(localName))
    guard case .hello(let name) = try await channel.next(), !name.isEmpty,
      name.utf8.count <= 256, wire === channel else { throw Problem.mismatch }
    if let pairing {
      request = PairingRequest(name: name, comparison: pairing.comparison)
      status = "Confirm on both devices"
      guard case .approved = try await channel.next(), wire === channel else {
        throw Problem.mismatch
      }
      if !approved {
        try await withCheckedThrowingContinuation { localApproval = $0 }
      }
      guard wire === channel, approved else { throw Problem.disconnected }
    }
    // Both approvals must arrive before either peer enters the sync protocol.
    try await channel.send(.ready)
    guard case .ready = try await channel.next(), wire === channel else { throw Problem.mismatch }
    if let pairing {
      let device = TrustedDevice(name: endpoint.map(Self.name) ?? name,
                                 credential: pairing.credential)
      try remember(device)
      trusted = device
      clearRequest()
    }
    return name
  }

  func parameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 30
    let p = NWParameters(tls: nil, tcp: tcp)
    p.prohibitedInterfaceTypes = [.cellular]
    if store.library.selection.wifiOnly { p.requiredInterfaceType = .wifi }
    return p
  }
  func stop() {
    enabled = false
    clearRequest()
    retry?.cancel()
    browser?.cancel()
    listener?.cancel()
    wire?.connection.cancel()
    wire = nil
    browser = nil
    listener = nil
    endpoint = nil
    nearby = []
    peer = ""
    busy = false
    status = "Disconnected"
  }

  #if SONORA_IOS15
  @Published
  #endif
  private(set) var pairingLocked = false

  @discardableResult
  func restorePairing(allowPrompt: Bool = false) -> Bool {
    if trusted != nil { return true }
    do {
      trusted = try restoreTrust(allowPrompt)
      pairingLocked = false
      return true
    } catch {
      pairingLocked = true
      status = "Couldn’t access the saved pairing. Choose Reconnect to retry Keychain access."
      return false
    }
  }

  func start(allowKeychainPrompt: Bool = false) {
    guard !enabled else { return }
    #if os(macOS)
      // Advertising the Mac requires no secrets, even when sync starts at launch.
      if allowKeychainPrompt && !restorePairing(allowPrompt: true) { return }
    #else
      // The phone needs the saved name to find the paired Mac.
      guard restorePairing(allowPrompt: allowKeychainPrompt) else { return }
    #endif
    attempts = 0
    enabled = true
    autoJoin = true
    status = "Waiting for a device"
    #if os(macOS)
      do {
        let server = try NWListener(using: parameters())
        listener = server
        server.service = NWListener.Service(
          name: Host.current().localizedName ?? "SONORA", type: Self.service)
        server.stateUpdateHandler = { state in
          if case .failed(let error) = state {
            Task { @MainActor in
              self.stop()
              self.status = error.localizedDescription
            }
          }
        }
        server.newConnectionHandler = { connection in
          Task { @MainActor in self.connect(connection, server: true) }
        }
        server.start(queue: network)
      } catch {
        stop()
        status = error.localizedDescription
      }
    #else
      let search = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: parameters())
      browser = search
      search.stateUpdateHandler = { state in
        if case .waiting(let error) = state {
          Task { @MainActor in self.status = error.localizedDescription }
        }
      }
      search.browseResultsChangedHandler = { results, _ in
        Task { @MainActor in
          self.nearby = results.map(\.endpoint)
          if self.wire == nil, self.autoJoin, let saved = self.trusted?.name,
            let match = self.nearby.first(where: { Self.name($0) == saved })
          {
            self.join(match)
          }
        }
      }
      search.start(queue: network)
    #endif
  }
  static func name(_ endpoint: NWEndpoint) -> String {
    if case .service(let name, _, _, _) = endpoint { return name }
    return endpoint.debugDescription
  }
  func join(_ endpoint: NWEndpoint, using transport: NWParameters? = nil) {
    guard enabled, wire == nil else { return }
    retry?.cancel()
    self.endpoint = endpoint
    connect(NWConnection(to: endpoint, using: transport ?? parameters()), server: false)
  }
  func connect(_ connection: NWConnection, server: Bool) {
    guard enabled, wire == nil else {
      connection.cancel()
      return
    }
    #if os(macOS)
      guard restorePairing() else {
        connection.cancel()
        return
      }
    #endif
    let channel = Wire(connection)
    wire = channel
    status = "Authenticating…"
    connection.stateUpdateHandler = { [weak self, weak channel] state in
      Task { @MainActor in
        guard let self, let channel, self.wire === channel else { return }
        switch state {
        case .waiting(let error): self.status = error.localizedDescription
        case .failed, .cancelled: self.fail(channel, Problem.disconnected)
        default: break
        }
      }
    }
    connection.start(queue: network)
    Task {
      try? await Task.sleep(nanoseconds: UInt64(15) * 1_000_000_000)
      if wire === channel && request != nil { try? await Task.sleep(nanoseconds: UInt64(60) * 1_000_000_000) }
      if wire === channel && peer.isEmpty {
        let pairing = request != nil
        fail(channel, Problem.disconnected)
        if pairing { status = "Pairing timed out. Try again." }
      }
    }
    Task {
      do {
        let name = try await handshake(channel, server: server)
        guard wire === channel else { return }
        peer = name
        autoJoin = true
        if server {
          status = "Connected"
          if store.library.selection.auto { await transmit() }
          // Keep a receive outstanding even when idle so a closed peer frees the listener.
          while wire === channel {
            guard case .ready = try await channel.next(), busy else { throw Problem.invalid }
            await sendLibrary(channel)
          }
        } else {
          status = "Ready • Start sync on Mac"
          while wire === channel {
            guard case .begin = try await channel.next() else { throw Problem.invalid }
            try await channel.send(.ready)
            guard case .manifest(let manifest) = try await channel.next() else {
              throw Problem.invalid
            }
            try await receive(manifest, channel)
          }
        }
      } catch { fail(channel, error) }
    }
  }
  func fail(_ channel: Wire, _ error: Error) {
    guard wire === channel else { return }
    let pairing = request != nil
    if pairing { autoJoin = false }
    clearRequest()
    wire = nil
    channel.connection.cancel()
    peer = ""
    busy = false
    status = error.localizedDescription
    if pairing { status = "Pairing ended. Select the Mac to try again." }
    if let endpoint, enabled, autoJoin, trusted != nil, attempts < 3 {
      attempts += 1
      retry = Task {
        do { try await Task.sleep(nanoseconds: UInt64(3 * attempts) * 1_000_000_000) } catch { return }
        if wire == nil && enabled { join(endpoint) }
      }
    }
  }
  func transmit() async {
    guard let channel = wire, !peer.isEmpty, !busy else { return }
    busy = true
    do { try await channel.send(.begin) } catch { fail(channel, error) }
  }
  private func sendLibrary(_ channel: Wire) async {
    let db = store.library
    let manifest = db.selection.manifest(db)
    do {
      try await channel.send(.manifest(manifest))
      // Overlap at most three lookups with file transfer, preserving manifest order.
      var lookups: [String: Task<Void, Never>] = [:]
      var next = 0
      var withLyrics = 0
      for (index, id) in manifest.ids.enumerated() {
        while next < min(index + 3, manifest.ids.count) {
          let upcoming = manifest.ids[next]
          next += 1
          if let song = store.library.songs[upcoming], song.lyrics == nil {
            lookups[upcoming] = store.lookup(song, provider: lyricsProvider)
          }
        }
        if let lookup = lookups.removeValue(forKey: id) {
          status = "Checking lyrics • \(index + 1) of \(manifest.ids.count)"
          await lookup.value
        }
        guard wire === channel else { return }
        guard let song = store.library.songs[id] else { throw Problem.invalid }
        if song.lyrics != nil { withLyrics += 1 }
        try await channel.send(.song(song))
        guard case .offset(let offset) = try await channel.next(), (0...song.bytes).contains(offset)
        else { throw Problem.invalid }
        let input = try FileHandle(forReadingFrom: store.file(song))
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(offset))
        var sent = offset
        while sent < song.bytes {
          guard let data = try input.read(upToCount: 262144), !data.isEmpty else {
            throw Problem.invalid
          }
          try await channel.send(.chunk(data))
          sent += Int64(data.count)
          status = "\(index+1)/\(manifest.ids.count) • \(song.title) • \(100*sent/song.bytes)%"
        }
        guard case .verified = try await channel.next() else { throw Problem.mismatch }
      }
      try await channel.send(.finish)
      guard case .verified = try await channel.next() else { throw Problem.mismatch }
      store.update { $0.lastSync = Date() }
      status = "Synced \(manifest.ids.count) songs • \(withLyrics) with lyrics"
      busy = false
    } catch { fail(channel, error) }
  }
  func receive(_ manifest: Manifest, _ channel: Wire) async throws {
    busy = true
    pending = []
    for (index, id) in manifest.ids.enumerated() {
      guard case .song(var song) = try await channel.next(), song.valid, song.id == id else {
        throw Problem.invalid
      }
      if let old = store.library.songs[id] { song.ext = old.ext }
      let target = store.file(song)
      let temp = store.partial(song)
      let verified = await Task.detached { (try? Media.hash(target)) == id }.value
      if verified {
        try await channel.send(.offset(song.bytes))
      } else {
        var offset = try Receiver.offset(temp, bytes: song.bytes)
        try await channel.send(.offset(offset))
        if offset == 0 { try Data().write(to: temp, options: .atomic) }
        let file = try FileHandle(forWritingTo: temp)
        defer { try? file.close() }
        try file.seekToEnd()
        while offset < song.bytes {
          guard case .chunk(let data) = try await channel.next(), !data.isEmpty,
            data.count <= 262144, offset + Int64(data.count) <= song.bytes
          else { throw Problem.invalid }
          try file.write(contentsOf: data)
          offset += Int64(data.count)
          status = "\(index+1)/\(manifest.ids.count) • \(song.title) • \(100*offset/song.bytes)%"
        }
        try file.synchronize()
        let incoming = song
        try await Task.detached { try Receiver.finish(temp, target: target, song: incoming) }.value
      }
      try store.commit { $0.receive(song) }
      try await channel.send(.verified)
    }
    guard case .finish = try await channel.next() else { throw Problem.invalid }
    try store.commit { db in
      db.lists.removeAll { $0.synced }
      for var list in manifest.lists where !db.lists.contains(where: { $0.id == list.id }) {
        list.synced = true
        db.lists.append(list)
      }
      db.lastSync = Date()
    }
    if manifest.prune {
      let ids = store.library.removals(keeping: Set(manifest.ids))
      if manifest.confirm { pending = ids } else { try store.delete(ids) }
    }
    try await channel.send(.verified)
    status = "Synced \(manifest.ids.count) songs"
    attempts = 0
    busy = false
  }
}

#if SONORA_IOS15
extension Sync: ObservableObject {}
#endif
