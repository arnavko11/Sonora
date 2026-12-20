import SonoraCore
import SwiftUI

struct PlayingNext: View {
  @Environment(Model.self) private var model
  @State private var history = false
  @State private var clearing = false
  #if os(iOS)
    @State private var editing: EditMode = .inactive
  #endif
  private var player: Player { model.player }

  // A song can be queued several times. Keep unique identities through
  // a drag without changing the saved queue format.
  private struct Entry: Identifiable {
    struct Key: Hashable {
      let song: String
      let occurrence: Int
    }
    let id: Key
    let index: Int
  }

  private func entries(_ queue: Queue) -> [Entry] {
    var counts = [String: Int]()
    let range = history ? 0..<queue.index : (queue.index + 1)..<queue.ids.count
    return range.map { index in
      let song = queue.ids[index]
      let occurrence = counts[song, default: 0]
      counts[song] = occurrence + 1
      return Entry(id: .init(song: song, occurrence: occurrence), index: index)
    }
  }

  var body: some View {
    let queue = player.queue
    let rows = entries(queue)
    VStack(spacing: 4) {
      HStack(spacing: 10) {
        Text(history ? "History" : "Playing Next").font(.title3.bold()).lineLimit(1)
          .minimumScaleFactor(0.75)
        Text(rows.count.formatted()).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Button(history ? "Playing Next" : "History", systemImage: history ? "list.bullet" : "clock") {
          history.toggle()
          #if os(iOS)
            editing = .inactive
          #endif
        }.frame(width: 34, height: 40)
        if !history {
          #if os(iOS)
            Button {
              withAnimation { editing = editing.isEditing ? .inactive : .active }
            } label: {
              Text(editing.isEditing ? "Done" : "Edit").font(.subheadline.weight(.semibold))
            }.disabled(rows.isEmpty && !editing.isEditing)
          #endif
          Menu {
            Button("Shuffle Upcoming", systemImage: "shuffle") { player.shuffleUpcoming() }
              .disabled(rows.count < 2)
            Button("Repeat: " + queue.mode.rawValue, systemImage: queue.mode == .one ? "repeat.1" : "repeat") {
              player.cycleRepeat()
            }
            Button("Clear Upcoming", systemImage: "trash", role: .destructive) {
              clearing = true
            }.disabled(rows.isEmpty)
          } label: {
            Image(systemName: "ellipsis.circle").frame(width: 34, height: 40)
          }.accessibilityLabel("Queue options").menuIndicator(.hidden)
        }
      }.font(.title3).labelStyle(.iconOnly)
      Divider()
      if rows.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: history ? "clock" : "music.note.list").font(.title)
          Text(history ? "No previous songs" : "No upcoming songs").font(.headline)
          if !history {
            Text("Choose Play Next or Play Last from a song’s menu.")
              .font(.subheadline).multilineTextAlignment(.center)
          }
        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List {
          if history {
            ForEach(rows.reversed()) { entry in
              row(entry, queue: queue)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            }
          } else {
            ForEach(rows) { entry in
              let offset = entry.index - queue.index - 1
              row(entry, queue: queue)
                .contextMenu {
                  Button("Play Next", systemImage: "text.insert") {
                    if current(queue) { player.moveUpcoming([offset], to: 0) }
                  }.disabled(offset == 0)
                  Button("Play Last", systemImage: "text.append") {
                    if current(queue) { player.moveUpcoming([offset], to: rows.count) }
                  }.disabled(offset == rows.count - 1)
                  Button("Remove from Queue", systemImage: "minus.circle", role: .destructive) {
                    if current(queue) { player.removeUpcoming([offset]) }
                  }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            }
            .onMove { offsets, destination in
              if current(queue) { player.moveUpcoming(offsets, to: destination) }
            }
            .onDelete { offsets in
              if current(queue) { player.removeUpcoming(offsets) }
            }
          }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        #if os(iOS)
          .environment(\.editMode, $editing)
        #endif
      }
    }
    .buttonStyle(.plain)
    .confirmationDialog("Clear upcoming songs?", isPresented: $clearing, titleVisibility: .visible) {
      Button("Clear Upcoming", role: .destructive) {
        if current(queue) { player.removeUpcoming(IndexSet(integersIn: 0..<rows.count)) }
      }
    }
  }

  // A handoff can occur while a menu is open or a drag is in progress.
  private func current(_ snapshot: Queue) -> Bool {
    player.queue.index == snapshot.index && player.queue.ids == snapshot.ids
  }

  private func row(_ entry: Entry, queue: Queue) -> some View {
    let song = model.store.library.songs[entry.id.song]
    return Button {
      guard current(queue) else { return }
      player.queue.index = entry.index
      player.loadFromStart()
    } label: {
      HStack(spacing: 12) {
        Cover(song: song, radius: 6).frame(width: 44, height: 44)
        VStack(alignment: .leading, spacing: 2) {
          Text(song?.title ?? "Unavailable").font(.body.weight(.medium))
          Text(song?.artist ?? "").font(.subheadline).foregroundStyle(.secondary)
        }.lineLimit(1)
        Spacer(minLength: 0)
        if let song {
          Text(clock(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
      }.contentShape(Rectangle())
    }.disabled(song == nil)
  }
}
