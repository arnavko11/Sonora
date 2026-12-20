import AVFoundation
import CAutoMix
import MediaToolbox
import SonoraCore

// The standby AVPlayer becomes the primary player at handoff. Decoding and
// pitch-preserving time stretch stay in AVFoundation, including in background.
@MainActor final class AutoMix {
  let id: String
  let steadyOutgoing: Bool
  let incoming: AVPlayer
  private let outgoing: AVPlayer
  // Never replace the audio mix of a playing item. It can interrupt the
  // renderer even if every EQ band is at unity.
  private var outTap: MTAudioProcessingTap? {
    outgoing.currentItem?.audioMix?.inputParameters.first?.audioTapProcessor
  }
  private var inTap: MTAudioProcessingTap?
  private var preparation: Task<Void, Never>?
  private let nextURL: URL
  private var loading = false
  private var ready = false
  private var fade: Task<Void, Never>?
  private(set) var plan: MixPlan?
  private(set) var active = false
  private var progress = 0.0
  private var appliedSpeed: Float = 1
  var outgoingSpeed: Float { outgoing.rate }
  var outgoingTime: Double { outgoing.currentTime().seconds }
  private var volume: Double
  private let finish: () -> Void

  init(
    outgoing: AVPlayer, from: URL, to: URL, song: Song, next: Song, volume: Double,
    position: Double, steadyOutgoing: Bool,
    finish: @escaping () -> Void
  ) {
    // On Bluetooth keep the audible stream at 1x. Match the beat on
    // the muted player before scheduling it against the host clock.
    self.steadyOutgoing = steadyOutgoing
    self.outgoing = outgoing
    self.volume = volume
    self.finish = finish
    id = next.id
    nextURL = to
    incoming = AVPlayer()
    incoming.volume = 0
    incoming.automaticallyWaitsToMinimizeStalling = false
    let length = song.duration
    let nextLength = next.duration
    preparation = Task(priority: .utility) { [weak self, weak outgoing] in
      let a = try? await MixAnalyzer.shared.analyze(from, intro: false)
      let b = try? await MixAnalyzer.shared.analyze(to, intro: true)
      guard !Task.isCancelled, let current = outgoing?.currentItem else { return }
      // currentTime may still reflect the pre-seek position.
      let now = max(position, current.currentTime().seconds)
      let earliest = now + 0.35
      let plan = MixPlan.make(
        out: a, into: b, length: length, nextLength: nextLength,
        earliest: earliest, steadyOutgoing: steadyOutgoing)
      self?.plan = plan
      self?.prepareIfNeeded(at: now)
    }
  }

  // Analyze early, but keep the next decoder off the active audio path
  // until two seconds before the tempo lead-in. This also avoids opening
  // every intermediate queue choice when the user reorders songs.
  private func prepareIfNeeded(at time: Double) {
    guard let plan, !loading, time >= plan.start - plan.leadIn - 2.8 else { return }
    loading = true
    let item = AVPlayerItem(url: nextURL)
    item.audioTimePitchAlgorithm = .timeDomain
    preparation = Task { [weak self] in
      // Even a plain fade can promote this item into the next EQ blend.
      let tap = await Self.attach(to: item)
      guard !Task.isCancelled, let player = self?.incoming else { return }
      self?.inTap = tap
      player.replaceCurrentItem(with: item)
      for _ in 0..<100 {
        if player.status != .unknown && item.status != .unknown { break }
        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
      }
      guard !Task.isCancelled, player.status == .readyToPlay, item.status == .readyToPlay
      else { return }
      if plan.cue > 0 {
        let cue = CMTime(seconds: plan.cue, preferredTimescale: 48000)
        guard await item.seek(to: cue, toleranceBefore: .zero, toleranceAfter: .zero),
          !Task.isCancelled else { return }
      }
      guard await player.preroll(atRate: Float(plan.rate)), !Task.isCancelled else { return }
      self?.ready = true
    }
  }

  static func attach(to item: AVPlayerItem) async -> MTAudioProcessingTap? {
    if let tap = item.audioMix?.inputParameters.first?.audioTapProcessor { return tap }
    guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
      !Task.isCancelled, let tap = am_create_tap()
    else { return nil }
    let params = AVMutableAudioMixInputParameters(track: track)
    params.audioTapProcessor = tap
    let mix = AVMutableAudioMix()
    mix.inputParameters = [params]
    item.audioMix = mix
    return tap
  }

  var outgoingVolume: Float { outgoing.volume }
  var outgoingSignalBuffers: UInt64 { outTap.map { am_signal_buffers($0) } ?? 0 }
  var incomingSignalBuffers: UInt64 { inTap.map { am_signal_buffers($0) } ?? 0 }

  private var incomingPlaying: Bool {
    guard let plan, incoming.timeControlStatus == .playing,
      incoming.currentTime().seconds > plan.cue,
      inTap == nil || incomingSignalBuffers > 0 else { return false }
    return true
  }

  var canPromote: Bool { active && progress > 0 && incomingPlaying }

  var renderedEQ: Bool {
    guard let outTap, let inTap else { return false }
    return am_filtered(outTap) != 0 && am_filtered(inTap) != 0
  }

  func setVolume(_ value: Double) {
    volume = value
    let outTap = self.outTap
    let style: MixPlan.Style = outTap != nil && inTap != nil ? (plan?.style ?? .fade) : .fade
    let (a, b) = Self.gains(at: Float(progress), style: style)
    outgoing.volume = Float(value) * a.gain
    incoming.volume = Float(value) * b.gain
    if let outTap { am_eq(outTap, a) }
    if let inTap { am_eq(inTap, b) }
  }

  // The player already applies the overall crossfade. Normalize each
  // band against that gain to avoid a second fade and a hollow midpoint.
  static func gains(at t: Float, style: MixPlan.Style) -> (AMGain, AMGain) {
    let swap: Int32 = style == .fade ? 0 : 1
    var a = am_gain(t, 0, swap)
    var b = am_gain(t, 1, swap)
    guard swap != 0 else { return (a, b) }
    func exchange(_ width: Float) -> (Float, Float) {
      let x = min(1, max(0, 0.5 + (t - 0.5) / width))
      let mix = x * x * (3 - 2 * x)
      return (sqrt(1 - mix) / max(0.001, a.gain), sqrt(mix) / max(0.001, b.gain))
    }
    (a.low, b.low) = exchange(style == .pivot ? 0.12 : 0.26)
    // Keep a single dominant vocal through a key change. A pivot has
    // only one aligned hit, so narrow the percussion overlap as well.
    if style == .pivot || style == .exchange {
      (a.mid, b.mid) = exchange(style == .pivot ? 0.22 : 0.42)
    }
    if style == .pivot { (a.high, b.high) = exchange(0.62) }
    return (a, b)
  }

  func tick(_ time: Double) {
    prepareIfNeeded(at: time)
    guard !active, ready, let plan, time >= plan.start - plan.leadIn - 0.8,
      incoming.currentItem?.status == .readyToPlay, outgoing.rate > 0
    else { return }
    let now = outgoing.currentTime().seconds
    guard now.isFinite, now < plan.start + plan.duration else { return }
    // Changing AVPlayer.rate also sends time notifications. Quantize the
    // ramp and write each step once, even for reentrant callbacks.
    let remaining = plan.start - now
    let sample = remaining <= 0.8 ? plan.start : floor(now * 4) / 4
    let speed = Float(plan.speed(at: sample))
    if speed != appliedSpeed {
      appliedSpeed = speed
      outgoing.playImmediately(atRate: speed)
    }
    guard remaining <= 0.6 else { return }
    let lead = max(0.04, remaining / plan.outgoingRate)
    let host = CMClockGetTime(CMClockGetHostTimeClock())
    let when = CMTimeAdd(host, CMTime(seconds: lead, preferredTimescale: 1_000_000))
    let cue = plan.cue + max(0, lead - remaining / plan.outgoingRate) * plan.rate
    active = true
    setVolume(volume)
    // Retain the prerolled buffers unless a late tick needs a different cue.
    let target: CMTime = cue == plan.cue ? .invalid : CMTime(seconds: cue, preferredTimescale: 48000)
    incoming.setRate(Float(plan.rate), time: target, atHostTime: when)
    runFade()
  }

  private func runFade() {
    fade?.cancel()
    fade = Task { [weak self] in
      // A resume starts a fresh observation window. AVPlayer may still
      // report .paused on the first few ticks after playImmediately.
      var waitingSince: Double?
      while !Task.isCancelled {
        guard self?.advance(waitingSince: &waitingSince) == true else { return }
        do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
      }
    }
  }

  private func advance(waitingSince: inout Double?) -> Bool {
    guard let plan else { return false }
    let time = outgoing.currentTime().seconds
    guard time.isFinite else { return true }
    // The outgoing clock alone cannot tell us whether the second player
    // started. Keep full gain during startup and abandon a missed beat
    // instead of fading to a stalled item or promoting it at end of file.
    let elapsed = time - plan.start
    let incomingElapsed = (incoming.currentTime().seconds - plan.cue) / plan.ratio
    if incoming.currentItem?.status == .failed {
      cancel()
      return false
    }
    guard elapsed > 0 else { return true }
    guard incomingPlaying, incomingElapsed >= elapsed - 0.5 else {
      let since = waitingSince ?? time
      waitingSince = since
      if time - since < 0.35 { return true }
      cancel()
      return false
    }
    waitingSince = nil
    progress = min(1, elapsed / plan.duration)
    setVolume(volume)
    if progress >= 1 {
      finish()
      return false
    }
    return true
  }

  func pause() {
    guard active else { return }
    fade?.cancel()
    incoming.pause()
    if progress == 0 { active = false }
  }

  func resume() {
    if appliedSpeed != 1 { outgoing.rate = appliedSpeed }
    guard active, let plan else { return }
    incoming.playImmediately(atRate: Float(plan.rate))
    runFade()
  }

  func cancel() {
    preparation?.cancel()
    fade?.cancel()
    incoming.cancelPendingPrerolls()
    incoming.pause()
    active = false
    plan = nil
    if appliedSpeed != 1 && outgoing.rate != 0 { outgoing.rate = 1 }
    appliedSpeed = 1
    progress = 0
    setVolume(volume)
  }

  func promote() {
    fade?.cancel()
    outgoing.pause()
    progress = 1
    setVolume(volume)
  }
}
