#if os(iOS)
import SwiftUI
import SonoraCore

struct PhoneLibrary: View {
  @Environment(Model.self) private var model
  @State private var compact = false
  @Environment(AlbumPresentation.self) private var album
  @State private var covers = AlbumCovers()

  var body: some View {
    let index = model.store.albums
    let releases = index.recent.prefix(40)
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
            ForEach(releases, id: \.self) { key in
              if let song = index.groups[key]?.first {
                Button { album.open(key, from: covers) } label: {
                  VStack(alignment: .leading, spacing: 3) {
                    Cover(song: song, radius: 9)
                      .albumSource(key, in: covers)
                      .padding(.bottom, 4)
                    Text(song.album).fontWeight(.medium)
                    Text(song.albumCredit).foregroundStyle(.secondary)
                  }.font(.footnote).lineLimit(1)
                }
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
    .navigationTitle("Library")
    .navigationBarTitleDisplayMode(.large)
    .toolbar {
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
    #if targetEnvironment(simulator)
      .task {
        if ProcessInfo.processInfo.arguments.contains("--preview-album"), let key = releases.first {
          album.open(key, from: covers)
        }
      }
    #endif
  }

  private func row<Destination: View>(_ title: String, _ icon: String,
                                      @ViewBuilder destination: @escaping () -> Destination) -> some View {
    NavigationLink { destination() } label: {
      HStack(spacing: 16) {
        Image(systemName: icon).font(.title3).frame(width: 24)
        Text(title)
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
      }.frame(minHeight: 52).contentShape(Rectangle())
    }
  }
}

// Recently Added and Albums can both have a mounted tile for the same release.
@MainActor final class AlbumCovers {
  var frames: [String: CGRect] = [:]
}

// A navigation controller serializes pushes during the pop animation. Keep the
// grid in its tab and animate just the foreground layer back to the artwork.
@MainActor @Observable final class AlbumPresentation {
  private(set) var source: CGRect?
  var selection: String?

  func open(_ key: String, from covers: AlbumCovers) {
    source = covers.frames[key]
    selection = key
  }
}

extension View {
  @ViewBuilder func albumSource(_ key: String?, in covers: AlbumCovers) -> some View {
    if let key {
      onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
        covers.frames[key] = frame
      }.onDisappear { covers.frames[key] = nil }
    } else {
      self
    }
  }
}

struct AlbumZoom: ViewModifier {
  @State private var album = AlbumPresentation()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    let selection = album.selection
    // Cover the navigation stack without changing its bar or scroll insets.
    return content
      .environment(album)
      .allowsHitTesting(selection == nil)
      .accessibilityHidden(selection != nil)
      .overlay {
        GeometryReader { proxy in
          ZStack {
            if let key = selection {
              let frame = proxy.frame(in: .global)
              let source = album.source?.offsetBy(dx: -frame.minX, dy: -frame.minY)
              PhoneAlbum(key: key, insets: proxy.safeAreaInsets) { album.selection = nil }
                .id(key)
                .transition(zoom(from: source, in: proxy.size))
            }
          }
          .frame(width: proxy.size.width, height: proxy.size.height)
          .animation(reduceMotion ? .linear(duration: 0.1) : .spring(duration: 0.3, bounce: 0.04),
                     value: selection)
        }
        // Hit testing belongs to the persistent layer, not the disappearing
        // album. A second tap or swipe can start while the spring settles.
        .allowsHitTesting(selection != nil)
      }
  }

  private func zoom(from rect: CGRect?, in size: CGSize) -> AnyTransition {
    guard !reduceMotion, let rect, size.width > 0 else { return .opacity }
    let scale = min(1, rect.width / size.width)
    return .scale(scale: scale)
      .combined(with: .offset(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
      .combined(with: .opacity)
  }
}

enum AlbumSwipe {
  case down, back, ignored

  static func direction(startX: CGFloat, delta: CGSize, atTop: Bool) -> Self {
    if startX <= 36 && delta.width > abs(delta.height) * 1.2 { return .back }
    if atTop && delta.height > abs(delta.width) * 1.2 { return .down }
    return .ignored
  }

  func distance(_ delta: CGSize) -> CGFloat {
    switch self {
    case .down: max(0, delta.height)
    case .back: max(0, delta.width)
    case .ignored: 0
    }
  }

  func dismiss(_ delta: CGSize, projected: CGSize) -> Bool {
    distance(delta) >= 72 || (distance(delta) >= 14 && distance(projected) >= 115)
  }
}

private struct AlbumDismissal: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var atTop = true
  @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.2)))
  private var drag: (direction: AlbumSwipe?, distance: CGFloat) = (nil, 0)
  // GestureState may reset before onEnded runs.
  @State private var endingDirection = AlbumSwipe.ignored
  let close: () -> Void

  private var swipe: some Gesture {
    DragGesture(minimumDistance: 10, coordinateSpace: .global)
      .updating($drag) { value, state, _ in
        // Lock direction on first movement so scrolling back to the top
        // cannot also dismiss the album.
        let direction = state.direction ?? AlbumSwipe.direction(
          startX: value.startLocation.x, delta: value.translation, atTop: atTop)
        state = (direction, direction.distance(value.translation))
      }
      .onChanged { value in
        endingDirection = drag.direction ?? AlbumSwipe.direction(
          startX: value.startLocation.x, delta: value.translation, atTop: atTop)
      }
      .onEnded { value in
        if endingDirection.dismiss(value.translation, projected: value.predictedEndTranslation) {
          close()
        }
      }
  }

  func body(content: Content) -> some View {
    content
      .onScrollGeometryChange(for: Bool.self) {
        $0.contentOffset.y <= -$0.contentInsets.top + 1
      } action: { _, top in atTop = top }
      .scaleEffect(reduceMotion ? 1 : 1 - min(0.22, drag.distance / 950))
      .offset(x: !reduceMotion && drag.direction == .back ? drag.distance * 0.7 : 0,
              y: !reduceMotion && drag.direction == .down ? drag.distance * 0.7 : 0)
      .simultaneousGesture(swipe)
      .accessibilityAction(.escape, close)
  }
}

private struct PhoneAlbum: View {
  @Environment(Model.self) private var model
  let key: String
  let insets: EdgeInsets
  let close: () -> Void

  var body: some View {
    let tracks = Array((model.store.albums.groups[key] ?? []).reversed())
    if let song = tracks.first {
      ScrollView {
        LazyVStack(spacing: 6) {
          Cover(song: song, radius: 11)
            .containerRelativeFrame(.horizontal) { length, _ in min(360, length * 0.665) }
            .shadow(color: .black.opacity(0.35), radius: 14, y: 7)
            .padding(.vertical, 16)
          Text(song.album).font(.title2.bold()).multilineTextAlignment(.center)
          Text(song.albumCredit).font(.title3)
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
            Menu {
              Button("Play Next", systemImage: "text.insert") { model.player.enqueue(tracks, next: true) }
              Button("Play Last", systemImage: "text.append") { model.player.enqueue(tracks, next: false) }
            } label: {
              Image(systemName: "text.append").frame(width: 48, height: 48).glass(24)
            }.accessibilityLabel("Add album to queue")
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
      .safeAreaInset(edge: .top) {
        HStack(spacing: 12) {
          Button(action: close) {
            Image(systemName: "chevron.backward").frame(width: 44, height: 44).glass(22)
          }.accessibilityLabel("Back")
          Spacer()
          ShareLink(item: key) {
            Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44).glass(22)
          }.accessibilityLabel("Share album")
          Menu {
            Button("Delete songs…", role: .destructive) { model.deleting = Set(tracks.map(\.id)) }
          } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).glass(22)
          }.accessibilityLabel("Album options")
        }.padding(.horizontal, 16).padding(.vertical, 4)
      }
      .buttonStyle(.plain).background { ArtworkWash(insets: insets, song: song) }
      .environment(\.colorScheme, .dark).tint(.white)
      .modifier(AlbumDismissal(close: close))
    } else {
      Color.clear.onAppear(perform: close)
    }
  }
}
#endif
