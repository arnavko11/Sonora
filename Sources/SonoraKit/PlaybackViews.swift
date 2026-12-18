import AVKit
import SonoraCore
import SwiftUI

func clock(_ time: Double) -> String { String(format: "%d:%02d", Int(time) / 60, Int(time) % 60) }

#if os(macOS)
  struct Output: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateNSView(_ view: AVRoutePickerView, context: Context) {}
  }
#else
  struct Output: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
  }
#endif

struct Transport: View {
  @Environment(Model.self) var model
  var small = false
  var body: some View {
    let player = model.player
    HStack(spacing: small ? 16 : 32) {
      if !small { Button("Previous", systemImage: "backward.fill") { player.step(-1) } }
      Button(
        player.playing ? "Pause" : "Play", systemImage: player.playing ? "pause.fill" : "play.fill"
      ) { player.toggle() }
      .font(small ? .title3 : .largeTitle).frame(width: small ? 24 : 48)
      Button("Next", systemImage: "forward.fill") { player.step(1) }
    }.labelStyle(.iconOnly).font(small ? .body : .title2).buttonStyle(.plain)
  }
}
struct Mini: View {
  @Environment(Model.self) var model
  let song: Song
  var body: some View {
    HStack(spacing: 14) {
      Button {
        model.expanded = true
      } label: {
        HStack(spacing: 12) {
          Cover(song: song, radius: 9).frame(width: 44, height: 44)
          VStack(alignment: .leading) {
            Text(song.title).fontWeight(.semibold)
            Text(song.artist).foregroundStyle(.secondary).font(.caption)
          }.lineLimit(1)
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      Transport(small: true)
      #if os(macOS)
        Output().frame(width: 32, height: 32)
        Slider(value: Binding(get: { model.player.volume }, set: { model.player.volume = $0 }))
          .frame(width: 100).accessibilityLabel("Volume")
      #endif
    }.padding(10).padding(.trailing, 8).glass(20)
      .gesture(
        DragGesture(minimumDistance: 32).onEnded { value in
          if value.translation.height < -30 {
            model.expanded = true
          } else {
            model.player.step(value.translation.width < 0 ? 1 : -1)
          }
        })
  }
}
struct NowPlaying: View {
  @Environment(Model.self) var model
  #if os(macOS)
    private let layout = AnyLayout(HStackLayout(spacing: 52))
    private let contentWidth: CGFloat = 1080
    private let contentHeight: CGFloat = 640
    private let titleFont = Font.largeTitle.bold()
  #else
    private let layout = AnyLayout(VStackLayout(spacing: 16))
    private let contentWidth: CGFloat = 560
    private let contentHeight: CGFloat = .infinity
    private let titleFont = Font.title2.bold()
  #endif
  @State var panel = 0
  var body: some View {
    @Bindable var player = model.player
    VStack(spacing: 16) {
      HStack(spacing: 14) {
        Button("Close", systemImage: "chevron.down") { model.expanded = false }
          .frame(width: 32, height: 32)
        #if os(macOS)
          Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
            NSApp.keyWindow?.toggleFullScreen(nil)
          }.frame(width: 32, height: 32)
        #endif
        Spacer()
        Output().frame(width: 32, height: 32)
      }
      .labelStyle(.iconOnly).font(.title3)
      .overlay {
        Text("NOW PLAYING").font(.caption.bold()).tracking(2).foregroundStyle(.secondary)
      }
      if let song = player.song {
        layout {
          Group {
            if panel == 0 {
              Cover(song: song, radius: 22).shadow(color: .black.opacity(0.32), radius: 26, y: 14)
                .scaleEffect(player.playing ? 1 : 0.9).animation(
                  .spring(duration: 0.4), value: player.playing)
            } else if panel == 1 {
              LyricsView()
            } else {
              List(Array(player.queue.ids.enumerated()), id: \.offset) { index, id in
                Button(model.store.library.songs[id]?.title ?? "Unavailable") {
                  player.queue.index = index
                  player.queue.position = 0
                  player.load()
                }.foregroundStyle(index == player.queue.index ? Color.pink : .white)
              }.scrollContentBackground(.hidden)
            }
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
          VStack(spacing: 18) {
            HStack {
              VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(titleFont).lineLimit(2).minimumScaleFactor(0.8)
                Text(song.artist).font(.title3).foregroundStyle(.secondary).lineLimit(1)
              }
              Spacer()
              Button("Favorite", systemImage: song.favorite ? "heart.fill" : "heart") {
                model.favorite(song)
              }.labelStyle(.iconOnly).font(.title2)
                .foregroundStyle(song.favorite ? Color.pink : Color.white)
            }
            VStack {
              Slider(
                value: Binding(get: { min(player.position, song.duration) }, set: { player.seek($0) }),
                in: 0...song.duration
              ).accessibilityLabel("Position")
              HStack {
                Text(clock(player.position))
                Spacer()
                Text(clock(song.duration))
              }.font(.caption.monospacedDigit())
            }
            Transport().padding(16).glass(40)
            HStack(spacing: 20) {
              Button("Shuffle", systemImage: "shuffle") {
                if player.queue.index + 1 < player.queue.ids.count {
                  player.queue.ids[(player.queue.index + 1)...].shuffle()
                }
                player.persist()
              }
              Button("Repeat", systemImage: player.queue.mode == .one ? "repeat.1" : "repeat") {
                player.queue.mode =
                  player.queue.mode == .off ? .all : player.queue.mode == .all ? .one : .off
                player.persist()
              }.foregroundStyle(player.queue.mode == .off ? Color.white : .pink)
              Spacer()
              Button("Lyrics", systemImage: "quote.bubble") { panel = panel == 1 ? 0 : 1 }
                .foregroundStyle(panel == 1 ? Color.pink : Color.white)
              Button("Queue", systemImage: "list.bullet") { panel = panel == 2 ? 0 : 2 }
                .foregroundStyle(panel == 2 ? Color.pink : Color.white)
            }.labelStyle(.iconOnly).font(.title3)
            HStack {
              Image(systemName: "speaker.fill")
              Slider(value: $player.volume).accessibilityLabel("Volume")
              Image(systemName: "speaker.wave.3.fill")
            }
          }.frame(maxWidth: 480)
        }
      }
    }
    .buttonStyle(.plain).padding(24)
    .frame(maxWidth: contentWidth, maxHeight: contentHeight)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      PlayerBackdrop()
        .ignoresSafeArea()
    }
    .environment(\.colorScheme, .dark).foregroundStyle(.white).tint(.white)
  }
}
struct LyricsView: View {
  @Environment(Model.self) var model
  var body: some View {
    if let song = model.player.song {
      if let lyrics = song.lyrics ?? model.store.displayLyrics[song.id] {
        let active = lyrics.active(model.player.position)
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 22) {
              ForEach(lyrics.lines.indices, id: \.self) { i in
                let line = lyrics.lines[i]
                Button(line.text) { if let seconds = line.seconds { model.player.seek(seconds) } }
                  .buttonStyle(.plain).font(.title2.bold()).multilineTextAlignment(.center)
                  .opacity(active == nil || active == i ? 1 : 0.46).id(i)
              }
              Text(lyrics.source).font(.caption)
            }.padding().frame(maxWidth: .infinity)
          }.onChange(of: active, initial: true) {
            if let active { withAnimation { proxy.scrollTo(active, anchor: .center) } }
          }
        }.id(song.id)
      } else {
        VStack {
          Text(model.store.lyricsState[song.id] ?? "No saved lyrics")
          Button("Look up lyrics") { model.store.lookup(song) }.buttonStyle(.bordered)
        }.task(id: song.id) {
          if song.spotify != nil && model.store.lyricsState[song.id] == nil {
            model.store.lookup(song)
          }
        }
      }
    } else {
      ContentUnavailableView("Play a song", systemImage: "quote.bubble")
    }
  }
}
