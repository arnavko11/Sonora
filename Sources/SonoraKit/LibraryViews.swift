import SonoraCore
import SwiftUI

extension View {
  @ViewBuilder func glass(_ radius: CGFloat = 24) -> some View {
    #if compiler(>=6.2)
      if #available(macOS 26, iOS 26, *) {
        glassEffect(.regular, in: .rect(cornerRadius: radius))
      } else {
        background(.regularMaterial, in: .rect(cornerRadius: radius))
      }
    #else
      background(.regularMaterial, in: .rect(cornerRadius: radius))
    #endif
  }
}

struct PlayerBackdrop: View {
  var body: some View {
    LinearGradient(
      colors: [Color(red: 0.20, green: 0.18, blue: 0.21), Color(white: 0.085)],
      startPoint: .topLeading, endPoint: .bottomTrailing)
  }
}

struct Cover: View {
  #if os(iOS)
    // Key by content so replacing a song's artwork never leaves stale thumbnails.
    private static let images: NSCache<NSData, UIImage> = {
      let cache = NSCache<NSData, UIImage>()
      cache.countLimit = 96
      cache.totalCostLimit = 48 * 1024 * 1024
      return cache
    }()
  #endif

  private func artwork(_ data: Data) -> PlatformImage? {
    #if os(iOS)
      let key = data as NSData
      if let cached = Self.images.object(forKey: key) { return cached }
      guard let image = UIImage(data: data) else { return nil }
      let pixels = image.size.width * image.size.height * image.scale * image.scale
      Self.images.setObject(image, forKey: key, cost: Int(pixels * 4) + data.count)
      return image
    #else
      return PlatformImage(data: data)
    #endif
  }

  let song: Song?
  var radius: CGFloat = 14
  var body: some View {
    Color.clear.aspectRatio(1, contentMode: .fit).overlay {
      if let data = song?.artwork, let image = artwork(data) {
        #if os(macOS)
          Image(nsImage: image).resizable().scaledToFill()
        #else
          Image(uiImage: image).resizable().scaledToFill()
        #endif
      } else {
        let hue =
          Double(song?.albumKey.utf8.reduce(0) { $0 + Int($1) } ?? 327).truncatingRemainder(
            dividingBy: 360) / 360
        LinearGradient(
          colors: [Color(hue: hue, saturation: 0.66, brightness: 1), .indigo, .black],
          startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .overlay {
          Image(systemName: "waveform").resizable().scaledToFit().scaleEffect(0.44).foregroundStyle(
            .white.opacity(0.9))
        }
      }
    }.clipShape(.rect(cornerRadius: radius)).accessibilityHidden(true)
  }
}
struct Home: View {
  @Environment(Model.self) var model
  var body: some View {
    let songs = model.store.songs
    let history = songs.history
    ScrollView {
      VStack(alignment: .leading, spacing: 28) {
        if let lead = history.first ?? songs.first {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 32) {
              Cover(song: lead).frame(width: 240).shadow(radius: 18, y: 12)
              feature(lead, songs).frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 22) {
              Cover(song: lead).shadow(radius: 12, y: 6)
              feature(lead, songs)
            }
          }.padding(28).foregroundStyle(.white)
            .background {
              PlayerBackdrop()
            }
            .clipShape(.rect(cornerRadius: 28))
          shelf("Recently Added", songs)
          if !history.isEmpty { shelf("Back in rotation", history) }
          let favorites = songs.filter(\.favorite)
          if !favorites.isEmpty { shelf("Your favorites", favorites) }
        } else {
          VStack(spacing: 20) {
            Image(systemName: "waveform").font(.system(size: 70, weight: .bold)).foregroundStyle(
              .pink.gradient)
            Text("SONORA").tracking(6).font(.title.bold())
            Text("Your music, available offline.").foregroundStyle(.secondary)
            Button("Import audio files", systemImage: "plus") { model.picker = true }.buttonStyle(
              .borderedProminent)
            #if os(macOS)
              Button("Import from Spotify") { model.route = .activity }
            #else
              NavigationLink("Sync with a Mac") { Devices() }
            #endif
          }.frame(maxWidth: .infinity, minHeight: 410)
            .background(
              LinearGradient(
                colors: [.pink.opacity(0.18), .indigo.opacity(0.09)], startPoint: .topLeading,
                endPoint: .bottomTrailing), in: .rect(cornerRadius: 28))
        }
      }.padding(20)
    }
  }
  func feature(_ song: Song, _ songs: [Song]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(song.played == nil ? "NEW IN YOUR LIBRARY" : "PLAY IT AGAIN").tracking(2).font(
        .caption.bold())
      Text(song.title).font(.system(.largeTitle, design: .rounded, weight: .bold)).lineLimit(2)
      Text(song.artist).font(.title3).opacity(0.8)
      HStack {
        Button("Play", systemImage: "play.fill") { model.player.play(songs, at: song.id) }
        Button("Shuffle", systemImage: "shuffle") {
          model.player.play(songs, at: song.id, shuffle: true)
        }
      }.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 12)
    }
  }
  func shelf(_ title: String, _ songs: [Song]) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(.title2.bold())
      ScrollView(.horizontal, showsIndicators: false) {
        LazyHStack(spacing: 16) {
          ForEach(songs.prefix(18)) { song in
            Button {
              model.player.play(songs, at: song.id)
            } label: {
              VStack(alignment: .leading) {
                Cover(song: song)
                Text(song.title).fontWeight(.semibold)
                Text(song.artist).foregroundStyle(.secondary)
              }.lineLimit(1).frame(width: 158)
            }.buttonStyle(.plain).contextMenu { Actions(song: song) }
          }
        }
      }
    }
  }
}
struct Collections: View {
  #if os(iOS)
    @Environment(AlbumPresentation.self) private var album
    @State private var covers = AlbumCovers()
  #endif
  @Environment(Model.self) var model
  let route: Route
  var body: some View {
    let groups = route == .albums ? model.store.albums.groups : Dictionary(grouping: model.store.songs) {
      route == .genres ? $0.genre : $0.artist
    }
    ScrollView {
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 146), spacing: 18)], spacing: 22) {
        ForEach(groups.keys.sorted(), id: \.self) { name in
          let items = groups[name] ?? []
          let tile = VStack(alignment: .leading) {
            Cover(song: items.first, radius: route == .artists ? 500 : 14)
              #if os(iOS)
                .albumSource(route == .albums ? name : nil, in: covers)
              #endif
            Text(name).font(.headline).lineLimit(2)
            Text("\(items.count) songs").foregroundStyle(.secondary)
          }
          Group {
            #if os(iOS)
              if route == .albums {
                Button { album.open(name, from: covers) } label: { tile }
              } else {
                NavigationLink { Songs(items: items).navigationTitle(name) } label: { tile }
              }
            #else
              NavigationLink { Songs(items: items).navigationTitle(name) } label: { tile }
            #endif
          }.buttonStyle(.plain).contextMenu {
            Button("Delete songs…", role: .destructive) { model.deleting = Set(items.map(\.id)) }
          }
        }
      }.padding(20)
    }
  }
}
struct Actions: View {
  @Environment(Model.self) var model
  let song: Song
  var body: some View {
    Button(song.favorite ? "Remove Favorite" : "Favorite", systemImage: "heart") {
      model.favorite(song)
    }
    Button("Play Next", systemImage: "text.insert") { model.player.enqueue([song], next: true) }
    Button("Play Last", systemImage: "text.append") { model.player.enqueue([song], next: false) }
    Menu("Add to Playlist") {
      ForEach(model.store.library.lists.filter { !$0.synced }) { list in
        Button(list.name) {
          model.store.update { db in
            if let i = db.lists.firstIndex(where: { $0.id == list.id }) { db.lists[i].add(song.id) }
          }
        }
      }
    }
    Button("Edit metadata") { model.editing = song }
    Button("Look up lyrics") { model.store.lookup(song) }
    Button("Delete from library…", role: .destructive) { model.deleting = [song.id] }
  }
}
struct Songs: View {
  @Environment(Model.self) var model
  let items: [Song]
  var sortable = false
  var listID: UUID?
  @State private var order = "Newest"
  var sorted: [Song] {
    switch order {
    case "Title": items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    case "Artist": items.sorted { $0.artist < $1.artist }
    case "Most played": items.sorted { $0.plays > $1.plays }
    default: items
    }
  }
  var body: some View {
    let tracks = sorted
    List {
      if sortable {
        Picker("Sort by", selection: $order) {
          ForEach(["Newest", "Title", "Artist", "Most played"], id: \.self) { Text($0) }
        }
      }
      #if os(iOS)
        if let listID, let list = model.store.library.lists.first(where: { $0.id == listID }) {
          PhonePlaylistHeader(list: list, tracks: tracks)
            .listRowSeparator(.hidden)
        } else if tracks.isEmpty {
          ContentUnavailableView("No songs", systemImage: "music.note")
        }
      #else
        if tracks.isEmpty { ContentUnavailableView("No songs", systemImage: "music.note") }
      #endif
      ForEach(tracks) { song in
        HStack {
          Button {
            model.player.play(tracks, at: song.id)
          } label: {
            HStack(spacing: 12) {
              Cover(song: song, radius: 7).frame(width: 48, height: 48)
              VStack(alignment: .leading, spacing: 4) {
                Text(song.title).fontWeight(.medium)
                Text(song.artist + " · " + song.album).font(.subheadline).foregroundStyle(
                  .secondary)
              }.lineLimit(1)
              Spacer()
              if song.favorite { Image(systemName: "heart.fill").foregroundStyle(.pink) }
              Text(clock(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(
                .secondary)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
          Menu {
            Actions(song: song)
            listActions(song)
          } label: {
            Image(systemName: "ellipsis").padding(6)
          }.fixedSize()
        }.contextMenu {
          Actions(song: song)
          listActions(song)
        }
        .swipeActions { Button("Favorite") { model.favorite(song) }.tint(.pink) }
      }
    }
  }
  @ViewBuilder func listActions(_ song: Song) -> some View {
    if let listID, let list = model.store.library.lists.first(where: { $0.id == listID }),
      !list.synced
    {
      Button("Move up") { move(song.id, -1, listID) }
      Button("Move down") { move(song.id, 1, listID) }
      Button("Remove from playlist") { move(song.id, 0, listID) }
    }
  }
  func move(_ id: String, _ delta: Int, _ listID: UUID) {
    model.store.update { db in
      guard let i = db.lists.firstIndex(where: { $0.id == listID }),
        let j = db.lists[i].ids.firstIndex(of: id)
      else { return }
      if delta == 0 {
        db.lists[i].ids.remove(at: j)
      } else if db.lists[i].ids.indices.contains(j + delta) {
        db.lists[i].ids.swapAt(j, j + delta)
      }
    }
  }
}
struct Lists: View {
  @Environment(Model.self) var model
  let route: Route
  @State var name = ""
  @State var rename: UUID?
  var body: some View {
    List {
      if route != .spotify {
        HStack {
          TextField("Playlist name", text: $name)
          Button(rename == nil ? "Create" : "Save") {
            model.store.update { db in
              if let i = db.lists.firstIndex(where: { $0.id == rename }) {
                db.lists[i].name = name
              } else {
                db.lists.append(Playlist(name))
              }
            }
            name = ""
            rename = nil
          }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
      ForEach(
        model.store.library.lists.filter {
          route == .playlists || ($0.source != nil) == (route == .spotify)
        }
      ) { list in
        NavigationLink {
          PlaylistDetail(id: list.id)
        } label: {
          Label("\(list.name)   ·   \(list.ids.count)", systemImage: "music.note.list")
        }.contextMenu {
          if !list.synced {
            Button("Rename") {
              rename = list.id
              name = list.name
            }
          }
          Button("Delete playlist only", role: .destructive) {
            model.store.update { $0.lists.removeAll { $0.id == list.id } }
          }
        }
      }
    }
  }
}
struct PlaylistDetail: View {
  @Environment(Model.self) var model
  let id: UUID
  var body: some View {
    if let list = model.store.library.lists.first(where: { $0.id == id }) {
      Songs(items: list.ids.compactMap { model.store.library.songs[$0] }, listID: id)
        .navigationTitle(list.name)
    }
  }
}
struct EditSong: View {
  @Environment(Model.self) var model
  @Environment(\.dismiss) var dismiss
  @State var song: Song
  var body: some View {
    Form {
      TextField("Title", text: $song.title)
      TextField("Artist", text: $song.artist)
      TextField("Album", text: $song.album)
      TextField("Album artist", text: Binding(
        get: { song.albumArtist ?? "" },
        set: { song.albumArtist = $0.isEmpty ? nil : $0 }))
      TextField("Genre", text: $song.genre)
      Button("Save") {
        model.store.update { db in
          db.songs[song.id]?.title = song.title
          db.songs[song.id]?.artist = song.artist
          db.songs[song.id]?.album = song.album
          db.songs[song.id]?.albumArtist = song.albumArtist
          db.songs[song.id]?.genre = song.genre
        }
        dismiss()
      }
      Button("Cancel") { dismiss() }
    }.formStyle(.grouped).frame(minWidth: 300, minHeight: 320)
  }
}
