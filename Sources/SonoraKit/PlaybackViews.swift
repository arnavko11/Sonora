import SwiftUI
import AVKit
import SonoraCore

func clock(_ time:Double) -> String { String(format:"%d:%02d",Int(time)/60,Int(time)%60) }

#if os(macOS)
struct Output:NSViewRepresentable {
    func makeNSView(context:Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateNSView(_ view:AVRoutePickerView,context:Context) {}
}
#else
struct Output:UIViewRepresentable {
    func makeUIView(context:Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ view:AVRoutePickerView,context:Context) {}
}
#endif

struct Transport:View {
    @Environment(Model.self) var model
    var small = false
    var body:some View {
        let player = model.player
        HStack(spacing:small ? 16 : 32) {
            if !small { Button("Previous",systemImage:"backward.fill") { player.step(-1) } }
            Button(player.playing ? "Pause":"Play",systemImage:player.playing ? "pause.fill":"play.fill") { player.toggle() }
                .font(small ? .title3 : .largeTitle).frame(width:small ? 24 : 48)
            Button("Next",systemImage:"forward.fill") { player.step(1) }
        }.labelStyle(.iconOnly).font(small ? .body : .title2).buttonStyle(.plain)
    }
}
struct Mini:View {
    @Environment(Model.self) var model
    let song:Song
    var body:some View {
        HStack(spacing:14) {
            Button { model.expanded = true } label: {
                HStack(spacing:12) {
                    Cover(song:song,radius:9).frame(width:44,height:44)
                    VStack(alignment:.leading) {
                        Text(song.title).fontWeight(.semibold)
                        Text(song.artist).foregroundStyle(.secondary).font(.caption)
                    }.lineLimit(1)
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Transport(small:true)
            #if os(macOS)
            Output().frame(width:32,height:32)
            Slider(value:Binding(get:{model.player.volume},set:{model.player.volume = $0})).frame(width:100).accessibilityLabel("Volume")
            #endif
        }.padding(10).padding(.trailing,8).glass(20)
        .gesture(DragGesture(minimumDistance:32).onEnded { value in
            if value.translation.height < -30 { model.expanded = true }
            else { model.player.step(value.translation.width < 0 ? 1 : -1) }
        })
    }
}
struct NowPlaying:View {
    @Environment(Model.self) var model
    @Environment(\.dismiss) var dismiss
    @State var panel = 0
    var body:some View {
        @Bindable var player = model.player
        VStack(spacing:16) {
            HStack {
                Button("Close",systemImage:"chevron.down") { dismiss() }.labelStyle(.iconOnly)
                Spacer()
                Text("NOW PLAYING").font(.caption.bold()).tracking(2)
                Spacer()
                Output().frame(width:32,height:32)
            }.buttonStyle(.plain)
            if let song = player.song {
                Group {
                    if panel == 0 {
                        Cover(song:song,radius:22).shadow(color:.black.opacity(0.32),radius:26,y:14)
                            .scaleEffect(player.playing ? 1 : 0.9).animation(.spring(duration:0.4),value:player.playing)
                    } else if panel == 1 { LyricsView() }
                    else {
                        List(Array(player.queue.ids.enumerated()),id:\.offset) { index,id in
                            Button(model.store.library.songs[id]?.title ?? "Unavailable") {
                                player.queue.index = index
                                player.queue.position = 0
                                player.load()
                            }.foregroundStyle(index == player.queue.index ? Color.pink : .white)
                        }.scrollContentBackground(.hidden)
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
                HStack {
                    VStack(alignment:.leading,spacing:4) {
                        Text(song.title).font(.title2.bold())
                        Text(song.artist).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer()
                    Button("Favorite",systemImage:song.favorite ? "heart.fill":"heart") { model.favorite(song) }.labelStyle(.iconOnly)
                }
                VStack {
                    Slider(value:Binding(get:{min(player.position,song.duration)},set:{ player.seek($0) }),in:0...song.duration).accessibilityLabel("Position")
                    HStack { Text(clock(player.position)); Spacer(); Text(clock(song.duration)) }.font(.caption.monospacedDigit())
                }
                Transport().padding(16).glass(40)
                HStack(spacing:20) {
                    Button("Shuffle",systemImage:"shuffle") {
                        if player.queue.index+1 < player.queue.ids.count { player.queue.ids[(player.queue.index+1)...].shuffle() }
                        player.persist()
                    }
                    Button("Repeat",systemImage:player.queue.mode == .one ? "repeat.1":"repeat") {
                        player.queue.mode = player.queue.mode == .off ? .all : player.queue.mode == .all ? .one : .off
                        player.persist()
                    }.foregroundStyle(player.queue.mode == .off ? Color.white : .pink)
                    Spacer()
                    Button("Lyrics",systemImage:"quote.bubble") { panel = panel == 1 ? 0 : 1 }.opacity(panel == 1 ? 1 : 0.7)
                    Button("Queue",systemImage:"list.bullet") { panel = panel == 2 ? 0 : 2 }.opacity(panel == 2 ? 1 : 0.7)
                }.labelStyle(.iconOnly).font(.title3)
                HStack { Image(systemName:"speaker.fill"); Slider(value:$player.volume).accessibilityLabel("Volume"); Image(systemName:"speaker.wave.3.fill") }
            }
        }.buttonStyle(.plain).padding(24).frame(maxWidth:560).frame(maxWidth:.infinity,maxHeight:.infinity)
        .background { Cover(song:player.song).blur(radius:70).scaleEffect(2.3).overlay(.black.opacity(0.56)).ignoresSafeArea() }
        .environment(\.colorScheme,.dark).foregroundStyle(.white).tint(.white)
    }
}
struct LyricsView:View {
    @Environment(Model.self) var model
    var body:some View {
        if let song = model.player.song {
            if let lyrics = song.lyrics {
                let active = lyrics.active(model.player.position)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing:22) {
                            ForEach(lyrics.lines.indices,id:\.self) { i in
                                let line = lyrics.lines[i]
                                Button(line.text) { if let seconds = line.seconds { model.player.seek(seconds) } }
                                    .buttonStyle(.plain).font(.title2.bold()).multilineTextAlignment(.center)
                                    .opacity(active == nil || active == i ? 1 : 0.46).id(i)
                            }
                            Text(lyrics.source).font(.caption)
                        }.padding()
                    }.onChange(of:active,initial:true) {
                        if let active { withAnimation { proxy.scrollTo(active,anchor:.center) } }
                    }
                }
            } else {
                VStack { Text(model.store.lyricsState[song.id] ?? "No saved lyrics")
                    Button("Look up lyrics") { model.store.lookup(song) }.buttonStyle(.bordered)
                }
            }
        } else { ContentUnavailableView("Play a song",systemImage:"quote.bubble") }
    }
}
