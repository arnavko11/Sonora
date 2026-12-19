import SonoraCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor public final class Session {
  let model: Model?
  let failure: String?
  public init() {
    do {
      model = Model(try Store())
      failure = nil
    } catch {
      model = nil
      failure = error.localizedDescription
    }
  }
}
@MainActor @Observable final class Model {
  let store: Store
  let player: Player
  let sync: Sync
  #if os(macOS)
    let importer = Importer()
  #endif
  var picker = false
  var expanded = false
  var preferences = false
  var route: Route? = .home
  var editing: Song?
  var deleting: Set<String> = []
  var query = ""
  init(_ store: Store) {
    self.store = store
    player = Player(store)
    sync = Sync(store)
    player.reconcile()
  }
  func favorite(_ song: Song) {
    store.update { $0.songs[song.id]?.favorite.toggle() }
  }
}

enum Route: String, Identifiable, CaseIterable {
  case home = "Listen Now"
  case added = "Recently Added"
  case played = "Recently Played"
  case songs = "Songs"
  case albums = "Albums"
  case artists = "Artists"
  case genres = "Genres"
  case playlists = "All Playlists"
  case spotify = "Imported Spotify Playlists"
  case favorites = "Favorites"
  case custom = "User Playlists"
  case lyrics = "Lyrics"
  case activity = "Import Activity"
  case devices = "Connected Devices"
  case settings = "Settings"
  var id: String { rawValue }
  var symbol: String {
    switch self {
    case .home: "play.circle.fill"
    case .added: "clock.badge.plus"
    case .played: "clock.arrow.circlepath"
    case .songs: "music.note"
    case .albums: "square.stack"
    case .artists: "music.mic"
    case .genres: "guitars"
    case .playlists: "music.note.list"
    case .spotify: "arrow.down.circle"
    case .favorites: "heart.fill"
    case .custom: "person.crop.square"
    case .lyrics: "quote.bubble"
    case .activity: "tray.and.arrow.down"
    case .devices: "iphone.radiowaves.left.and.right"
    case .settings: "gearshape"
    }
  }
  static let library: [Self] = [.home, .added, .played, .songs, .albums, .artists, .genres]
  static let lists: [Self] = [.playlists, .spotify, .favorites, .custom]
  var label: some View { Label(rawValue, systemImage: symbol) }
}

public struct Root: View {
  let session: Session
  @AppStorage("theme") var theme = "Dark"
  public init(session: Session) { self.session = session }
  public var body: some View {
    Group {
      if let model = session.model {
        Shell(model: model).environment(model)
      } else {
        ContentUnavailableView(
          "Library unavailable", systemImage: "exclamationmark.triangle",
          description: Text(session.failure ?? ""))
      }
    }
    .preferredColorScheme(theme == "System" ? nil : (theme == "Dark" ? .dark : .light))
    .tint(.pink)
  }
}

struct Shell: View {
  @Bindable var model: Model
  @AppStorage("network") var network = false
  @Environment(\.scenePhase) var phase
  var body: some View {
    @Bindable var store = model.store
    navigation
      .safeAreaInset(edge: .bottom) {
        if let song = model.player.song {
          Mini(song: song).padding(.horizontal, 16).padding(.bottom, 8)
        }
      }
      .fileImporter(
        isPresented: $model.picker, allowedContentTypes: types, allowsMultipleSelection: true
      ) { result in
        do {
          let urls = try result.get()
          Task { await store.importFiles(urls) }
        } catch { store.error = error.localizedDescription }
      }
      .sheet(item: $model.editing) { song in EditSong(song: song) }
      .sheet(isPresented: $model.preferences) {
        NavigationStack { SettingsView().toolbar { Button("Done") { model.preferences = false } } }
      }
      #if os(iOS)
        .fullScreenCover(isPresented: $model.expanded) { NowPlaying() }
      #else
        .allowsHitTesting(!model.expanded)
        .accessibilityHidden(model.expanded)
        .toolbar(model.expanded ? .hidden : .automatic, for: .windowToolbar)
        .overlay {
          if model.expanded {
            NowPlaying().background(.black).transition(.move(edge: .bottom))
              .onExitCommand { model.expanded = false }
          }
        }
        .animation(.spring(duration: 0.36), value: model.expanded)
        .alert("Pair a device?", isPresented: Binding(
          get: { model.sync.request != nil && !model.sync.confirming && model.route != .devices
            && !model.preferences }, set: { _ in }), presenting: model.sync.request
        ) { request in
          Button("Confirm") { model.sync.confirm(request.id) }
          Button("Cancel", role: .cancel) { model.sync.decline(request.id) }
        } message: { request in
          Text("Confirm only if \(request.name) also shows \(request.comparison). This replaces any previous pairing.")
        }
        .dropDestination(for: URL.self) { urls, _ in
          Task { await store.importFiles(urls) }
          return true
        }
      #endif
      .confirmationDialog(
        "Delete \(model.deleting.count) songs and their audio files?",
        isPresented: Binding(
          get: { !model.deleting.isEmpty }, set: { if !$0 { model.deleting = [] } }),
        titleVisibility: .visible
      ) {
        Button("Delete from library", role: .destructive) {
          do { try store.delete(model.deleting) } catch { store.error = error.localizedDescription }
        }
      }
      .alert(
        "SONORA", isPresented: Binding(get: { store.error != nil }, set: { _ in store.error = nil })
      ) {
        Button("OK") {}
      } message: {
        Text(store.error ?? "")
      }
      .onChange(of: store.library.songs.count) { model.player.reconcile() }
      .onChange(of: network, initial: true) {
        if network { model.sync.start() } else { model.sync.stop() }
      }
      .onChange(of: phase) {
        if phase == .active && network && model.sync.peer.isEmpty && !model.sync.connecting {
          model.sync.stop()
          model.sync.start()
        }
        model.player.persist()
      }
  }
  var types: [UTType] {
    #if os(macOS)
      [.audio, .folder]
    #else
      [.audio]
    #endif
  }
  @ViewBuilder var navigation: some View {
    #if os(macOS)
      NavigationSplitView {
        List(selection: $model.route) {
          Section("Library") { ForEach(Route.library) { $0.label.tag($0) } }
          Section("Playlists") { ForEach(Route.lists) { $0.label.tag($0) } }
          Section("Other") {
            ForEach([Route.lyrics, .activity, .devices, .settings]) { $0.label.tag($0) }
          }
        }.listStyle(.sidebar).navigationSplitViewColumnWidth(min: 205, ideal: 235)
          .safeAreaInset(edge: .bottom) {
            Text(model.store.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
              .padding()
          }
      } detail: {
        NavigationStack {
          Page(route: model.query.isEmpty ? model.route ?? .home : .songs)
            .toolbar { Button("Import Files", systemImage: "plus") { model.picker = true } }
        }.id(model.route)
      }.searchable(text: $model.query, prompt: "Songs, albums, artists")
        .frame(minWidth: 860, minHeight: 590)
    #else
      TabView {
        NavigationStack { Page(route: .home).toolbar { tools } }.tabItem { Route.home.label }
        NavigationStack {
          List {
            ForEach(Array(Route.library.dropFirst()) + [.favorites, .devices]) { item in
              NavigationLink {
                Page(route: item)
              } label: {
                item.label
              }
            }
            Button("Import from Files", systemImage: "folder.badge.plus") { model.picker = true }
            Text(model.store.status).font(.caption)
          }.navigationTitle("Library").toolbar { tools }
        }.tabItem { Label("Library", systemImage: "square.stack") }
        NavigationStack { Page(route: .playlists) }.tabItem {
          Label("Playlists", systemImage: "music.note.list")
        }
        NavigationStack {
          Songs(items: model.store.songs.filter { $0.matches(model.query) }).searchable(
            text: $model.query
          ).navigationTitle("Search")
        }.tabItem { Label("Search", systemImage: "magnifyingglass") }
      }
    #endif
  }
  var tools: some View { Button("Settings", systemImage: "gearshape") { model.preferences = true } }
}

extension Song {
  func matches(_ text: String) -> Bool {
    text.isEmpty
      || [title, artist, album, genre].contains { $0.localizedCaseInsensitiveContains(text) }
  }
}
struct Page: View {
  @Environment(Model.self) var model
  let route: Route
  var body: some View {
    content.navigationTitle(route.rawValue)
  }
  @ViewBuilder var content: some View {
    let songs = model.store.songs
    switch route {
    case .home: Home()
    case .added: Songs(items: songs)
    case .played: Songs(items: songs.history)
    case .songs: Songs(items: songs.filter { $0.matches(model.query) }, sortable: true)
    case .favorites: Songs(items: songs.filter(\.favorite))
    case .albums, .artists, .genres: Collections(route: route)
    case .playlists, .spotify, .custom: Lists(route: route)
    case .lyrics: LyricsView()
    case .devices: Devices()
    case .settings: SettingsView()
    case .activity:
      #if os(macOS)
        ImportView(importer: model.importer)
      #else
        EmptyView()
      #endif
    }
  }
}
extension Array where Element == Song {
  var history: [Song] {
    filter { $0.played != nil }.sorted { ($0.played ?? .distantPast) > ($1.played ?? .distantPast) }
  }
}
