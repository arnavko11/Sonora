import AVFoundation
import CAutoMix
import MediaToolbox
import SonoraCore

// The standby AVPlayer becomes the primary player at handoff. Decoding and
// pitch-preserving time stretch stay in AVFoundation, including in background.
@MainActor final class AutoMix {
  let id: String
  let incoming: AVPlayer
  private let outgoing: AVPlayer
  private var outTap: MTAudioProcessingTap?
  private var inTap: MTAudioProcessingTap?
  private var preparation: Task<Void, Never>?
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
    position: Double,
    finish: @escaping () -> Void
  ) {
    self.outgoing = outgoing
    self.volume = volume
    self.finish = finish
    id = next.id
    let item = AVPlayerItem(url: to)
    item.audioTimePitchAlgorithm = .spectral
    incoming = AVPlayer(playerItem: item)
    incoming.volume = 0
    incoming.automaticallyWaitsToMinimizeStalling = false
    let length = song.duration
    let nextLength = next.duration
    preparation = Task(priority: .utility) { [weak self, weak outgoing] in
      let a = try? await MixAnalyzer.shared.analyze(from, intro: false)
      let b = try? await MixAnalyzer.shared.analyze(to, intro: true)
      guard !Task.isCancelled, let current = outgoing?.currentItem else { return }
      // currentTime may still reflect the pre-seek position.
      let earliest = max(position, current.currentTime().seconds) + 0.35
      let plan = MixPlan.make(
        out: a, into: b, length: length, nextLength: nextLength,
        earliest: earliest)
      if plan.outgoingRate != 1 { current.audioTimePitchAlgorithm = .spectral }
      if plan.usesEQ {
        let outTap = await Self.attach(to: current)
        let inTap = await Self.attach(to: item)
        guard !Task.isCancelled else { return }
        self?.outTap = outTap
        self?.inTap = inTap
      }
      let cue = CMTime(seconds: plan.cue, preferredTimescale: 48000)
      guard await item.seek(to: cue, toleranceBefore: .zero, toleranceAfter: .zero),
        !Task.isCancelled, let player = self?.incoming
      else { return }
      if player.status == .readyToPlay {
        _ = await player.preroll(atRate: Float(plan.rate))
      }
      if !Task.isCancelled { self?.plan = plan }
    }
  }

  private static func attach(to item: AVPlayerItem) async -> MTAudioProcessingTap? {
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

  var renderedEQ: Bool {
    guard let outTap, let inTap else { return false }
    return am_filtered(outTap) != 0 && am_filtered(inTap) != 0
  }

  func setVolume(_ value: Double) {
    volume = value
    let swap: Int32 = plan?.usesEQ == true && outTap != nil && inTap != nil ? 1 : 0
    // Let the high frequencies introduce the next track early. Move the
    // bass through the center gradually rather than killing both bass lines.
    let t = Float(progress)
    var a = am_gain(t, 0, swap)
    var b = am_gain(t, 1, swap)
    if swap != 0 {
      let width: Float = plan?.style == .pivot ? 0.20 : 0.36
      let x = min(1, max(0, 0.5 + (t - 0.5) / width))
      let bass = x * x * (3 - 2 * x)
      a.low = sqrt(1 - bass)
      b.low = sqrt(bass)
      if plan?.style == .pivot || plan?.style == .exchange {
        // Limit competing vocals and percussion when the keys or grids differ.
        a.mid *= 1 - 0.65 * bass
        b.mid *= 0.35 + 0.65 * bass
      }
    }
    outgoing.volume = Float(value) * a.gain
    incoming.volume = Float(value) * b.gain
    if let outTap { am_eq(outTap, a) }
    if let inTap { am_eq(inTap, b) }
  }

  func tick(_ time: Double) {
    guard !active, let plan, time >= plan.start - plan.leadIn - 0.8,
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
      outgoing.rate = speed
    }
    guard remaining <= 0.6 else { return }
    let lead = max(0.04, remaining / plan.outgoingRate)
    let host = CMClockGetTime(CMClockGetHostTimeClock())
    let when = CMTimeAdd(host, CMTime(seconds: lead, preferredTimescale: 1_000_000))
    let cue = plan.cue + max(0, lead - remaining / plan.outgoingRate) * plan.rate
    active = true
    setVolume(volume)
    incoming.setRate(
      Float(plan.rate), time: CMTime(seconds: cue, preferredTimescale: 48000),
      atHostTime: when)
    runFade()
  }

  private func runFade() {
    fade?.cancel()
    fade = Task { [weak self] in
      while !Task.isCancelled {
        guard self?.advance() == true else { return }
        do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
      }
    }
  }

  private func advance() -> Bool {
    guard let plan else { return false }
    let time = outgoing.currentTime().seconds
    guard time.isFinite else { return true }
    if incoming.currentItem?.status == .failed {
      cancel()
      return false
    }
    progress = min(1, max(0, (time - plan.start) / plan.duration))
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
    incoming.automaticallyWaitsToMinimizeStalling = true
  }
}
