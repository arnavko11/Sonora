import AVFoundation
import CAutoMix
import SonoraCore

// Both decks share a running output. Promotion only changes which deck
// owns the queue position and the end-of-song callback.
@MainActor final class AutoMix {
  let id: String
  let steadyOutgoing: Bool
  let incoming: Deck
  private let outgoing: Deck
  private var preparation: Task<Void, Never>?
  private let nextURL: URL
  private var loading = false
  private var fade: Task<Void, Never>?
  private(set) var plan: MixPlan?
  private(set) var active = false
  private var progress = 0.0
  private var appliedSpeed: Float = 1
  var outgoingSpeed: Float { outgoing.rate }
  var outgoingTime: Double { outgoing.seconds }
  private var volume: Double
  private let finish: () -> Void

  init(
    outgoing: Deck, incoming: Deck, from: URL, to: URL, song: Song, next: Song, volume: Double,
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
    self.incoming = incoming
    incoming.volume = 0
    let length = song.duration
    let nextLength = next.duration
    preparation = Task(priority: .utility) { [weak self, weak outgoing] in
      let a = try? await MixAnalyzer.shared.analyze(from, intro: false)
      let b = try? await MixAnalyzer.shared.analyze(to, intro: true)
      guard !Task.isCancelled, let current = outgoing else { return }
      // currentTime may still reflect the pre-seek position.
      let now = max(position, current.seconds)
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
    incoming.load(nextURL, at: plan.cue)
    incoming.pitch.rate = Float(plan.rate)
    incoming.volume = 0
  }

  var outgoingVolume: Float { outgoing.volume }
  var outgoingSignalBuffers: UInt64 { outgoing.signal }
  var incomingSignalBuffers: UInt64 { incoming.signal }
  private var incomingPlaying: Bool {
    incoming.rate > 0 && incoming.signal > 0 && !incoming.failed
  }

  var canPromote: Bool { active && progress > 0 && incomingPlaying }

  var renderedEQ: Bool { outgoing.filtered && incoming.filtered }

  func setVolume(_ value: Double) {
    volume = value
    let (a, b) = Self.gains(at: Float(progress), style: plan?.style ?? .fade)
    outgoing.apply(a, volume: value)
    incoming.apply(b, volume: value)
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
    guard !active, incoming.ready, let plan, time >= plan.start - plan.leadIn - 0.8,
      outgoing.rate > 0, time < plan.start + plan.duration else { return }
    let remaining = plan.start - outgoing.seconds
    let speed = Float(plan.speed(at: remaining <= 0.8 ? plan.start : outgoing.seconds))
    if speed != appliedSpeed {
      appliedSpeed = speed
      outgoing.rate = speed
    }
    guard remaining <= 0.6 else { return }
    // A late seek or slow decode must not start a badly misaligned mix.
    guard remaining >= -0.15 else { cancel(); return }
    active = true
    setVolume(volume)
    runFade()
  }

  private func runFade() {
    fade?.cancel()
    fade = Task { [weak self] in
      while !Task.isCancelled {
        guard let delay = self?.advance() else { return }
        do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) } catch { return }
      }
    }
  }

  private var started = false
  private func advance() -> Int? {
    guard let plan else { return nil }
    let elapsed = outgoing.seconds - plan.start
    if elapsed < 0 { return 5 }
    if !started {
      started = true
      incoming.rate = Float(plan.rate)
    }
    let incomingElapsed = (incoming.seconds - plan.cue) / plan.ratio
    if incoming.failed || incoming.rate == 0 || elapsed - incomingElapsed > 0.35 ||
      (!incomingPlaying && elapsed > 0.5) {
      cancel()
      return nil
    }
    guard incomingPlaying else { return 10 }
    progress = min(1, elapsed / plan.duration)
    setVolume(volume)
    if progress >= 1 {
      finish()
      return nil
    }
    return 25
  }

  func pause() {
    guard active else { return }
    fade?.cancel()
    incoming.pause()
    if !started { active = false }
  }

  func resume() {
    if appliedSpeed != 1 { outgoing.rate = appliedSpeed }
    guard active, let plan else { return }
    incoming.rate = Float(plan.rate)
    runFade()
  }

  func cancel() {
    preparation?.cancel()
    fade?.cancel()
    incoming.stop()
    active = false
    plan = nil
    if appliedSpeed != 1 && outgoing.rate != 0 { outgoing.rate = 1 }
    appliedSpeed = 1
    progress = 0
    setVolume(volume)
  }

  func promote() {
    fade?.cancel()
    outgoing.stop()
    progress = 1
    setVolume(volume)
  }
}
