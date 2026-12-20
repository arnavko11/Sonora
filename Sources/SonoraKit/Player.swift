import AVFoundation
import MediaPlayer
import SonoraCore
import SwiftUI

#if !SONORA_IOS15
@Observable
#endif
@MainActor final class Player {
  let store: Store
  let output: AudioOutput
  #if SONORA_IOS15
  private var engine: Deck
  private var loaded = false
  private(set) var mix: AutoMix?
  private var recovery: (rate: Double, step: Int)?
  private var ramp: Task<Void, Never>?
  private var observer: Task<Void, Never>?
  private var pendingPlays: [String: (date: Date, count: Int)] = [:]
  private var historySave: Task<Void, Never>?
  #else
  @ObservationIgnored private var engine: Deck
  @ObservationIgnored private var loaded = false
  @ObservationIgnored private(set) var mix: AutoMix?
  @ObservationIgnored private var recovery: (rate: Double, step: Int)?
  @ObservationIgnored private var ramp: Task<Void, Never>?
  @ObservationIgnored private var observer: Task<Void, Never>?
  @ObservationIgnored private var pendingPlays: [String: (date: Date, count: Int)] = [:]
  @ObservationIgnored private var historySave: Task<Void, Never>?
  #endif
  #if SONORA_IOS15
  @Published
  #endif
  var autoMix = false {
    didSet {
      defaults.set(autoMix, forKey: "autoMix")
      resetMix()
      prepareNext()
    }
  }
  private var audioEvents: [NSObjectProtocol] = []
  private var resumeAfterInterruption = false
  private var commands: [(MPRemoteCommand, Any)] = []
  #if SONORA_IOS15
  @Published
  #endif
  var queue = Queue() {
    didSet {
      guard autoMix, oldValue.current == queue.current, oldValue.index == queue.index,
            nextSong?.id != mix?.id else { return }
      prepareNext()
    }
  }
  #if SONORA_IOS15
  @Published
  #endif
  var playing = false
  #if SONORA_IOS15
  @Published
  #endif
  var volume = 1.0 {
    didSet {
      if let mix { mix.setVolume(volume) } else { engine.volume = Float(volume) }
    }
  }
  var song: Song? { queue.current.flatMap { store.library.songs[$0] } }
  // The transport observes the rendered frame position. Only progress views need those updates.
  #if SONORA_IOS15
  @Published
  #endif
  private(set) var position: Double = 0
  let defaults: UserDefaults
  init(_ store: Store, defaults: UserDefaults = .standard) {
    #if os(iOS)
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    #endif
    let output = AudioOutput()
    self.output = output
    engine = output.first
    self.store = store
    self.defaults = defaults
    autoMix = defaults.bool(forKey: "autoMix")
    if let data = defaults.data(forKey: "queue"),
      let saved = try? JSONDecoder().decode(Queue.self, from: data)
    {
      queue = saved
      position = saved.position
    }
    // The system can stop the graph when Bluetooth changes sample rate.
    // The two decks keep their positions and buffered samples across restart.
    let notifications = NotificationCenter.default
    audioEvents.append(notifications.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: output.graph, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.playing, !self.output.graph.isRunning else { return }
        do { try self.output.start() } catch {
          self.pause()
          self.store.error = error.localizedDescription
        }
      }
    })
    #if os(iOS)
      audioEvents.append(
        notifications.addObserver(
          forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] event in
          guard let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let change = AVAudioSession.RouteChangeReason(rawValue: reason)
          else { return }
          Task { @MainActor in
            guard let self else { return }
            if change == .oldDeviceUnavailable { self.pause() }
            if change == .newDeviceAvailable || change == .oldDeviceUnavailable,
              let mix = self.mix, !mix.active, mix.steadyOutgoing != self.bluetoothOutput
            {
              self.prepareNext()
            }
          }
        })
      audioEvents.append(
        notifications.addObserver(
          forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] event in
          guard let type = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else {
            return
          }
          let flags = event.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
          Task { @MainActor in
            guard let self else { return }
            if type == AVAudioSession.InterruptionType.began.rawValue {
              self.resumeAfterInterruption = self.playing
              self.pause()
            } else {
              if self.resumeAfterInterruption
                && AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume)
              {
                self.resume()
              }
              self.resumeAfterInterruption = false
            }
          }
        })
    #endif
    let remote = MPRemoteCommandCenter.shared()
    bind(remote.playCommand) { $0.resume() }
    bind(remote.pauseCommand) { $0.pause() }
    bind(remote.togglePlayPauseCommand) { $0.toggle() }
    bind(remote.nextTrackCommand) { $0.step(1) }
    bind(remote.previousTrackCommand) { $0.step(-1) }
    let seek = remote.changePlaybackPositionCommand
    commands.append(
      (
        seek,
        seek.addTarget { [weak self] event in
          guard let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
            return .commandFailed
          }
          Task { @MainActor in self?.seek(time) }
          return .success
        }
      ))
  }
  private func observeTime() {
    observer?.cancel()
    observer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(nanoseconds: UInt64(100) * 1_000_000) } catch { return }
        guard let self, self.playing else { return }
        let time = self.engine.seconds
        let save = Int(self.position) != Int(time)
        self.position = time
        self.mix?.tick(time)
        if save { self.persist() }
      }
    }
  }

  private var nextSong: Song? {
    var next = queue
    guard next.mode != .one, next.step(1, ended: true), next.index != queue.index,
          let id = next.current else { return nil }
    return store.library.songs[id]
  }

  private var bluetoothOutput: Bool {
    #if os(iOS)
      AVAudioSession.sharedInstance().currentRoute.outputs.contains {
        [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
      }
    #else
      false
    #endif
  }

  private func prepareNext() {
    mix?.cancel()
    mix = nil
    guard autoMix, loaded, let song, let next = nextSong else { return }
    let standby = engine === output.first ? output.second : output.first
    mix = AutoMix(outgoing: engine, incoming: standby, from: store.file(song), to: store.file(next),
                  song: song, next: next, volume: volume, position: position,
                  steadyOutgoing: bluetoothOutput) { [weak self] in self?.handoff() }
  }

  private func resetMix() {
    mix?.cancel()
    mix = nil
    ramp?.cancel()
    if recovery != nil && playing { engine.rate = 1 }
    recovery = nil
  }

  private func handoff() {
    guard let mix, let plan = mix.plan, mix.canPromote, nextSong?.id == mix.id else {
      step(1, ended: true)
      return
    }
    mix.promote()
    engine = mix.incoming
    self.mix = nil
    watch()
    _ = queue.step(1, ended: true)
    position = engine.seconds
    recovery = plan.rate == 1 ? nil : (plan.rate, 0)
    restoreTempo()
    recordPlay(mix.id)
    announce()
    prepareNext()
  }

  // Change only the pitch unit. The device and its clock keep running.
  private func restoreTempo() {
    ramp?.cancel()
    guard let recovery, playing else { return }
    ramp = Task { [weak self] in
      for step in (recovery.step + 1)...24 {
        do { try await Task.sleep(nanoseconds: UInt64(250) * 1_000_000) } catch { return }
        guard let self, !Task.isCancelled, self.playing else { return }
        let t = Double(step) / 24
        let rate = recovery.rate + (1 - recovery.rate) * t * t * (3 - 2 * t)
        self.engine.rate = Float(rate)
        self.recovery = step == 24 ? nil : (recovery.rate, step)
      }
      self?.announce()
    }
  }

  func bind(_ command: MPRemoteCommand, _ perform: @escaping @MainActor (Player) -> Void) {
    commands.append(
      (
        command,
        command.addTarget { [weak self] _ in
          Task { @MainActor in if let self { perform(self) } }
          return .success
        }
      ))
  }
  func persist() {
    var snapshot = queue
    snapshot.position = position
    defaults.set(try? JSONEncoder().encode(snapshot), forKey: "queue")
  }
  func enqueue(_ songs: [Song], next: Bool) {
    let insertion = next && queue.current != nil ? queue.index + 1 : queue.ids.count
    queue.ids.insert(contentsOf: songs.map(\.id), at: insertion)
    persist()
  }

  // List offsets start at the first upcoming song. Use positions so that
  // separate occurrences of the same song can be moved independently.
  func moveUpcoming(_ offsets: IndexSet, to destination: Int) {
    let start = queue.index + 1
    guard queue.current != nil, let last = offsets.last, last < queue.ids.count - start,
      (0...(queue.ids.count - start)).contains(destination) else { return }
    queue.ids.move(fromOffsets: IndexSet(offsets.map { start + $0 }), toOffset: start + destination)
    persist()
  }

  func removeUpcoming(_ offsets: IndexSet) {
    let start = queue.index + 1
    guard queue.current != nil, let last = offsets.last, last < queue.ids.count - start else { return }
    queue.ids.remove(atOffsets: IndexSet(offsets.map { start + $0 }))
    persist()
  }

  func shuffleUpcoming() {
    guard queue.current != nil else { return }
    queue.ids[(queue.index + 1)...].shuffle()
    persist()
  }

  func cycleRepeat() {
    queue.mode = queue.mode == .off ? .all : queue.mode == .all ? .one : .off
    persist()
  }

  func play(_ songs: [Song], at id: String, shuffle: Bool = false) {
    queue.ids = songs.map(\.id)
    if shuffle { queue.ids.shuffle() }
    queue.index = shuffle ? 0 : (queue.ids.firstIndex(of: id) ?? 0)
    loadFromStart()
  }
  func loadFromStart() {
    position = 0
    load()
  }
  private func load() {
    resetMix()
    guard let song else {
      engine.stop()
      loaded = false
      pause()
      return
    }
    engine.load(store.file(song), at: position)
    engine.volume = Float(volume)
    loaded = true
    watch()
    prepareNext()
    resume()
    recordPlay(song.id)
  }

  private func watch() {
    engine.onEnd = { [weak self, weak engine] in
      guard let self, let engine, self.engine === engine else { return }
      if engine.failed {
        self.pause()
        self.loaded = false
        self.store.error = Problem.invalid.localizedDescription
      } else if self.mix?.canPromote == true {
        self.handoff()
      } else {
        self.step(1, ended: true)
      }
    }
  }

  // Start audio immediately and save a burst of skips in a single library transaction.
  private func recordPlay(_ id: String) {
    pendingPlays[id] = (Date(), (pendingPlays[id]?.count ?? 0) + 1)
    historySave?.cancel()
    historySave = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: UInt64(350) * 1_000_000) } catch { return }
      self?.saveHistory()
    }
  }

  private func saveHistory() {
    historySave?.cancel()
    historySave = nil
    guard !pendingPlays.isEmpty else { return }
    let plays = pendingPlays
    pendingPlays.removeAll()
    store.update { db in
      for (id, play) in plays {
        db.songs[id]?.played = play.date
        db.songs[id]?.plays += play.count
      }
    }
  }
  func step(_ delta: Int, ended: Bool = false) {
    if queue.step(delta, ended: ended) {
      loadFromStart()
    } else {
      pause()
      seek(0)
    }
  }
  func reconcile() {
    let id = queue.current
    let before = queue.ids.prefix(queue.index).filter { store.library.songs[$0] != nil }.count
    queue.ids.removeAll { store.library.songs[$0] == nil }
    queue.index = min(before, max(0, queue.ids.count - 1))
    if queue.current != id {
      resetMix()
      engine.stop()
      loaded = false
      position = 0
      pause()
    }
    persist()
  }
  func toggle() { playing ? pause() : resume() }
  func resume() {
    guard song != nil else { return }
    guard loaded else {
      load()
      return
    }
    #if os(iOS)
      if !playing { try? AVAudioSession.sharedInstance().setActive(true) }
    #endif
    do { try output.start() } catch {
      playing = false
      store.error = error.localizedDescription
      return
    }
    if let recovery {
      let t = Double(recovery.step) / 24
      engine.rate = Float(recovery.rate + (1 - recovery.rate) * t * t * (3 - 2 * t))
    } else {
      engine.rate = 1
    }
    observeTime()
    playing = true
    restoreTempo()
    mix?.resume()
    announce()
  }
  func pause() {
    ramp?.cancel()
    mix?.pause()
    engine.pause()
    observer?.cancel()
    output.graph.pause()
    playing = false
    announce()
    saveHistory()
  }
  func seek(_ seconds: Double) {
    resetMix()
    position = min(max(0, seconds), song?.duration ?? 0)
    if loaded, let song {
      engine.load(store.file(song), at: position)
      engine.volume = Float(volume)
      watch()
      if playing { engine.rate = 1 }
    }
    prepareNext()
    announce()
  }
  func announce() {
    persist()
    let center = MPNowPlayingInfoCenter.default()
    guard let song else {
      center.nowPlayingInfo = nil
      return
    }
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: song.title, MPMediaItemPropertyArtist: song.artist,
      MPMediaItemPropertyAlbumTitle: song.album, MPMediaItemPropertyPlaybackDuration: song.duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(engine.rate) : 0.0,
    ]
    if let data = song.artwork, let image = PlatformImage(data: data) {
      info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
    center.nowPlayingInfo = info
    #if os(macOS)
      center.playbackState = playing ? .playing : .paused
    #endif
  }
}
#if os(macOS)
  typealias PlatformImage = NSImage
#else
  typealias PlatformImage = UIImage
#endif

#if SONORA_IOS15
extension Player: ObservableObject {}
#endif
