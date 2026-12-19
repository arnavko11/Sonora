#if os(iOS)
import SwiftUI
import SonoraCore

struct PhoneLibrary: View {
  @Environment(Model.self) private var model
  @Namespace private var albums
  @State private var compact = false
  private var recent: [Song] {
    var seen = Set<String>()
    var result: [Song] = []
    for song in model.store.songs where seen.insert(song.albumKey).inserted {
      result.append(song)
      if result.count == 40 { break }
    }
    return result
  }

  var body: some View {
    let releases = recent
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        row("Albums", "square.stack") { Collections(route: .albums).navigationTitle("Albums") }
        row("Songs", "music.note") { Page(route: .songs) }
        row("Downloaded", "arrow.down.circle") {
          Songs(items: model.store.songs).navigationTitle("Downloaded")
        }
        if releases.isEmpty {
          Button("Import from Files", systemImage: "folder.badge.plus") { model.picker = true }
            .padding(.vertical)
          row("Connected Devices", "iphone.radiowaves.left.and.right") { Page(route: .devices) }
        } else {
          NavigationLink { Page(route: .added) } label: {
            Text("Recently Added").font(.title2.weight(.semibold))
              .padding(.top, 24).padding(.bottom, 12)
          }
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                   count: compact ? 3 : 2), spacing: 20) {
            ForEach(releases, id: \.albumKey) { song in
              NavigationLink {
                PhoneAlbum(key: song.albumKey)
                  .navigationTransition(.zoom(sourceID: song.albumKey, in: albums))
              } label: {
                VStack(alignment: .leading, spacing: 3) {
                  Cover(song: song, radius: 9)
                    .matchedTransitionSource(id: song.albumKey, in: albums)
                    .padding(.bottom, 4)
                  Text(song.album).fontWeight(.medium)
                  Text(song.artist).foregroundStyle(.secondary)
                }.font(.footnote).lineLimit(1)
              }
            }
          }
          .padding(.bottom, 20)
          row("Connected Devices", "iphone.radiowaves.left.and.right") { Page(route: .devices) }
          Button("Import from Files", systemImage: "folder.badge.plus") { model.picker = true }
            .padding(.vertical)
        }
        ForEach([Route.artists, .genres, .favorites, .played]) { route in
          row(route.rawValue, route.symbol) { Page(route: route) }
        }
        Text(model.store.status).font(.caption).foregroundStyle(.secondary).padding(.vertical)
      }.padding(.horizontal, 20)
    }
    .buttonStyle(.plain)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        Text("Library").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
      }
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button("Import from Files", systemImage: "text.badge.plus") { model.picker = true }
        Button("Change grid size", systemImage: "square.grid.2x2") {
          withAnimation(.snappy) { compact.toggle() }
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("Settings", systemImage: "gearshape") { model.preferences = true }
      }
    }.tint(.primary)
  }

  private func row<Destination: View>(_ title: String, _ icon: String,
                                      @ViewBuilder destination: () -> Destination) -> some View {
    NavigationLink(destination: destination()) {
      HStack(spacing: 16) {
        Image(systemName: icon).font(.title3).frame(width: 24)
        Text(title)
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
      }.frame(minHeight: 52).contentShape(Rectangle())
        .overlay(alignment: .bottom) { Divider().padding(.leading, 40) }
    }
  }
}

struct PhoneAlbum: View {
  @Environment(Model.self) private var model
  let key: String
  var body: some View {
    let songs = model.store.songs.filter { $0.albumKey == key }.reversed()
    let tracks = Array(songs)
    if let song = tracks.first {
      ScrollView {
        VStack(spacing: 6) {
          Cover(song: song, radius: 11)
            .containerRelativeFrame(.horizontal) { length, _ in min(360, length * 0.665) }
            .shadow(color: .black.opacity(0.35), radius: 14, y: 7)
            .padding(.vertical, 16)
          Text(song.album).font(.title2.bold()).multilineTextAlignment(.center)
          Text(song.artist).font(.title3)
          Text(song.genre).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          HStack(spacing: 14) {
            Button {
              model.player.play(tracks, at: song.id, shuffle: true)
            } label: {
              Image(systemName: "shuffle").frame(width: 48, height: 48).glass(24)
            }.accessibilityLabel("Shuffle")
            Button { model.player.play(tracks, at: song.id) } label: {
              Label("Play", systemImage: "play.fill").font(.headline)
                .foregroundStyle(.black).frame(width: 160, height: 48).background(.white, in: Capsule())
            }
            Button {
              model.player.queue.ids.append(contentsOf: tracks.map(\.id))
              model.player.persist()
            } label: {
              Image(systemName: "text.append").frame(width: 48, height: 48).glass(24)
            }.accessibilityLabel("Play later")
          }.padding(.vertical, 14)
          Divider()
          ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
            HStack {
              Button {
                model.player.play(tracks, at: track.id)
              } label: {
                HStack {
                  Text("\(index + 1)").foregroundStyle(.secondary).frame(width: 24)
                  Text(track.title).lineLimit(1)
                  Spacer()
                }.contentShape(Rectangle())
              }
              Menu { Actions(song: track) } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
              }.accessibilityLabel("Song options")
            }
            Divider()
          }
          VStack(alignment: .leading) {
            Text("Added " + song.added.formatted(date: .long, time: .omitted))
            Text("\(tracks.count) \(tracks.count == 1 ? "song" : "songs") · " + clock(tracks.reduce(0) { $0 + $1.duration }))
          }.frame(maxWidth: .infinity, alignment: .leading)
            .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 14)
        }.padding(.horizontal, 20)
      }
      .buttonStyle(.plain).background { ArtworkWash(song: song) }
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ShareLink(item: key)
        Menu {
          Button("Delete songs…", role: .destructive) { model.deleting = Set(tracks.map(\.id)) }
        } label: { Image(systemName: "ellipsis") }
      }
      .environment(\.colorScheme, .dark).tint(.white)
    } else {
      ContentUnavailableView("Album unavailable", systemImage: "square.stack")
    }
  }
}
#endif
