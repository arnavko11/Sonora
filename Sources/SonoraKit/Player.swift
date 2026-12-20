import AVFoundation
import MediaPlayer
import SonoraCore
import SwiftUI

@MainActor @Observable final class Player {
  let store: Store
  @ObservationIgnored private var startup: Task<Void, Never>?
  @ObservationIgnored private var engine = AVPlayer()
  @ObservationIgnored private(set) var mix: AutoMix?
  @ObservationIgnored private var recovery: (rate: Double, step: Int)?
  @ObservationIgnored private var ramp: Task<Void, Never>?
  var autoMix = false {
    didSet {
      defaults.set(autoMix, forKey: "autoMix")
      resetMix()
      prepareNext()
    }
  }
  private var observer: Any?
  private var end: NSObjectProtocol?
  private var failure: NSObjectProtocol?
  private var audioEvents: [NSObjectProtocol] = []
  private var resumeAfterInterruption = false
  private var commands: [(MPRemoteCommand, Any)] = []
  @ObservationIgnored private var pendingPlays: [String: (date: Date, count: Int)] = [:]
  @ObservationIgnored private var historySave: Task<Void, Never>?
  var queue = Queue() {
    didSet {
      guard autoMix, oldValue.current == queue.current, oldValue.index == queue.index,
            nextSong?.id != mix?.id else { return }
      prepareNext()
    }
  }
  var playing = false
  var volume = 1.0 {
    didSet {
      if let mix { mix.setVolume(volume) } else { engine.volume = Float(volume) }
    }
  }
  var song: Song? { queue.current.flatMap { store.library.songs[$0] } }
  // Time advances four times per second. Only progress views need those updates.
  private(set) var position: Double = 0
  let defaults: UserDefaults
  init(_ store: Store, defaults: UserDefaults = .standard) {
    self.store = store
    self.defaults = defaults
    autoMix = defaults.bool(forKey: "autoMix")
    if let data = defaults.data(forKey: "queue"),
      let saved = try? JSONDecoder().decode(Queue.self, from: data)
    {
      queue = saved
      position = saved.position
    }
    observeTime()
    #if os(iOS)
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
      let notifications = NotificationCenter.default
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
    observer = engine.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
    ) { [weak self, weak engine] time in
      MainActor.assumeIsolated {
        guard let self, let engine, engine === self.engine, time.seconds.isFinite, self.engine.currentItem != nil else { return }
        let save = Int(self.position) != Int(time.seconds)
        self.position = max(0, time.seconds)
        if self.playing {
          self.mix?.tick(time.seconds)
        }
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
    guard autoMix, engine.currentItem != nil, let song, let next = nextSong else { return }
    mix = AutoMix(outgoing: engine, from: store.file(song), to: store.file(next),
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
    guard let mix, let plan = mix.plan, mix.canPromote, nextSong?.id == mix.id,
          let item = mix.incoming.currentItem, item.status == .readyToPlay else {
      step(1, ended: true)
      return
    }
    mix.promote()
    if let observer { engine.removeTimeObserver(observer) }
    engine = mix.incoming
    self.mix = nil
    observeTime()
    watch(item)
    _ = queue.step(1, ended: true)
    let elapsed = item.currentTime().seconds
    position = elapsed.isFinite ? elapsed : plan.cue + plan.duration * plan.ratio
    recovery = plan.rate == 1 ? nil : (plan.rate, 0)
    restoreTempo()
    recordPlay(mix.id)
    announce()
    prepareNext()
  }

  // Rate changes themselves trigger AVPlayer time observations. Drive the
  // ramp independently so a rate update cannot recursively trigger another.
  private func restoreTempo() {
    ramp?.cancel()
    guard let recovery, playing else { return }
    ramp = Task { [weak self] in
      for step in (recovery.step + 1)...24 {
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard let self, !Task.isCancelled, self.playing else { return }
        let t = Double(step) / 24
        let rate = recovery.rate + (1 - recovery.rate) * t * t * (3 - 2 * t)
        self.engine.playImmediately(atRate: Float(rate))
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
    startup?.cancel()
    startup = nil
    resetMix()
    guard let song else {
      engine.replaceCurrentItem(with: nil)
      pause()
      return
    }
    let item = AVPlayerItem(url: store.file(song))
    engine.automaticallyWaitsToMinimizeStalling = !autoMix
    if autoMix {
      engine.pause()
      item.audioTimePitchAlgorithm = .timeDomain
      startup = Task { [weak self] in
        _ = await AutoMix.attach(to: item)
        guard !Task.isCancelled, let self, self.engine.currentItem === item else { return }
        self.startup = nil
        if self.playing { self.resume() }
      }
    }
    engine.replaceCurrentItem(with: item)
    watch(item)
    if position > 0 { seek(position) } else { prepareNext() }
    resume()
    recordPlay(song.id)
  }

  private func watch(_ item: AVPlayerItem) {
    if let end { NotificationCenter.default.removeObserver(end) }
    if let failure { NotificationCenter.default.removeObserver(failure) }
    end = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
    ) { [weak self, weak item] _ in
      Task { @MainActor in
        guard let self, let item, self.engine.currentItem === item else { return }
        if self.mix?.active == true { self.handoff() } else { self.step(1, ended: true) }
      }
    }
    failure = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
    ) { [weak self, weak item] _ in
      Task { @MainActor in
        guard let self, let item, self.engine.currentItem === item else { return }
        self.pause()
        self.store.error = Problem.invalid.localizedDescription
      }
    }
  }

  // Start audio immediately and save a burst of skips in a single library transaction.
  private func recordPlay(_ id: String) {
    pendingPlays[id] = (Date(), (pendingPlays[id]?.count ?? 0) + 1)
    historySave?.cancel()
    historySave = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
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
      startup?.cancel()
      startup = nil
      resetMix()
      engine.replaceCurrentItem(with: nil)
      position = 0
      pause()
    }
    persist()
  }
  func toggle() { playing ? pause() : resume() }
  func resume() {
    guard song != nil else { return }
    guard engine.currentItem != nil else {
      load()
      return
    }
    #if os(iOS)
      if !playing { try? AVAudioSession.sharedInstance().setActive(true) }
    #endif
    if startup != nil {
      playing = true
      persist()
      return
    }
    if let recovery {
      let t = Double(recovery.step) / 24
      engine.playImmediately(atRate: Float(recovery.rate + (1 - recovery.rate) * t * t * (3 - 2 * t)))
    } else {
      engine.play()
    }
    playing = true
    restoreTempo()
    mix?.resume()
    announce()
  }
  func pause() {
    ramp?.cancel()
    mix?.pause()
    engine.pause()
    playing = false
    announce()
    saveHistory()
  }
  func seek(_ seconds: Double) {
    resetMix()
    position = min(max(0, seconds), song?.duration ?? 0)
    engine.seek(to: CMTime(seconds: position, preferredTimescale: 600))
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
