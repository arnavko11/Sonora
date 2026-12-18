#if os(macOS)
  import SwiftUI
  import SonoraCore
  import UserNotifications
  import OSLog

  enum ImportFailure: String, LocalizedError {
    case credentials =
      "Enter your Spotify Developer client ID and client secret below. These are different from your Spotify login."
    case keychain =
      "SONORA couldn’t access the Mac Keychain. Unlock it and allow access, then retry."
    case resources =
      "The spotDL worker or dependency list is missing. Reinstall SONORA from the latest Mac package."
    case runtime =
      "The uv launcher is missing or cannot run. Reinstall SONORA from the latest Mac package."
    case network =
      "The importer couldn’t reach a service. Check your internet connection and retry."
    case storage = "There isn’t enough free disk space to prepare the importer."
    case dependencies =
      "Python or spotDL could not start. Check your connection and free disk space, then retry."
    case rejected =
      "Spotify rejected these credentials. Check both values in the Spotify Developer Dashboard."
    case access =
      "Spotify denied access to this item. Check that it’s public and available to your Spotify developer app."
    case limited = "Spotify has temporarily limited requests. Wait before retrying."
    case empty = "Spotify returned no accessible tracks. Check the link and playlist visibility."
    case stopped = "The spotDL worker stopped before completing the import. Retry to continue."
    var errorDescription: String? { rawValue }

    static func provider(_ reason: String?) -> Self {
      switch reason {
      case "credentials": .rejected
      case "access": .access
      case "limited": .limited
      case "network": .network
      case "empty": .empty
      case "dependencies": .dependencies
      default: .stopped
      }
    }
    static func startup(_ diagnostics: String) -> Self {
      let text = diagnostics.lowercased()
      if text.contains("no space left") { return .storage }
      if [
        "failed to fetch", "timed out", "dns error", "certificate", "connection refused",
        "network is unreachable",
      ].contains(where: { text.contains($0) }) {
        return .network
      }
      return .dependencies
    }
  }

  struct SpotifyKeys: Encodable {
    let id: String
    let secret: String
    init(_ id: String?, _ secret: String?) throws {
      self.id = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      self.secret = secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !self.id.isEmpty, !self.secret.isEmpty else { throw ImportFailure.credentials }
    }
    static func load() throws -> Self {
      do { return try Self(Vault.readChecked("client"), Vault.readChecked("secret")) } catch let
        error as ImportFailure
      { throw error } catch { throw ImportFailure.keychain }
    }
    func save() throws {
      do {
        try Vault.save(id, "client")
        try Vault.save(secret, "secret")
      } catch { throw ImportFailure.keychain }
    }
  }

  struct ImportEvent: Decodable {
    let kind: String
    var name, cover, path, source, reason: String?
    var total, pid: Int?
  }
  @MainActor @Observable final class Importer {
    var link = ""
    var title = ""
    var cover: URL?
    var current = ""
    var total = 0
    var complete = 0
    var completedTitles: [String] = []
    var issues: [String] = []
    var process: Process?
    var worker: Int32?
    var cancelled = false
    var running = false
    var failure: ImportFailure?
    func cancel() {
      cancelled = true
      if let worker, getpgid(worker) == worker { kill(-worker, SIGTERM) }
      if let process, process.isRunning { process.terminate() }
    }
    func start(_ store: Store, keys: () throws -> SpotifyKeys = SpotifyKeys.load) async {
      guard !running else { return }
      let input = link.trimmingCharacters(in: .whitespacesAndNewlines)
      guard
        input.range(
          of:
            #"^https://open\.spotify\.com/(intl-[a-z]{2}/)?(playlist|album|track)/[a-zA-Z0-9]{22}(\?[^\s#]*)?$"#,
          options: .regularExpression) != nil
      else {
        store.error = "Enter a Spotify playlist, album or track URL."
        return
      }
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
      running = true
      failure = nil
      cancelled = false
      complete = 0
      completedTitles = []
      issues = []
      total = 0
      title = "Preparing spotDL"
      cover = nil
      current = "Checking Python and dependencies…"
      defer {
        cancel()
        process = nil
        worker = nil
        running = false
        try? FileManager.default.removeItem(at: folder)
      }
      do {
        let login = try keys()
        guard let script = Bundle.main.url(forResource: "importer", withExtension: "py"),
          let deps = Bundle.main.url(forResource: "requirements", withExtension: "txt")
        else { throw ImportFailure.resources }
        try FileManager.default.createDirectory(
          at: folder, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        let task = Process()
        process = task
        let candidates = [
          Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "uv"),
          Bundle.main.url(forAuxiliaryExecutable: "uv"),
          URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
          URL(fileURLWithPath: "/usr/local/bin/uv"),
        ]
        guard
          let uv = candidates.compactMap({ $0 }).first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
          })
        else { throw ImportFailure.runtime }
        task.executableURL = uv
        task.arguments = [
          "run", "--no-config", "--no-project", "--isolated", "--managed-python", "--python",
          "3.12", "--with-requirements", deps.path, script.path, input,
        ]
        task.currentDirectoryURL = folder
        let output = Pipe()
        let credentials = Pipe()
        task.standardOutput = output
        task.standardInput = credentials
        // Classify startup errors without showing raw provider output or persisting logs.
        let diagnostics = folder.appending(path: "startup.log")
        try Data().write(to: diagnostics)
        let log = try FileHandle(forWritingTo: diagnostics)
        defer { try? log.close() }
        task.standardError = log
        do { try task.run() } catch { throw ImportFailure.runtime }
        try credentials.fileHandleForWriting.write(
          contentsOf: JSONEncoder().encode(login))
        try credentials.fileHandleForWriting.close()
        var list: UUID?
        var finished = false
        for try await line in output.fileHandleForReading.bytes.lines {
          if cancelled { break }
          let event = try JSONDecoder().decode(ImportEvent.self, from: Data(line.utf8))
          let name = event.name ?? ""
          Logger().info("spotDL event: \(event.kind,privacy:.public)")
          switch event.kind {
          case "worker":
            if let pid = event.pid { worker = Int32(exactly: pid) }
            current = "Loading spotDL…"
          case "lookup": current = "Requesting Spotify metadata…"
          case "start":
            total = event.total ?? 0
            title = name
            cover = event.cover.flatMap(URL.init(string:))
            if input.contains("/playlist/") {
              let source = String(input.prefix { $0 != "?" })
              var item = store.library.lists.first { $0.source == source } ?? Playlist(name)
              item.source = source
              list = item.id
              if !store.library.lists.contains(where: { $0.id == item.id }) {
                try store.commit { $0.lists.append(item) }
              }
            }
          case "current": current = name
          case "file":
            guard let file = event.path,
              file.range(of: #"^[A-Za-z0-9]+\.mp3$"#, options: .regularExpression) != nil
            else { throw Problem.invalid }
            do {
              _ = try await store.install(
                folder.appending(path: file), spotify: event.source, list: list)
              complete += 1
              completedTitles.append(name)
            } catch { issues.append(name + " • " + error.localizedDescription) }
          case "unavailable": issues.append(name + " • No verified match")
          case "failed": issues.append(name + " • " + (event.reason ?? "Failed"))
          case "fatal":
            throw ImportFailure.provider(event.reason)
          case "done": finished = true
          default: break
          }
        }
        if cancelled {
          current = "Cancelled"
          return
        }
        guard finished else {
          if worker != nil { throw ImportFailure.stopped }
          throw ImportFailure.startup((try? String(contentsOf: diagnostics, encoding: .utf8)) ?? "")
        }
        current = "Finished"
        if UserDefaults.standard.bool(forKey: "notifications") {
          let content = UNMutableNotificationContent()
          content.title = title
          content.body = "Imported \(complete) of \(total)"
          try? await UNUserNotificationCenter.current().add(
            .init(identifier: UUID().uuidString, content: content, trigger: nil))
        }
      } catch {
        if cancelled {
          current = "Cancelled"
          return
        }
        failure = error as? ImportFailure
        title = total == 0 ? "Import couldn’t start" : "Import interrupted"
        current = error.localizedDescription
        issues.append(current)
      }
    }
  }
#endif
