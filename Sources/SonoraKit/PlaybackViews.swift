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
  var scale: CGFloat = 1
  var body: some View {
    let player = model.player
    HStack(spacing: small ? 16 : 32 * scale) {
      if !small { Button("Previous", systemImage: "backward.fill") { player.step(-1) } }
      Button(
        player.playing ? "Pause" : "Play", systemImage: player.playing ? "pause.fill" : "play.fill"
      ) { player.toggle() }
      .font(small ? .title3 : .system(size: 30 * scale)).frame(width: small ? 24 : 48 * scale)
      Button("Next", systemImage: "forward.fill") { player.step(1) }
    }.labelStyle(.iconOnly).font(small ? .body : .system(size: 22 * scale)).buttonStyle(.plain)
  }
}
struct Mini: View {
  @Environment(Model.self) var model
  let song: Song
  var accessory = false
  var inline = false
  var body: some View {
    Group {
      if accessory {
        controls.padding(.horizontal, 8)
      } else {
        controls.padding(10).padding(.trailing, 8).glass(20)
      }
    }
    #if os(iOS)
    .modifier(TrackSwipe(mini: true))
    #else
    .gesture(
      DragGesture(minimumDistance: 32).onEnded { value in
        if value.translation.height < -30 {
          model.expanded = true
        } else if abs(value.translation.width) > 30 {
          model.player.step(value.translation.width < 0 ? 1 : -1)
        }
      })
    #endif
  }
  private var controls: some View {
    HStack(spacing: inline ? 6 : 14) {
      Button {
        model.expanded = true
      } label: {
        HStack(spacing: inline ? 8 : 12) {
          Cover(song: song, radius: 9).frame(width: inline ? 30 : accessory ? 36 : 44, height: inline ? 30 : accessory ? 36 : 44)
          VStack(alignment: .leading) {
            Text(song.title).font(inline ? .caption : .body).fontWeight(.semibold)
            Text(song.artist).foregroundStyle(.secondary).font(inline ? .caption2 : .caption)
          }.lineLimit(1)
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      if inline {
        Button(model.player.playing ? "Pause" : "Play",
               systemImage: model.player.playing ? "pause.fill" : "play.fill") {
          model.player.toggle()
        }.labelStyle(.iconOnly).buttonStyle(.plain).frame(width: 38, height: 44)
      } else {
        Transport(small: true)
      }
      #if os(macOS)
        Output().frame(width: 32, height: 32)
        Slider(value: Binding(get: { model.player.volume }, set: { model.player.volume = $0 }))
          .frame(width: 100).accessibilityLabel("Volume")
      #endif
    }
  }
}
#if os(macOS)
struct NowPlaying: View {
  @Environment(Model.self) var model
  @State var panel = 0
  var body: some View {
    GeometryReader { geometry in
      let size = geometry.size
      let inset = min(size.width * 0.045, size.height * 0.07)
      let gap = size.width * 0.05
      let width = size.width - 2 * inset - gap
      let scale = min(1.7, max(1, min(size.width / 1120, size.height / 700)))
      content(layout: AnyLayout(HStackLayout(spacing: gap)),
              controlWidth: width * 0.45, scale: scale, inset: inset)
    }
  }

  @ViewBuilder private func content(layout: AnyLayout, controlWidth: CGFloat, scale: CGFloat,
                       inset: CGFloat) -> some View {
    @Bindable var player = model.player
    let titleFont = Font.system(size: 29 * scale, weight: .bold)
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
          VStack(spacing: 18 * scale) {
            HStack {
              VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(titleFont).lineLimit(2).minimumScaleFactor(0.8)
                Text(song.artist).font(.system(size: 17 * scale)).foregroundStyle(.secondary).lineLimit(1)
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
            Transport(scale: scale).padding(16 * scale).glass(50)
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
          }.frame(maxWidth: controlWidth)
        }
      }
    }
    .buttonStyle(.plain).padding(inset)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      PlayerBackdrop()
        .ignoresSafeArea()
    }
    .environment(\.colorScheme, .dark).foregroundStyle(.white).tint(.white)
  }
}
#endif
struct LyricsView: View {
  @Environment(Model.self) var model
  var body: some View {
    if let song = model.player.song {
      if let lyrics = song.lyrics {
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
