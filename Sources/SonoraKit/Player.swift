import AVFoundation
import MediaPlayer
import SonoraCore
import SwiftUI

@MainActor @Observable final class Player {
  let store: Store
  private let engine = AVPlayer()
  private var observer: Any?
  private var end: NSObjectProtocol?
  private var failure: NSObjectProtocol?
  private var audioEvents: [NSObjectProtocol] = []
  private var resumeAfterInterruption = false
  private var commands: [(MPRemoteCommand, Any)] = []
  @ObservationIgnored private var pendingPlays: [String: (date: Date, count: Int)] = [:]
  @ObservationIgnored private var historySave: Task<Void, Never>?
  var queue = Queue()
  var playing = false
  var volume = 1.0 { didSet { engine.volume = Float(volume) } }
  var song: Song? { queue.current.flatMap { store.library.songs[$0] } }
  // Time advances four times per second. Only progress views need those updates.
  private(set) var position: Double = 0
  let defaults: UserDefaults
  init(_ store: Store, defaults: UserDefaults = .standard) {
    self.store = store
    self.defaults = defaults
    if let data = defaults.data(forKey: "queue"),
      let saved = try? JSONDecoder().decode(Queue.self, from: data)
    {
      queue = saved
      position = saved.position
    }
    observer = engine.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
    ) { [weak self] time in
      MainActor.assumeIsolated {
        guard let self, time.seconds.isFinite, self.engine.currentItem != nil else { return }
        let save = Int(self.position) != Int(time.seconds)
        self.position = max(0, time.seconds)
        if save { self.persist() }
      }
    }
    #if os(iOS)
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
      let notifications = NotificationCenter.default
      audioEvents.append(
        notifications.addObserver(
          forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] event in
          guard let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
          else { return }
          Task { @MainActor in self?.pause() }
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
    if let end { NotificationCenter.default.removeObserver(end) }
    if let failure { NotificationCenter.default.removeObserver(failure) }
    guard let song else {
      engine.replaceCurrentItem(with: nil)
      pause()
      return
    }
    let item = AVPlayerItem(url: store.file(song))
    engine.replaceCurrentItem(with: item)
    end = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
    ) { [weak self, weak item] _ in
      Task { @MainActor in
        guard let self, let item, self.engine.currentItem === item else { return }
        self.step(1, ended: true)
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
    if position > 0 { seek(position) }
    resume()
    recordPlay(song.id)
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
    engine.play()
    playing = true
    announce()
  }
  func pause() {
    engine.pause()
    playing = false
    announce()
    saveHistory()
  }
  func seek(_ seconds: Double) {
    position = min(max(0, seconds), song?.duration ?? 0)
    engine.seek(to: CMTime(seconds: position, preferredTimescale: 600))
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
      MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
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
