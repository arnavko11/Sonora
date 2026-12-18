import SonoraCore
import SwiftUI

#if os(macOS)
  import UserNotifications
#endif

struct Devices: View {
  @Environment(Model.self) var model
  @AppStorage("network") var network = false
  func option<T>(_ path: WritableKeyPath<Selection, T>) -> Binding<T> {
    Binding(
      get: { model.store.library.selection[keyPath: path] },
      set: { value in model.store.update { $0.selection[keyPath: path] = value } })
  }
  func pick<T: Hashable>(_ path: WritableKeyPath<Selection, Set<T>>, _ id: T) -> Binding<Bool> {
    let values = option(path)
    return Binding(
      get: { values.wrappedValue.contains(id) },
      set: { selected in
        if selected { values.wrappedValue.insert(id) } else { values.wrappedValue.remove(id) }
      })
  }
  var body: some View {
    @Bindable var sync = model.sync
    let library = model.store.library
    Form {
      Section("Local network") {
        Toggle("Enable wireless sync", isOn: $network)
        Toggle("Require Wi-Fi interface", isOn: option(\.wifiOnly)).onChange(
          of: library.selection.wifiOnly
        ) {
          if network {
            sync.stop()
            sync.start()
          }
        }
        Text(sync.status).foregroundStyle(.secondary)
        if !sync.peer.isEmpty { Label(sync.peer, systemImage: "checkmark.circle.fill") }
        if let date = library.lastSync { Text("Last sync • " + date.formatted()) }
        Text("Keep SONORA open on iPhone until the transfer finishes.").font(.caption)
        if network {
          Button("Reconnect") {
            sync.stop()
            sync.start()
          }
        }
      }
      if network {
        #if os(macOS)
          Section("Pair one iPhone") {
            Text(
              "Copy this private key to your iPhone using a trusted channel. Anyone with the key can receive your selection."
            )
            Button("Copy pairing key for one minute") {
              let pasteboard = NSPasteboard.general
              pasteboard.clearContents()
              pasteboard.setString(sync.code, forType: .string)
              let revision = pasteboard.changeCount
              Task {
                try? await Task.sleep(for: .seconds(60))
                if pasteboard.changeCount == revision { pasteboard.clearContents() }
              }
            }
            Button("Forget device and change key") { sync.rotate() }
          }
          Section("Sync original files") {
            Toggle("Sync when connected", isOn: option(\.auto))
            Toggle("Include new imports", isOn: option(\.addNew))
            Toggle("Remove deselected synced songs", isOn: option(\.prune))
            Toggle("Confirm removals on iPhone", isOn: option(\.confirm))
            Button("Sync \(library.selection.manifest(library).ids.count) songs") {
              Task { await sync.transmit() }
            }
            .buttonStyle(.borderedProminent).disabled(sync.peer.isEmpty || sync.busy)
          }
          DisclosureGroup("Playlists") {
            ForEach(library.lists) { list in Toggle(list.name, isOn: pick(\.lists, list.id)) }
          }
          DisclosureGroup("Artists") {
            ForEach(Set(model.store.songs.map(\.artist)).sorted(), id: \.self) { name in
              Toggle(name, isOn: pick(\.artists, name))
            }
          }
          DisclosureGroup("Albums") {
            ForEach(Set(model.store.songs.map(\.albumKey)).sorted(), id: \.self) { name in
              Toggle(name, isOn: pick(\.albums, name))
            }
          }
          DisclosureGroup("Songs") {
            ForEach(model.store.songs) { song in
              Toggle(song.title + " · " + song.artist, isOn: pick(\.ids, song.id))
            }
          }
        #else
          Section("Pair with Mac") {
            SecureField("Paste private pairing key", text: $sync.code).textInputAutocapitalization(
              .never)
            ForEach(sync.nearby, id: \.self) { endpoint in
              Button(Sync.name(endpoint)) { sync.join(endpoint) }.disabled(!sync.peer.isEmpty)
            }
            Button("Forget Mac") {
              sync.stop()
              sync.code = ""
              try? Vault.save("", "pairing")
              UserDefaults.standard.removeObject(forKey: "mac")
              network = false
            }
          }
          if !sync.pending.isEmpty {
            Section("Remove \(sync.pending.count) deselected songs?") {
              Button("Delete synced copies", role: .destructive) {
                do {
                  try model.store.delete(
                    sync.pending.intersection(model.store.library.removals(keeping: [])))
                  sync.pending = []
                } catch { model.store.error = error.localizedDescription }
              }
              Button("Keep songs") { sync.pending = [] }
            }
          }
        #endif
      }
    }.formStyle(.grouped).navigationTitle("Wi-Fi Sync")
  }
}

struct SettingsView: View {
  @Environment(Model.self) var model
  @AppStorage("theme") var theme = "Dark"
  @AppStorage("lyricsURL") var endpoint = ""
  @AppStorage("notifications") var notifications = false
  @State var token = Vault.read("genius") ?? ""
  @State var saved = ""
  var body: some View {
    let songs = model.store.songs
    @Bindable var player = model.player
    Form {
      Section("General") {
        Picker("Appearance", selection: $theme) {
          ForEach(["Dark", "Light", "System"], id: \.self) { Text($0) }
        }
        Slider(value: $player.volume) { Text("Playback volume") }
        NavigationLink("Wi-Fi Devices & Sync") { Devices() }
      }
      #if os(macOS)
        Section("Importing • Spotify and spotDL") {
          SpotifySetup()
          Text("spotDL 4.6.0 • Python 3.12 and FFmpeg are provisioned on first import.")
          Toggle("Notify when imports finish", isOn: $notifications).onChange(of: notifications) {
            if notifications {
              Task {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                  .alert
                ])
              }
            }
          }
        }
      #endif
      Section("Lyrics") {
        TextField("Licensed HTTPS endpoint", text: $endpoint)
        SecureField("Optional Genius token", text: $token)
        Text(
          "Only Spotify imports request lyrics automatically. Timed lines come from the licensed provider. No audio is uploaded for alignment."
        ).font(.caption)
        Button("Save Genius token") {
          do {
            try Vault.save(token, "genius")
            saved = "Saved in Keychain"
          } catch { saved = error.localizedDescription }
        }
        Text(saved).font(.caption)
      }
      Section("Library storage") {
        let audio = songs.reduce(Int64(0)) { $0 + $1.bytes }
        let art = songs.reduce(0) { $0 + ($1.artwork?.count ?? 0) }
        let words = songs.compactMap(\.lyrics).reduce(0) {
          $0 + ((try? JSONEncoder().encode($1).count) ?? 0)
        }
        Text("\(songs.count) songs • \(Set(songs.map(\.albumKey)).count) albums")
        storage("Audio", audio)
        storage("Artwork", Int64(art))
        storage("Lyrics", Int64(words))
        storage("Total media", audio + Int64(art + words))
      }
      #if os(macOS)
        Section("Keyboard shortcuts") {
          Text("⌘O  Import files     ⌘→  Next     ⌘←  Previous     Space  Play / pause")
        }
      #endif
      Text("SONORA 1.0 • Personal music library").foregroundStyle(.secondary)
    }.formStyle(.grouped).navigationTitle("Settings")
  }
  func storage(_ title: String, _ bytes: Int64) -> some View {
    LabeledContent(title, value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
  }
}

#if os(macOS)
  struct SpotifySetup: View {
    @State private var client = Vault.read("client") ?? ""
    @State private var secret = Vault.read("secret") ?? ""
    @State private var message = ""
    var onSave: () -> Void = {}
    var body: some View {
      Text(
        "Use the client ID and secret from your Spotify developer app. SONORA saves them in your Mac Keychain."
      ).font(.callout)
      Link(
        "Open Spotify Developer Dashboard",
        destination: URL(string: "https://developer.spotify.com/dashboard")!)
      TextField("Client ID", text: $client)
      SecureField("Client secret", text: $secret)
      Button("Save Spotify credentials") {
        do {
          try SpotifyKeys(client, secret).save()
          message = "Saved in Keychain"
          onSave()
        } catch { message = error.localizedDescription }
      }
      if !message.isEmpty { Text(message).font(.callout) }
    }
  }

  struct ImportView: View {
    @Environment(Model.self) var model
    @Bindable var importer: Importer
    @State private var authorized = false
    @State private var showSetup = false
    var body: some View {
      Form {
        Section("Spotify") {
          TextField(
            "Spotify link", text: $importer.link,
            prompt: Text("Paste a playlist, album or track URL")
          )
          .labelsHidden().disabled(importer.running)
          DisclosureGroup("Spotify credentials", isExpanded: $showSetup) {
            SpotifySetup {
              showSetup = false
              if importer.failure == .credentials || importer.failure == .rejected {
                importer.failure = nil
                importer.title = ""
              }
            }
          }.disabled(importer.running)
          Toggle(
            "I have permission to download these recordings from the matched source.",
            isOn: $authorized
          ).disabled(importer.running)
          if importer.running {
            Button("Cancel") { importer.cancel() }
          } else {
            Button(importer.issues.isEmpty ? "Import" : "Retry import") {
              Task {
                await importer.start(model.store)
                if importer.failure == .credentials || importer.failure == .rejected {
                  showSetup = true
                }
              }
            }.buttonStyle(.borderedProminent).disabled(!authorized || importer.link.isEmpty)
          }
        }
        if !importer.title.isEmpty {
          Section(importer.title) {
            if let cover = importer.cover {
              AsyncImage(url: cover) { image in
                image.resizable().scaledToFit()
              } placeholder: {
                ProgressView()
              }.frame(height: 140)
            }
            if importer.total == 0 {
              if importer.running { ProgressView().controlSize(.small) }
              Text(importer.current).fixedSize(horizontal: false, vertical: true).textSelection(
                .enabled)
            } else {
              Text(importer.current)
              ProgressView(
                value: Double(importer.complete + importer.issues.count),
                total: Double(max(importer.total, 1)))
              Text(
                "\(importer.complete) imported • \(importer.total) tracks • \(importer.issues.count) issues"
              )
              DisclosureGroup("Completed tracks") {
                ForEach(importer.completedTitles.indices, id: \.self) {
                  Text(importer.completedTitles[$0])
                }
              }
              ForEach(importer.issues.indices, id: \.self) { Text(importer.issues[$0]) }
            }
          }
        }
      }.formStyle(.grouped).onAppear { showSetup = (try? SpotifyKeys.load()) == nil }
    }
  }
  public struct Preferences: View {
    let session: Session
    public init(session: Session) { self.session = session }
    public var body: some View {
      if let model = session.model {
        NavigationStack { SettingsView() }.environment(model).frame(width: 560, height: 640)
      }
    }
  }
  public struct PlaybackCommands: Commands {
    let session: Session
    public init(session: Session) { self.session = session }
    public var body: some Commands {
      CommandMenu("Playback") {
        Button("Play / Pause") { session.model?.player.toggle() }.keyboardShortcut(
          .space, modifiers: [])
        Button("Next") { session.model?.player.step(1) }.keyboardShortcut(.rightArrow)
        Button("Previous") { session.model?.player.step(-1) }.keyboardShortcut(.leftArrow)
        Button("Import Files") { session.model?.picker = true }.keyboardShortcut("o")
      }
    }
  }
  public struct MenuControls: View {
    let session: Session
    public init(session: Session) { self.session = session }
    public var body: some View {
      if let player = session.model?.player {
        Text(player.song?.title ?? "SONORA")
        Button(player.playing ? "Pause" : "Play") { player.toggle() }
        Button("Next") { player.step(1) }
        Button("Previous") { player.step(-1) }
      }
    }
  }
#endif
