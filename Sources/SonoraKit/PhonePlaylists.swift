#if os(iOS)
import SonoraCore
import SwiftUI

struct PhonePlaylists: View {
  @Environment(Model.self) private var model
  @Namespace private var zoom
  @AppStorage("playlistGrid") private var grid = false
  @AppStorage("playlistSort") private var order = "Recently Added"
  @State private var editing = false
  @State private var renameID: UUID?
  @State private var name = ""
  @State private var deleting: Playlist?

  private var playlists: [Playlist] {
    let lists = model.store.library.lists
    switch order {
    case "Title": return lists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    case "Song Count": return lists.sorted { $0.ids.count > $1.ids.count }
    default: return Array(lists.reversed())
    }
  }

  var body: some View {
    let lists = playlists
    ScrollView {
      if !lists.isEmpty {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12),
                                 count: grid ? 2 : 1), spacing: grid ? 20 : 12) {
          ForEach(lists) { list in
            NavigationLink {
              PlaylistDetail(id: list.id)
                .listStyle(.plain)
                .navigationBarTitleDisplayMode(.inline)
                .navigationTransition(.zoom(sourceID: list.id, in: zoom))
            } label: {
              tile(list)
            }.buttonStyle(.plain)
              .contextMenu {
                if !list.synced {
                  Button("Rename", systemImage: "pencil") { edit(list) }
                }
                Button("Delete Playlist", systemImage: "trash", role: .destructive) {
                  deleting = list
                }
              }
          }
        }.padding(.horizontal, 20).padding(.vertical, 10)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay {
      if lists.isEmpty {
        VStack(spacing: 16) {
          Image(systemName: "music.note.list").font(.system(size: 48, weight: .semibold))
            .accessibilityHidden(true)
          Text("Playlists you create will appear here.").multilineTextAlignment(.center)
        }.foregroundStyle(.secondary).padding(.horizontal, 20).allowsHitTesting(false)
      }
    }
    .navigationTitle("Playlists")
    .navigationBarTitleDisplayMode(.large)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Button("New Playlist", systemImage: "plus") { edit(nil) }
        Menu {
          Picker("Sort By", selection: $order) {
            ForEach(["Recently Added", "Title", "Song Count"], id: \.self) { Text($0) }
          }
        } label: {
          Label("Sort Playlists", systemImage: "line.3.horizontal.decrease")
        }
      }
      if #available(iOS 26, *) {
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
      }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Picker("View As", selection: $grid) {
            Label("List", systemImage: "list.bullet").tag(false)
            Label("Grid", systemImage: "square.grid.2x2").tag(true)
          }
        } label: {
          Label("View Options", systemImage: "ellipsis")
        }
      }
    }
    .tint(.primary)
    .alert(renameID == nil ? "New Playlist" : "Rename Playlist", isPresented: $editing) {
      TextField("Playlist name", text: $name)
      Button("Cancel", role: .cancel) {}
      Button(renameID == nil ? "Create" : "Save") { save() }
        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    .confirmationDialog("Delete playlist?", isPresented: Binding(
      get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible, presenting: deleting
    ) { list in
      Button("Delete Playlist", role: .destructive) {
        model.store.update { $0.lists.removeAll { $0.id == list.id } }
      }
    } message: { list in
      Text("Removing “\(list.name)” will keep its songs in your library.")
    }
  }

  private func tile(_ list: Playlist) -> some View {
    let layout = grid ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                      : AnyLayout(HStackLayout(spacing: 14))
    return layout {
      PlaylistCover(list: list)
        .frame(width: grid ? nil : 72, height: grid ? nil : 72)
        .matchedTransitionSource(id: list.id, in: zoom)
      VStack(alignment: .leading, spacing: 3) {
        Text(list.name).font(grid ? .subheadline : .body).fontWeight(.medium)
        HStack(spacing: 4) {
          if list.synced { Image(systemName: "arrow.triangle.2.circlepath").accessibilityLabel("Synced") }
          Text(list.ids.count == 1 ? "1 song" : "\(list.ids.count) songs")
        }.font(grid ? .caption : .subheadline).foregroundStyle(.secondary)
      }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
      if !grid {
        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
      }
    }.contentShape(Rectangle())
  }

  private func edit(_ list: Playlist?) {
    renameID = list?.id
    name = list?.name ?? ""
    editing = true
  }

  private func save() {
    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    model.store.update { db in
      if let renameID {
        guard let index = db.lists.firstIndex(where: { $0.id == renameID && !$0.synced }) else { return }
        db.lists[index].name = title
      } else {
        db.lists.append(Playlist(title))
      }
    }
  }
}

private struct PlaylistCover: View {
  @Environment(Model.self) private var model
  let list: Playlist
  private var covers: [Song] {
    var seen = Set<String>()
    var songs: [Song] = []
    let albums = model.store.albums
    for id in list.ids {
      guard let key = albums.keys[id], seen.insert(key).inserted,
            let song = model.store.library.songs[id] else { continue }
      songs.append(song)
      if songs.count == 4 { break }
    }
    return songs
  }
  var body: some View {
    let songs = covers
    Color(uiColor: .secondarySystemBackground).aspectRatio(1, contentMode: .fit)
      .overlay {
        if songs.count == 4 {
          VStack(spacing: 0) {
            HStack(spacing: 0) { Cover(song: songs[0], radius: 0); Cover(song: songs[1], radius: 0) }
            HStack(spacing: 0) { Cover(song: songs[2], radius: 0); Cover(song: songs[3], radius: 0) }
          }
        } else if let first = songs.first {
          Cover(song: first, radius: 0)
        } else {
          Image(systemName: "music.note.list").resizable().scaledToFit()
            .scaleEffect(0.42).foregroundStyle(.secondary)
        }
      }.clipShape(.rect(cornerRadius: 9)).accessibilityHidden(true)
  }
}

struct PhonePlaylistHeader: View {
  @Environment(Model.self) private var model
  let list: Playlist
  let tracks: [Song]
  @State private var adding = false

  var body: some View {
    VStack(spacing: 14) {
      PlaylistCover(list: list).frame(maxWidth: 240).shadow(color: .black.opacity(0.18), radius: 12, y: 6)
      Text(list.name).font(.title2.bold()).multilineTextAlignment(.center)
      if !tracks.isEmpty {
        HStack(spacing: 12) {
          ForEach([false, true], id: \.self) { shuffle in
            Button {
              if let first = tracks.first { model.player.play(tracks, at: first.id, shuffle: shuffle) }
            } label: {
              Label(shuffle ? "Shuffle" : "Play", systemImage: shuffle ? "shuffle" : "play.fill")
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.quaternary, in: Capsule())
            }
          }
        }.buttonStyle(.plain).font(.headline).foregroundStyle(.pink)
      }
      if !list.synced {
        Button("Add Music", systemImage: "plus.circle.fill") { adding = true }
          .buttonStyle(.borderless).tint(.pink).frame(minHeight: 44)
      } else if tracks.isEmpty {
        Text("No songs in this playlist.").foregroundStyle(.secondary)
      }
    }.padding(.vertical, 12).frame(maxWidth: .infinity)
      .sheet(isPresented: $adding) { PlaylistSongPicker(list: list) }
  }
}

private struct PlaylistSongPicker: View {
  @Environment(Model.self) private var model
  @Environment(\.dismiss) private var dismiss
  let list: Playlist
  @State private var query = ""
  @State private var selected = Set<String>()

  var body: some View {
    let existing = Set(list.ids)
    let available = model.store.songs.filter { !existing.contains($0.id) }
    NavigationStack {
      List(available.filter { $0.matches(query) }) { song in
        Button {
          if !selected.insert(song.id).inserted { selected.remove(song.id) }
        } label: {
          HStack {
            Cover(song: song, radius: 6).frame(width: 44, height: 44)
            VStack(alignment: .leading) {
              Text(song.title)
              Text(song.artist).font(.subheadline).foregroundStyle(.secondary)
            }.lineLimit(1)
            Spacer()
            Image(systemName: selected.contains(song.id) ? "checkmark.circle.fill" : "plus.circle")
              .foregroundStyle(.pink)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain)
      }.listStyle(.plain)
        .overlay {
          if available.isEmpty {
            ContentUnavailableView("No more songs to add", systemImage: "music.note")
          }
        }
        .searchable(text: $query).navigationTitle("Add Music")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("Add (\(selected.count))") {
              model.store.update { db in
                guard let i = db.lists.firstIndex(where: { $0.id == list.id && !$0.synced }) else { return }
                for song in available where selected.contains(song.id) && db.songs[song.id] != nil {
                  db.lists[i].add(song.id)
                }
              }
              dismiss()
            }.disabled(selected.isEmpty)
          }
        }
    }
  }
}
#endif
