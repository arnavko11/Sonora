import SonoraCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor public final class Session {
  let model: Model?
  let failure: String?
  public init() {
    do {
      #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--preview-mini-player") {
          let preview = Model(try Store(directory: .temporaryDirectory, memory: true))
          var song = Song(id: String(repeating: "a", count: 64), ext: "mp3", bytes: 1,
                          title: "Midnight Drive")
          song.artist = "SONORA"
          song.duration = 180
          song.album = "Midnight Drive"
          preview.store.library.insert(song)
          if ProcessInfo.processInfo.arguments.contains("--preview-populated") {
            var list = Playlist("Late Night")
            list.add(song.id)
            preview.store.library.lists = [list, Playlist("Sunday Morning")]
          }
          preview.expanded = ProcessInfo.processInfo.arguments.contains("--preview-expanded")
          preview.player.queue = Queue()
          preview.player.queue.ids = [song.id]
          model = preview
          failure = nil
          return
        }
      #endif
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
  #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if targetEnvironment(simulator)
      @State private var tab = ProcessInfo.processInfo.arguments.contains("--preview-playlists") ? 2 : 0
    #else
      @State private var tab = 0
    #endif
  #endif
  @AppStorage("network") var network = false
  @Environment(\.scenePhase) var phase
  var body: some View {
    @Bindable var store = model.store
    navigation
      #if os(macOS)
      .safeAreaInset(edge: .bottom) {
        if let song = model.player.song {
          Mini(song: song).padding(.horizontal, 16).padding(.bottom, 8)
        }
      }
      #endif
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
        .allowsHitTesting(!model.expanded)
        .accessibilityHidden(model.expanded)
        .overlay {
          // Keep the artwork, controls and route picker laid out between swipes.
          GeometryReader { viewport in
            PhonePlayer(insets: viewport.safeAreaInsets)
              .environment(\.colorScheme, .dark)
              .accessibilityAction(.escape) { model.expanded = false }
              // Only animate the shell. Content and gesture state must be current
              // on the first frame, even if a tap reverses an in-flight dismissal.
              .animation(reduceMotion ? .linear(duration: 0.1) : .spring(duration: 0.25, bounce: 0.04)) { view in
                view.scaleEffect(model.expanded || reduceMotion ? 1 : 0.32,
                                 anchor: UnitPoint(x: 0.5, y: 0.91))
              }
              .animation(model.expanded || reduceMotion ? .linear(duration: 0.1) : .spring(duration: 0.25, bounce: 0.04)) { view in
                view.opacity(model.expanded ? 1 : 0)
              }
          }
          .allowsHitTesting(model.expanded)
          .accessibilityHidden(!model.expanded)
        }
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
      if #available(iOS 26, *) {
        phoneTabs.tabBarMinimizeBehavior(.onScrollDown).tabViewBottomAccessory {
          if let song = model.player.song {
            PhoneAccessory(song: song)
          }
        }
      } else {
        phoneTabs
      }
    #endif
  }
  #if os(iOS)
    // On older systems reserve space inside each tab, above the tab bar.
    @ViewBuilder func legacyMini(_ index: Int) -> some View {
      if #unavailable(iOS 26) {
        if tab == index, let song = model.player.song {
          Mini(song: song)
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
      }
    }
    var phoneTabs: some View {
      TabView(selection: $tab) {
        Tab("Library", systemImage: "square.stack.fill", value: 0) {
          NavigationStack { PhoneLibrary() }
            .modifier(AlbumZoom())
            .safeAreaInset(edge: .bottom) { legacyMini(0) }
        }
        Tab("Listen Now", systemImage: "play.circle.fill", value: 1) {
          NavigationStack { Page(route: .home).toolbar { tools } }
            .safeAreaInset(edge: .bottom) { legacyMini(1) }
        }
        Tab("Playlists", systemImage: "music.note.list", value: 2) {
          NavigationStack { PhonePlaylists() }
            .safeAreaInset(edge: .bottom) { legacyMini(2) }
        }
        Tab(value: 3, role: .search) {
          NavigationStack {
            Songs(items: model.store.songs.filter { $0.matches(model.query) })
              .searchable(text: $model.query).navigationTitle("Search")
          }
          .safeAreaInset(edge: .bottom) { legacyMini(3) }
        }
      }
    }
  #endif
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
