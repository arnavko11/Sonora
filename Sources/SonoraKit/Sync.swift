import CryptoKit
import Network
import SonoraCore
import SwiftUI

@Observable @MainActor final class Sync {
  static let service = "_sonora._tcp"
  let store: Store
  var status = "Disconnected"
  var peer = ""
  var code = Vault.read("pairing") ?? ""
  var nearby: [NWEndpoint] = []
  var pending: Set<String> = []
  var busy = false
  var enabled = false
  private var listener: NWListener?
  private var browser: NWBrowser?
  private var wire: Wire?
  private var retry: Task<Void, Never>?
  private var attempts = 0
  private var endpoint: NWEndpoint?
  private let network = DispatchQueue(label: "sonora.network")
  private let remember: (String, String) throws -> Void
  init(
    _ store: Store,
    remember: @escaping (String, String) throws -> Void = { key, name in
      try Vault.save(key, "pairing")
      UserDefaults.standard.set(name, forKey: "mac")
    }
  ) {
    self.store = store
    self.remember = remember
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
  func rotate() {
    stop()
    code = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    start()
  }
  func stop() {
    enabled = false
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
  func start() {
    guard !enabled else { return }
    attempts = 0
    enabled = true
    status = "Waiting for a device"
    #if os(macOS)
      if code.isEmpty {
        rotate()
        return
      }
      do {
        try Vault.save(code, "pairing")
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
          if self.wire == nil, let saved = UserDefaults.standard.string(forKey: "mac"),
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
    self.endpoint = endpoint
    connect(NWConnection(to: endpoint, using: transport ?? parameters()), server: false)
  }
  func connect(_ connection: NWConnection, server: Bool) {
    guard enabled, wire == nil, let secret = Data(base64Encoded: code), secret.count == 32 else {
      connection.cancel()
      if wire == nil { status = "Paste the Mac pairing key first" }
      return
    }
    let channel = Wire(connection)
    wire = channel
    status = "Authenticating…"
    connection.stateUpdateHandler = { [weak self, weak channel] state in
      Task { @MainActor in
        guard let self, let channel else { return }
        switch state {
        case .waiting(let error): self.status = error.localizedDescription
        case .failed, .cancelled: self.fail(channel, Problem.disconnected)
        default: break
        }
      }
    }
    connection.start(queue: network)
    Task {
      try? await Task.sleep(for: .seconds(15))
      if wire === channel && peer.isEmpty { fail(channel, Problem.disconnected) }
    }
    Task {
      do {
        try await channel.authenticate(key: secret, server: server)
        if server {
          guard case .hello(let name) = try await channel.next() else { throw Problem.mismatch }
          try await channel.send(.ready)
          peer = name
          status = "Connected"
          if store.library.selection.auto { await transmit() }
          // Keep a receive outstanding even when idle so a closed peer frees the listener.
          while wire === channel {
            guard case .ready = try await channel.next(), busy else { throw Problem.invalid }
            await sendLibrary(channel)
          }
        } else {
          try await channel.send(.hello("iPhone"))
          guard case .ready = try await channel.next(), let endpoint else { throw Problem.mismatch }
          try remember(secret.base64EncodedString(), Self.name(endpoint))
          peer = Self.name(endpoint)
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
    wire = nil
    channel.connection.cancel()
    peer = ""
    busy = false
    status = error.localizedDescription
    if let endpoint, enabled, attempts < 3 {
      attempts += 1
      retry = Task {
        do { try await Task.sleep(for: .seconds(3 * attempts)) } catch { return }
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
      for (index, id) in manifest.ids.enumerated() {
        guard let song = db.songs[id] else { throw Problem.invalid }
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
      status = "Synced \(manifest.ids.count) songs"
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
