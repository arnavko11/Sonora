#if os(macOS)
  import SwiftUI
  import SonoraCore
  import UserNotifications
  import OSLog

  enum ImportFailure: String, LocalizedError {
    case resources =
      "The spotDL worker or dependency list is missing. Reinstall SONORA from the latest Mac package."
    case runtime =
      "The uv launcher is missing or cannot run. Reinstall SONORA from the latest Mac package."
    case network =
      "The importer couldn’t reach a service. Check your internet connection and retry."
    case storage = "There isn’t enough free disk space to prepare the importer."
    case dependencies =
      "Python or spotDL could not start. Check your connection and free disk space, then retry."
    case access =
      "Spotify did not make this item available. Check that the link is public and opens while signed out."
    case metadata =
      "spotDL couldn’t read the public Spotify metadata. Check the link, network and playlist visibility, then retry."
    case limited = "Spotify has temporarily limited requests. Wait before retrying."
    case empty = "Spotify returned no accessible tracks. Check the link and playlist visibility."
    case stopped = "The spotDL worker stopped before completing the import. Retry to continue."
    var errorDescription: String? { rawValue }

    static func provider(_ reason: String?) -> Self {
      switch reason {
      case "access": .access
      case "metadata": .metadata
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

  struct ImportRow: Identifiable {
    let id = UUID()
    let text: String
    init(_ text: String) { self.text = text }
  }

  struct ImportEvent: Decodable {
    let kind: String
    var name, cover, path, source, reason, provider: String?
    var total, pid: Int?
  }
  @MainActor @Observable final class Importer {
    var link = ""
    var title = ""
    var cover: URL?
    var current = ""
    var total = 0
    var complete = 0
    var completedTitles: [ImportRow] = []
    var issues: [ImportRow] = []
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
    func start(_ store: Store) async {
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
        if !cancelled && process?.isRunning == true { cancel() }
        process = nil
        worker = nil
        running = false
        try? FileManager.default.removeItem(at: folder)
      }
      do {
        guard let script = Bundle.main.url(forResource: "importer", withExtension: "py"),
          let deps = Bundle.main.url(forResource: "requirements", withExtension: "txt")
        else { throw ImportFailure.resources }
        try FileManager.default.createDirectory(
          at: folder, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        // A retry only needs missing tracks. Keep the mapping local to this import.
        var existing: [String: String] = [:]
        if input.contains("/playlist/") {
          let source = String(input.prefix { $0 != "?" })
          if let playlist = store.library.lists.first(where: { $0.source == source }) {
            for id in playlist.ids {
              if let song = store.library.songs[id], let url = song.spotify,
                Media.size(store.file(song)) == song.bytes {
                existing[url] = id
              }
            }
          }
          try JSONEncoder().encode(Array(existing.keys)).write(to: folder.appending(path: "existing.json"))
        }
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
        task.standardOutput = output
        task.standardInput = FileHandle.nullDevice
        // Classify startup errors without showing raw provider output or persisting logs.
        let diagnostics = folder.appending(path: "startup.log")
        try Data().write(to: diagnostics)
        let log = try FileHandle(forWritingTo: diagnostics)
        defer { try? log.close() }
        task.standardError = log
        do { try task.run() } catch { throw ImportFailure.runtime }
        var list: UUID?
        var importedIDs: [String] = []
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
          case "existing":
            guard let url = event.source, let id = existing[url],
              let song = store.library.songs[id], Media.size(store.file(song)) == song.bytes
            else {
              issues.append(ImportRow(name + " • Local copy missing"))
              continue
            }
            importedIDs.append(id)
            complete += 1
            completedTitles.append(ImportRow(name + " • Already in playlist"))
          case "file":
            guard let file = event.path,
              file.range(of: #"^[A-Za-z0-9]+\.mp3$"#, options: .regularExpression) != nil
            else { throw Problem.invalid }
            do {
              let installed = try await store.install(
                folder.appending(path: file), spotify: event.source, list: list)
              importedIDs.append(installed.id)
              complete += 1
              completedTitles.append(ImportRow(name + " • " + (event.provider ?? "YouTube Music")))
            } catch { issues.append(ImportRow(name + " • " + error.localizedDescription)) }
          case "unavailable": issues.append(ImportRow(name + " • No verified match"))
          case "failed": issues.append(ImportRow(name + " • " + (event.reason ?? "Failed")))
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
        if let list, !importedIDs.isEmpty {
          try store.commit { library in
            guard let index = library.lists.firstIndex(where: { $0.id == list }) else { return }
            var seen = Set<String>()
            let ordered = importedIDs + library.lists[index].ids
            let ids = ordered.filter { library.songs[$0] != nil && seen.insert($0).inserted }
            library.lists[index].ids = ids
          }
        }
        current = issues.isEmpty ? "Finished" : "Finished with issues"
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
        issues.append(ImportRow(current))
      }
    }
  }
#endif
