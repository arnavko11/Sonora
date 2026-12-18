#if os(macOS)
  import SwiftUI
  import SonoraCore
  import UserNotifications
  import OSLog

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
        guard let script = Bundle.main.url(forResource: "importer", withExtension: "py"),
          let deps = Bundle.main.url(forResource: "requirements", withExtension: "txt"),
          let id = Vault.read("client"), !id.isEmpty, let secret = Vault.read("secret"),
          !secret.isEmpty
        else { throw Problem.setup }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let task = Process()
        process = task
        task.executableURL =
          Bundle.main.url(forAuxiliaryExecutable: "uv")
          ?? URL(fileURLWithPath: "/opt/homebrew/bin/uv")
        task.arguments = [
          "run", "--no-config", "--no-project", "--isolated", "--managed-python", "--python",
          "3.12", "--with-requirements", deps.path, script.path, input,
        ]
        task.currentDirectoryURL = folder
        let output = Pipe()
        let credentials = Pipe()
        task.standardOutput = output
        task.standardInput = credentials
        task.standardError = FileHandle.nullDevice
        try task.run()
        try credentials.fileHandleForWriting.write(
          contentsOf: JSONEncoder().encode(["id": id, "secret": secret]))
        try credentials.fileHandleForWriting.close()
        var list: UUID?
        var finished = false
        for try await line in output.fileHandleForReading.bytes.lines {
          if cancelled { break }
          let event = try JSONDecoder().decode(ImportEvent.self, from: Data(line.utf8))
          let name = event.name ?? ""
          Logger().info("spotDL event: \(event.kind,privacy:.public)")
          switch event.kind {
          case "worker": if let pid = event.pid { worker = Int32(exactly: pid) }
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
            throw NSError(
              domain: "spotDL", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "spotDL • " + (event.reason ?? "Failed")])
          case "done": finished = true
          default: break
          }
        }
        if cancelled {
          current = "Cancelled"
          return
        }
        guard finished else { throw Problem.setup }
        current = "Finished"
        if UserDefaults.standard.bool(forKey: "notifications") {
          let content = UNMutableNotificationContent()
          content.title = title
          content.body = "Imported \(complete) of \(total)"
          try? await UNUserNotificationCenter.current().add(
            .init(identifier: UUID().uuidString, content: content, trigger: nil))
        }
      } catch { current = cancelled ? "Cancelled" : error.localizedDescription }
    }
  }
#endif
