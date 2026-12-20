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
  #if os(macOS)
    private func category<ID: Hashable, Rows: View>(
      _ title: String, _ path: WritableKeyPath<Selection, Set<ID>>, _ ids: Set<ID>,
      @ViewBuilder rows: @escaping () -> Rows
    ) -> some View {
      let count = model.store.library.selection[keyPath: path].intersection(ids).count
      let all = !ids.isEmpty && count == ids.count
      return DisclosureGroup {
        Button(all ? "Deselect All" : "Select All") {
          model.store.update { $0.selection.setAll(!all, in: path, available: ids) }
        }
        .disabled(ids.isEmpty)
        .accessibilityHint("Changes only the selection in \(title)")
        rows()
      } label: {
        HStack {
          Text(title)
          Spacer()
          Text("\(count) of \(ids.count)").monospacedDigit().foregroundStyle(.secondary)
        }
      }
    }
  #endif
  var body: some View {
    let sync = model.sync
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
            sync.start(allowKeychainPrompt: true)
          }
        }
      }
      if network {
        if let request = sync.request {
          Section("Pair with \(request.name)?") {
            Text(request.comparison).font(.largeTitle.monospacedDigit().bold()).tracking(4)
            Text("Confirm only if both screens show the same number.")
            if let trusted = sync.trusted {
              Text("This will replace \(trusted.name) as your paired device.")
            }
            if !sync.confirming {
              Button("Confirm") { sync.confirm(request.id) }.buttonStyle(.borderedProminent)
            }
            Button("Cancel", role: .cancel) { sync.decline(request.id) }
          }
        } else if let trusted = sync.trusted {
          Section("Paired device") {
            Text(trusted.name)
            Button("Forget device", role: .destructive) { sync.forget() }
          }
        }
        #if os(macOS)
          if sync.request == nil && sync.trusted == nil && !sync.pairingLocked {
            Text("Select this Mac on your iPhone, then confirm on both devices.")
          }
          Section("Sync original files") {
            Text("Sync checks selected songs for missing lyrics using your lyrics provider.").font(.caption)
            Toggle("Sync when connected", isOn: option(\.auto))
            Toggle("Include new imports", isOn: option(\.addNew))
            Toggle("Remove deselected synced songs", isOn: option(\.prune))
            Toggle("Confirm removals on iPhone", isOn: option(\.confirm))
            Button("Sync \(library.selection.manifest(library).ids.count) songs") {
              Task { await sync.transmit() }
            }
            .buttonStyle(.borderedProminent).disabled(sync.peer.isEmpty || sync.busy)
          }
          let songs = model.store.songs
          let artists = Set(songs.map(\.artist))
          let albums = Set(model.store.albums.groups.keys)
          category("Playlists", \.lists, Set(library.lists.map(\.id))) {
            ForEach(library.lists) { list in Toggle(list.name, isOn: pick(\.lists, list.id)) }
          }
          category("Artists", \.artists, artists) {
            ForEach(artists.sorted(), id: \.self) { name in
              Toggle(name, isOn: pick(\.artists, name))
            }
          }
          category("Albums", \.albums, albums) {
            ForEach(albums.sorted(), id: \.self) { name in
              Toggle(name, isOn: pick(\.albums, name))
            }
          }
          category("Songs", \.ids, Set(library.songs.keys)) {
            ForEach(songs) { song in
              Toggle(song.title + " · " + song.artist, isOn: pick(\.ids, song.id))
            }
          }
        #else
          if sync.peer.isEmpty && sync.request == nil {
            Section("Nearby Macs") {
              if sync.nearby.isEmpty { Text("Searching for Macs…") }
              ForEach(sync.nearby, id: \.self) { endpoint in
                Button(Sync.name(endpoint)) { sync.join(endpoint) }.disabled(sync.connecting)
              }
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
      #if os(macOS)
        .onChange(of: network, initial: true) {
          if network { sync.restorePairing() }
        }
      #endif
  }
}

struct SettingsView: View {
  @Environment(Model.self) var model
  @AppStorage("theme") var theme = "Dark"
  @AppStorage("lyricsURL") var endpoint = ""
  @AppStorage("notifications") var notifications = false
  @State var token = ""
  @State var saved = ""
  var body: some View {
    let songs = model.store.songs
    @Bindable var player = model.player
    Form {
      Section("General") {
        Picker("Appearance", selection: $theme) {
          ForEach(["Dark", "Light", "System"], id: \.self) { Text($0) }
        }

        NavigationLink("Wi-Fi Devices & Sync") { Devices() }
      }
      Section("Playback") {
        Slider(value: $player.volume) { Text("Playback volume") }
        Toggle("AutoMix", isOn: $player.autoMix)
        Text("AutoMix can switch songs mid-track when the beat and energy line up. Otherwise it blends near the end. Analysis stays on this device.").font(.caption).foregroundStyle(.secondary)
      }
      #if os(macOS)
        Section("Importing • Spotify and spotDL") {
          Text("Public Spotify links use spotDL’s built-in metadata lookup.")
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
        TextField("Optional licensed HTTPS endpoint", text: $endpoint)
        SecureField("Optional Genius token", text: $token)
          .onAppear {
            if token.isEmpty { token = Vault.read("genius") ?? "" }
          }
        Text(
          "Lyrics lookup sends track details to LRCLIB by default. Sync looks up missing lyrics for selected songs and saves matches on both devices. A custom provider must allow offline transfer."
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
        Text("\(songs.count) songs • \(model.store.albums.groups.count) albums")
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

  struct ImportView: View {
    @Environment(Model.self) var model
    @Bindable var importer: Importer
    @State private var authorized = false
    var body: some View {
      Form {
        Section("Spotify") {
          TextField(
            "Spotify link", text: $importer.link,
            prompt: Text("Paste a playlist, album or track URL")
          )
          .labelsHidden().disabled(importer.running)
          Text("Public Spotify links need no login. SONORA checks YouTube Music first, then verified SoundCloud uploads if needed.").font(
            .caption
          ).foregroundStyle(.secondary)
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
                ForEach(importer.completedTitles) { row in Text(row.text) }
              }
              ForEach(importer.issues) { row in Text(row.text) }
            }
          }
        }
      }.formStyle(.grouped)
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
