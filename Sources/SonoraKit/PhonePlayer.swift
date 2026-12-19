#if os(iOS)
import AVKit
import SwiftUI
import SonoraCore

@available(iOS 26, *)
struct PhoneAccessory: View {
  @Environment(\.tabViewBottomAccessoryPlacement) private var placement
  let song: Song
  var body: some View {
    Mini(song: song, accessory: true, inline: placement == .inline)
  }
}

struct ArtworkWash: View {
  let song: Song
  var body: some View {
    GeometryReader { proxy in
      Cover(song: song, radius: 0)
        .frame(width: proxy.size.width, height: proxy.size.width)
        .scaleEffect(max(1, proxy.size.height / max(1, proxy.size.width)) * 1.4)
        .frame(width: proxy.size.width, height: proxy.size.height)
        .blur(radius: 90, opaque: true)
        .overlay(LinearGradient(colors: [.black.opacity(0.60), .black.opacity(0.84)],
                                startPoint: .top, endPoint: .bottom))
        .clipped()
    }.background(.black).ignoresSafeArea().allowsHitTesting(false)
  }
}

struct PhonePlayer: View {
  @Environment(Model.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var panel = 0
  @State private var scrub: Double?
  private var player: Player { model.player }

  var body: some View {
    GeometryReader { proxy in
      if let song = player.song {
        let width = min(proxy.size.width, 540)
        let height = proxy.size.height
        let edge = min(width * 0.875, max(160, height - 350))
        ScrollView {
          VStack(spacing: 0) {
            Button { model.expanded = false } label: {
              Capsule().fill(.white.opacity(0.35)).frame(width: 60, height: 5)
                .frame(width: 120, height: 36).contentShape(Rectangle())
            }.accessibilityLabel("Close player")
            Spacer(minLength: 6)
            display(song).frame(width: edge, height: edge)
              .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: panel)
            Spacer(minLength: 22)
            details(song)
            Spacer(minLength: 10)
            timeline(song)
            Spacer(minLength: 8)
            Transport(scale: min(1.33, width / 300)).frame(height: 64)
            Spacer(minLength: 10)
            HStack(spacing: 12) {
              Image(systemName: "speaker.fill")
              Rail(value: player.volume, label: "Volume") { player.volume = $0 }
              Image(systemName: "speaker.wave.3.fill")
            }.font(.caption).foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 4)
            footer
          }
          .padding(.horizontal, width * 0.08)
          .frame(width: width).frame(minHeight: height)
          .frame(maxWidth: .infinity)
        }.scrollBounceBehavior(.basedOnSize)
          .background { ArtworkWash(song: song) }
          .onChange(of: song.id) { scrub = nil }
      } else {
        Color.black.onAppear { model.expanded = false }
      }
    }
    .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.white)
    .preferredColorScheme(.dark).tint(.white)
  }

  @ViewBuilder private func display(_ song: Song) -> some View {
    switch panel {
    case 1: LyricsView()
    case 2:
      List(Array(player.queue.ids.enumerated()), id: \.offset) { index, id in
        Button(model.store.library.songs[id]?.title ?? "Unavailable") {
          player.queue.index = index
          player.queue.position = 0
          player.load()
        }.foregroundStyle(index == player.queue.index ? Color.pink : .white)
          .listRowBackground(Color.clear)
      }.listStyle(.plain).scrollContentBackground(.hidden)
    default:
      Cover(song: song, radius: 11)
        .shadow(color: .black.opacity(0.32), radius: 26, y: 16)
        .scaleEffect(player.playing ? 1 : 0.735)
        .animation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.12), value: player.playing)
    }
  }

  private func details(_ song: Song) -> some View {
    HStack(spacing: 4) {
      VStack(alignment: .leading, spacing: 1) {
        Text(song.title).fontWeight(.semibold)
        Text(song.artist).foregroundStyle(.secondary)
      }.font(.title3).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
      Button("Favorite", systemImage: song.favorite ? "star.fill" : "star") {
        model.favorite(song)
      }.frame(width: 44, height: 44)
      Menu {
        Button("Shuffle remaining songs", systemImage: "shuffle") {
          if player.queue.index + 1 < player.queue.ids.count {
            player.queue.ids[(player.queue.index + 1)...].shuffle()
            player.persist()
          }
        }
        Button("Repeat: " + player.queue.mode.rawValue, systemImage: "repeat") {
          player.queue.mode = player.queue.mode == .off ? .all : player.queue.mode == .all ? .one : .off
          player.persist()
        }
        Button("Look up lyrics", systemImage: "quote.bubble") { model.store.lookup(song) }
      } label: {
        Image(systemName: "ellipsis").frame(width: 36, height: 44)
      }.accessibilityLabel("Playback options")
    }.font(.title3)
  }

  private func timeline(_ song: Song) -> some View {
    let time = scrub ?? player.position
    return VStack(spacing: 0) {
      Rail(value: time / max(1, song.duration), label: "Position", preview: {
        scrub = $0 * song.duration
      }) {
        player.seek($0 * song.duration)
        scrub = nil
      }
      HStack {
        Text(clock(time))
        Spacer()
        Text("−" + clock(max(0, song.duration - time)))
      }.font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(.white.opacity(0.42))
    }
  }

  private var footer: some View {
    HStack {
      Spacer()
      Button("Lyrics", systemImage: "quote.bubble") { panel = panel == 1 ? 0 : 1 }
        .opacity(panel == 1 ? 1 : 0.56).frame(width: 44, height: 44)
      Spacer()
      Output().frame(width: 44, height: 44).opacity(0.65)
      Spacer()
      Button("Queue", systemImage: "list.bullet") { panel = panel == 2 ? 0 : 2 }
        .opacity(panel == 2 ? 1 : 0.56).frame(width: 44, height: 44)
      Spacer()
    }.font(.title3)
  }
}

private struct Rail: View {
  let value: Double
  let label: String
  var preview: ((Double) -> Void)? = nil
  let commit: (Double) -> Void
  @GestureState private var adjusting = false
  var body: some View {
    GeometryReader { proxy in
      let width = max(1, proxy.size.width)
      Capsule().fill(.white.opacity(0.2))
        .overlay(alignment: .leading) {
          Rectangle().fill(.white.opacity(adjusting ? 1 : 0.47))
            .frame(width: width * CGFloat(min(1, max(0, value))))
        }.clipShape(Capsule()).frame(height: adjusting ? 13 : 7)
        .animation(.easeOut(duration: 0.15), value: adjusting)
        .frame(height: 30).contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
          .updating($adjusting) { _, active, _ in active = true }
          .onChanged { (preview ?? commit)(Double(min(1, max(0, $0.location.x / width)))) }
          .onEnded { commit(Double(min(1, max(0, $0.location.x / width)))) })
    }.frame(height: 30)
      .accessibilityElement().accessibilityLabel(Text(label))
      .accessibilityValue(Text(value, format: .percent))
      .accessibilityAdjustableAction { direction in
        commit(min(1, max(0, value + (direction == .increment ? 0.05 : -0.05))))
      }
  }
}
#endif
