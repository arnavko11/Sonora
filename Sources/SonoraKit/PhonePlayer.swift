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

enum PlayerFlick: Equatable {
  case step(Int), expand, collapse, none

  static func resolve(_ delta: CGSize, projected: CGSize) -> Self {
    if abs(delta.width) > abs(delta.height) * 1.25 {
      guard abs(delta.width) >= 32 ||
        (abs(projected.width) >= 65 && projected.width * delta.width > 0) else { return .none }
      return .step(delta.width < 0 ? 1 : -1)
    }
    guard abs(delta.height) > abs(delta.width) * 1.2 else { return .none }
    if delta.height < -18, delta.height < -30 || projected.height < -65 { return .expand }
    if delta.height > 14, delta.height > 72 || projected.height > 115 { return .collapse }
    return .none
  }
}

// Let each drag drive its own offset. A new flick can interrupt the return spring.
struct TrackSwipe: ViewModifier {
  @Environment(Model.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.20, bounce: 0.05)))
  private var offset: CGFloat = 0
  let mini: Bool

  init(mini: Bool = false) { self.mini = mini }

  func body(content: Content) -> some View {
    let target = content.offset(x: reduceMotion ? 0 : offset).contentShape(Rectangle())
    if mini {
      // A recognized drag must cancel the underlying play or expand button.
      target.highPriorityGesture(drag)
    } else {
      target.simultaneousGesture(drag)
    }
  }

  private var drag: some Gesture {
    DragGesture(minimumDistance: 12, coordinateSpace: .global)
      .updating($offset) { value, state, _ in
        let delta = value.translation
        guard abs(delta.width) > abs(delta.height) * 1.25 else { return }
        let limit: CGFloat = mini ? 18 : 64
        state = max(-limit, min(limit, delta.width * (mini ? 0.35 : 0.8)))
      }
      .onEnded { value in
        let action = PlayerFlick.resolve(value.translation, projected: value.predictedEndTranslation)
        if mini && action == .expand { model.expanded = true }
        guard case let .step(step) = action else { return }
        let queue = model.player.queue
        // A flick past the end must not pause or rewind the currently playing track.
        guard queue.ids.count > 1,
              queue.ids.indices.contains(queue.index + step) || queue.mode == .all else { return }
        model.player.step(step)
      }
  }
}

// Capture the container margins outside the zoom. SwiftUI only extends an
// ignoresSafeArea background once its transformed edge reaches the screen.
extension EdgeInsets {
  var backgroundOutsets: EdgeInsets {
    EdgeInsets(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing)
  }
}

struct ArtworkWash: View {
  let insets: EdgeInsets
  let song: Song
  var body: some View {
    GeometryReader { proxy in
      // Blur a small texture before enlarging it, so an interactive zoom
      // doesn't need a full-screen blur pass on every frame.
      let side = max(proxy.size.width, proxy.size.height, 1) * 1.4
      let sample: CGFloat = 96
      Cover(song: song, radius: 0)
        .frame(width: sample, height: sample)
        .blur(radius: 90 * sample / side, opaque: true)
        .drawingGroup(opaque: true)
        .scaleEffect(side / sample)
        .frame(width: proxy.size.width, height: proxy.size.height)
        .overlay(LinearGradient(colors: [.black.opacity(0.60), .black.opacity(0.84)],
                                startPoint: .top, endPoint: .bottom))
        .clipped()
    }.background(.black).padding(insets.backgroundOutsets).allowsHitTesting(false)
  }
}

struct PhonePlayer: View {
  let insets: EdgeInsets
  @Environment(Model.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.2, bounce: 0.04)))
  private var pull: CGFloat = 0
  @State private var panel = 0
  @State private var scroll = ScrollPosition(edge: .top)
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
              .simultaneousGesture(closeDrag)
            Spacer(minLength: 6)
            display(song).frame(width: edge, height: edge)
              .simultaneousGesture(closeDrag, isEnabled: panel == 0 && height >= edge + 320)
              .animation(model.expanded && !reduceMotion ? .easeInOut(duration: 0.18) : nil, value: panel)
            Spacer(minLength: 22)
            details(song)
            Spacer(minLength: 10)
            PlaybackTimeline(player: player, duration: song.duration)
              .id(song.id)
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
          .background { ArtworkWash(insets: insets, song: song) }
          .scrollPosition($scroll)
      } else {
        Color.black.onAppear { model.expanded = false }
      }
    }
    .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.white)
    .tint(.white)
    .onChange(of: model.expanded) {
      if !model.expanded {
        // This view stays mounted, including on phones where the controls scroll.
        scroll.scrollTo(edge: .top)
        panel = 0
      }
    }
    .scaleEffect(reduceMotion ? 1 : 1 - min(0.15, pull / 1500))
    .offset(y: reduceMotion ? 0 : pull)
  }

  private var closeDrag: some Gesture {
    DragGesture(minimumDistance: 10, coordinateSpace: .global)
      .updating($pull) { value, offset, _ in
        let delta = value.translation
        if delta.height > abs(delta.width) * 1.2 { offset = delta.height }
      }
      .onEnded { value in
        if PlayerFlick.resolve(value.translation, projected: value.predictedEndTranslation) == .collapse {
          model.expanded = false
        }
      }
  }

  @ViewBuilder private func display(_ song: Song) -> some View {
    switch panel {
    case 1: LyricsView()
    case 2:
      List(Array(player.queue.ids.enumerated()), id: \.offset) { index, id in
        Button(model.store.library.songs[id]?.title ?? "Unavailable") {
          player.queue.index = index
          player.loadFromStart()
        }.foregroundStyle(index == player.queue.index ? Color.pink : .white)
          .listRowBackground(Color.clear)
      }.listStyle(.plain).scrollContentBackground(.hidden)
    default:
      Cover(song: song, radius: 11)
        .shadow(color: .black.opacity(0.32), radius: 26, y: 16)
        .scaleEffect(player.playing ? 1 : 0.735)
        .animation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.12), value: player.playing)
        .modifier(TrackSwipe())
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

// Only the timeline needs to refresh on each playback tick.
private struct PlaybackTimeline: View {
  let player: Player
  let duration: Double
  @State private var scrub: Double?

  var body: some View {
    let time = scrub ?? player.position
    VStack(spacing: 0) {
      Rail(value: time / max(1, duration), label: "Position", preview: {
        scrub = $0.map { $0 * duration }
      }) {
        player.seek($0 * duration)
        scrub = nil
      }
      HStack {
        Text(clock(time))
        Spacer()
        Text("−" + clock(max(0, duration - time)))
      }.font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(.white.opacity(0.42))
    }
  }
}

private struct Rail: View {
  let value: Double
  let label: String
  var preview: ((Double?) -> Void)? = nil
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
          .onChanged { drag in
            let fraction = Double(min(1, max(0, drag.location.x / width)))
            if let preview { preview(fraction) } else { commit(fraction) }
          }
          .onEnded { commit(Double(min(1, max(0, $0.location.x / width)))) })
    }.frame(height: 30)
      .onChange(of: adjusting) { if !adjusting { preview?(nil) } }
      .accessibilityElement().accessibilityLabel(Text(label))
      .accessibilityValue(Text(value, format: .percent))
      .accessibilityAdjustableAction { direction in
        commit(min(1, max(0, value + (direction == .increment ? 0.05 : -0.05))))
      }
  }
}
#endif
