import SwiftUI
import SonoraCore
import UniformTypeIdentifiers
import AVKit

@MainActor private final class Session: ObservableObject {
  let store: Store
  let player: Player
  let sync: Sync
  init() throws {
    let library = try Store()
    store = library
    player = Player(library)
    sync = Sync(library)
  }
}

public struct Phone15Root: View {
  @State private var session: Session?
  @State private var problem: String?
  public init() {}
  public var body: some View {
    Group {
      if let session {
        PhoneLibrary(store: session.store, player: session.player, sync: session.sync)
      } else if let problem {
        Text(problem).padding()
      } else {
        ProgressView().task {
          do { session = try Session() } catch { problem = error.localizedDescription }
        }
      }
    }.preferredColorScheme(.dark).tint(.pink)
  }
}

private struct Artwork: View {
  let song: Song?
  let size: CGFloat
  private static let cache: NSCache<NSData, UIImage> = {
    let cache = NSCache<NSData, UIImage>()
    cache.totalCostLimit = 16 * 1024 * 1024
    return cache
  }()
  private func image(_ data: Data) -> UIImage? {
    let key = data as NSData
    if let result = Self.cache.object(forKey: key) { return result }
    guard let result = UIImage(data: data) else { return nil }
    Self.cache.setObject(result, forKey: key, cost: Int(result.size.width * result.size.height * 4))
    return result
  }
  var body: some View {
    ZStack {
      if let data = song?.artwork, let image = image(data) {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        LinearGradient(colors: [.pink.opacity(0.7), .purple.opacity(0.4)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundColor(.white)
      }
    }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: min(16, size / 7)))
  }
}

private struct Track: View {
  let song: Song
  var body: some View {
    HStack(spacing: 12) {
      Artwork(song: song, size: 46)
      VStack(alignment: .leading, spacing: 3) {
        Text(song.title).fontWeight(.medium)
        Text(song.artist).font(.subheadline).foregroundColor(.secondary)
      }.lineLimit(1)
      Spacer()
      if song.favorite { Image(systemName: "star.fill").font(.caption).foregroundColor(.pink) }
    }.contentShape(Rectangle())
  }
}

private struct Songs: View {
  @ObservedObject var store: Store
  let player: Player
  let songs: [Song]
  @State private var removing: Song?
  var body: some View {
    ForEach(songs) { song in
      Button { player.play(songs, at: song.id) } label: { Track(song: song) }
        .buttonStyle(.plain)
        .contextMenu {
          Button { player.enqueue([song], next: true) } label: { Label("Play Next", systemImage: "text.insert") }
          Button { player.enqueue([song], next: false) } label: { Label("Play Last", systemImage: "text.append") }
          Button { store.update { $0.songs[song.id]?.favorite.toggle() } } label: {
            Label(song.favorite ? "Remove Favorite" : "Favorite", systemImage: "star")
          }
          Menu("Add to Playlist") {
            ForEach(store.library.lists.filter { !$0.synced }) { list in
              Button(list.name) {
                store.update { db in
                  if let i = db.lists.firstIndex(where: { $0.id == list.id }) { db.lists[i].add(song.id) }
                }
              }
            }
          }
          Button("Delete from Library…", role: .destructive) { removing = song }
        }
    }
    .alert(item: $removing) { song in
      Alert(title: Text("Delete “" + song.title + "”?"),
            message: Text("This removes the copy in Sonora and its playlist entries."),
            primaryButton: .destructive(Text("Delete")) {
              do { try store.delete([song.id]) } catch { store.error = error.localizedDescription }
            }, secondaryButton: .cancel())
    }
  }
}

private struct PhoneLibrary: View {
  @ObservedObject var store: Store
  let player: Player
  let sync: Sync
  @State private var search = ""
  @State private var importing = false
  @State private var settings = false
  @State private var expanded = false
  @State private var playlistName = ""
  private var results: [Song] {
    if search.isEmpty { return store.songs }
    return store.songs.filter { [$0.title, $0.artist, $0.album].contains { $0.localizedCaseInsensitiveContains(search) } }
  }
  var body: some View {
    NavigationView {
      List {
        if search.isEmpty {
          NavigationLink {
            List {
              ForEach(store.albums.recent, id: \.self) { key in
                let tracks = store.albums.groups[key] ?? []
                NavigationLink {
                  List { Songs(store: store, player: player, songs: tracks) }.navigationTitle(tracks.first?.album ?? key)
                } label: {
                  HStack {
                    Artwork(song: tracks.first, size: 54)
                    VStack(alignment: .leading) {
                      Text(tracks.first?.album ?? key)
                      Text(tracks.first?.albumCredit ?? "").foregroundColor(.secondary)
                    }.lineLimit(1)
                  }
                }
              }
            }.navigationTitle("Albums")
          } label: { Label("Albums", systemImage: "square.stack") }
          NavigationLink {
            List {
              HStack {
                TextField("New playlist", text: $playlistName)
                Button("Create") {
                  store.update { $0.lists.append(Playlist(playlistName)) }
                  playlistName = ""
                }.disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
              }
              ForEach(store.library.lists) { list in
                NavigationLink(list.name) {
                  List {
                    Songs(store: store, player: player, songs: list.ids.compactMap { store.library.songs[$0] })
                  }.navigationTitle(list.name)
                }
              }
            }.navigationTitle("Playlists")
          } label: { Label("Playlists", systemImage: "music.note.list") }
          NavigationLink {
            List { Songs(store: store, player: player, songs: store.songs.filter(\.favorite)) }
              .navigationTitle("Favorites")
          } label: { Label("Favorites", systemImage: "star") }
        }
        if store.songs.isEmpty {
          Section {
            Button("Import Music") { importing = true }
            Button("Sync with Mac") { settings = true }
          } footer: { Text("Choose audio from Files or transfer your library over Wi-Fi.") }
        } else {
          Section("Songs") { Songs(store: store, player: player, songs: results) }
        }
        if !store.status.isEmpty { Text(store.status).font(.footnote).foregroundColor(.secondary) }
      }
      .navigationTitle("Library")
      .searchable(text: $search, prompt: "Songs, artists, albums")
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Button { settings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button { importing = true } label: { Image(systemName: "plus") }.accessibilityLabel("Import Music")
        }
      }
    }
    .navigationViewStyle(.stack)
    .safeAreaInset(edge: .bottom, spacing: 0) { Mini(player: player, expanded: $expanded) }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .folder], allowsMultipleSelection: true) { result in
      Task { do { await store.importFiles(try result.get()) } catch { store.error = error.localizedDescription } }
    }
    .sheet(isPresented: $expanded) { NowPlaying(player: player, store: store) }
    .sheet(isPresented: $settings) { Settings(player: player, sync: sync) }
    .alert("Sonora", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
      Button("OK") { store.error = nil }
    } message: { Text(store.error ?? "") }
    .onChange(of: store.library.songs.count) { _ in player.reconcile() }
    #if DEBUG && targetEnvironment(simulator)
    .task {
      if ProcessInfo.processInfo.arguments.contains("--check-playback") {
        do { try await checkPlayback(store, player) } catch { store.error = error.localizedDescription }
      }
    }
    #endif
  }
}

private struct Settings: View {
  @Environment(\.dismiss) var dismiss
  @ObservedObject var player: Player
  @ObservedObject var sync: Sync
  var body: some View {
    NavigationView {
      Form {
        Section("Playback") { Toggle("AutoMix", isOn: $player.autoMix) }
        Section("Mac Sync") {
          Text(sync.status)
          Button(sync.enabled ? "Disconnect" : "Find Macs") {
            if sync.enabled { sync.stop() } else { sync.start(allowKeychainPrompt: true) }
          }
          if let request = sync.request {
            Text("Check that this code matches on " + request.name)
            Text(request.comparison).font(.title.monospacedDigit())
            Button("Confirm") { sync.confirm(request.id) }.disabled(sync.confirming)
            Button("Cancel", role: .cancel) { sync.decline(request.id) }
          } else if sync.peer.isEmpty {
            ForEach(sync.nearby, id: \.self) { endpoint in
              Button(Sync.name(endpoint)) { sync.join(endpoint) }.disabled(sync.connecting)
            }
          }
          if let trusted = sync.trusted {
            Button("Forget " + trusted.name, role: .destructive) { sync.forget() }
          }
          if !sync.pending.isEmpty {
            Button("Remove \(sync.pending.count) deselected songs", role: .destructive) {
              do {
                try player.store.delete(sync.pending.intersection(player.store.library.removals(keeping: [])))
                sync.pending = []
              } catch { player.store.error = error.localizedDescription }
            }
            Button("Keep Songs") { sync.pending = [] }
          }
        }
      }.navigationTitle("Settings").toolbar { Button("Done") { dismiss() } }
    }.navigationViewStyle(.stack)
  }
}

private struct Mini: View {
  @ObservedObject var player: Player
  @Binding var expanded: Bool
  var body: some View {
    if let song = player.song {
      HStack {
        Button { expanded = true } label: { Track(song: song) }
        Button { player.toggle() } label: {
          Image(systemName: player.playing ? "pause.fill" : "play.fill").frame(width: 42, height: 44)
        }
        Button { player.step(1) } label: { Image(systemName: "forward.fill").frame(width: 42, height: 44) }
      }.buttonStyle(.plain).padding(.horizontal).padding(.vertical, 8).background(.ultraThinMaterial)
    }
  }
}

private struct NowPlaying: View {
  @Environment(\.dismiss) var dismiss
  @ObservedObject var player: Player
  @ObservedObject var store: Store
  @State private var panel = 0
  @State private var scrub: Double?
  var body: some View {
    GeometryReader { geometry in
      if let song = player.song {
        VStack(spacing: 14) {
          Button { dismiss() } label: { Capsule().fill(Color.secondary).frame(width: 52, height: 5).padding(10) }
            .accessibilityLabel("Close")
          Group {
            if panel == 1 {
              List {
                ForEach(Array(player.queue.ids.dropFirst(player.queue.index + 1).enumerated()), id: \.offset) { index, id in
                  if let track = store.library.songs[id] {
                    Button {
                      player.queue.index += index + 1
                      player.loadFromStart()
                    } label: { Track(song: track) }
                  }
                }.onMove { player.moveUpcoming($0, to: $1) }.onDelete { player.removeUpcoming($0) }
              }.listStyle(.plain)
            } else if panel == 2 {
              ScrollView {
                if let lyrics = song.lyrics {
                  Text(lyrics.lines.map(\.text).joined(separator: "\n")).font(.title2)
                } else {
                  Button(store.lyricsState[song.id] ?? "Look Up Lyrics") { store.lookup(song) }
                }
              }
            } else {
              Artwork(song: song, size: max(80, min(geometry.size.width - 48, geometry.size.height - 300)))
                .gesture(DragGesture().onEnded { value in
                  let distance = value.translation
                  if abs(distance.width) > 55 && abs(distance.width) > abs(distance.height) {
                    player.step(distance.width < 0 ? 1 : -1)
                  }
                })
            }
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
          VStack(alignment: .leading, spacing: 3) {
            Text(song.title).font(.title2.bold())
            Text(song.artist).foregroundColor(.secondary)
          }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
          Slider(value: Binding(get: { scrub ?? min(player.position, song.duration) }, set: { scrub = $0 }),
                 in: 0...song.duration, onEditingChanged: { editing in
            if !editing, let target = scrub { player.seek(target); scrub = nil }
          }).accessibilityLabel("Playback position")
          HStack(spacing: 42) {
            Button { player.step(-1) } label: { Image(systemName: "backward.fill") }
            Button { player.toggle() } label: {
              Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.largeTitle).frame(width: 52, height: 52)
            }
            Button { player.step(1) } label: { Image(systemName: "forward.fill") }
          }.font(.title)
          HStack {
            Button { player.shuffleUpcoming() } label: { Image(systemName: "shuffle") }
            Spacer()
            Button { panel = panel == 2 ? 0 : 2 } label: { Image(systemName: "quote.bubble") }
              .foregroundColor(panel == 2 ? .pink : .white)
            Spacer()
            Button { panel = panel == 1 ? 0 : 1 } label: { Image(systemName: "list.bullet") }
              .foregroundColor(panel == 1 ? .pink : .white)
            Spacer()
            Button { player.cycleRepeat() } label: {
              Image(systemName: player.queue.mode == .one ? "repeat.1" : "repeat")
            }.foregroundColor(player.queue.mode == .off ? .white : .pink)
          }.font(.title3).frame(height: 44)
        }
        .buttonStyle(.plain).padding(.horizontal, 24)
        .background(LinearGradient(colors: [.purple.opacity(0.28), .black], startPoint: .top, endPoint: .bottom))
        .onChange(of: song.id) { _ in scrub = nil }
      }
    }
  }
}
