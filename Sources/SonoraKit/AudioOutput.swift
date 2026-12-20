import AVFoundation
import CAutoMix

// One render graph for the entire queue. Both sources stay connected even
// during handoff. Only sample buffers, gains and time-pitch parameters change.
final class AudioStream: @unchecked Sendable {
  let buffer = am_stream_create()!
  deinit { am_stream_destroy(buffer) }

  func source(_ format: AVAudioFormat) -> AVAudioSourceNode {
    AVAudioSourceNode(format: format) { [self] _, _, count, list in
      let channels = UnsafeMutableAudioBufferListPointer(list)
      guard channels.count == 2, let l = channels[0].mData, let r = channels[1].mData else {
        return kAudio_ParamError
      }
      _ = am_render(buffer, l.assumingMemoryBound(to: Float.self),
                    r.assumingMemoryBound(to: Float.self), Int32(count))
      return noErr
    }
  }
}

// Only the decoder task owns the file and converter. Neither file access
// nor allocation occurs in the audio callback.
private final class Decoder {
  let file: AVAudioFile
  let converter: AVAudioConverter
  let input, output: AVAudioPCMBuffer
  private var remaining: AVAudioFramePosition
  private var readError: Error?
  init(_ url: URL, position: Double) throws {
    let file = try AVAudioFile(forReading: url)
    self.file = file
    file.framePosition = min(file.length, AVAudioFramePosition(position * file.processingFormat.sampleRate))
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    remaining = AVAudioFramePosition((Double(file.length - file.framePosition)
      * format.sampleRate / file.processingFormat.sampleRate).rounded())
    guard let converter = AVAudioConverter(from: file.processingFormat, to: format),
      let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)
    else { throw CocoaError(.fileReadCorruptFile) }
    if file.processingFormat.channelCount == 1 { converter.channelMap = [0, 0] }
    self.converter = converter
    self.input = input
    self.output = output
  }

  func fill(_ stream: AudioStream) throws -> Bool {
    guard remaining > 0 else { return false }
    var error: NSError?
    output.frameLength = 0
    let status = converter.convert(to: output, error: &error) { [self] count, state in
      let available = file.length - file.framePosition
      guard available > 0 else {
        state.pointee = .endOfStream
        return nil
      }
      do {
        let amount = min(Int64(min(count, input.frameCapacity)), available)
        try file.read(into: input, frameCount: AVAudioFrameCount(amount))
      } catch {
        readError = error
        state.pointee = .endOfStream
        return nil
      }
      guard input.frameLength > 0 else {
        state.pointee = .endOfStream
        return nil
      }
      state.pointee = .haveData
      return input
    }
    if let readError { throw readError }
    if let error { throw error }
    guard status != .error, let data = output.floatChannelData else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let count = min(Int64(output.frameLength), remaining)
    am_write(stream.buffer, data[0], data[1], Int32(count))
    remaining -= count
    return remaining > 0 && status != .endOfStream && count > 0
  }
}

@MainActor final class Deck {
  let stream = AudioStream()
  let pitch = AVAudioUnitTimePitch()
  private var decoding: Task<Void, Never>?
  private var origin = 0.0
  private var running = false
  private var gain = AMGain(gain: 1, low: 1, mid: 1, high: 1)
  private(set) var ready = false
  private(set) var failed = false
  var onEnd: (() -> Void)?
  var rate: Float {
    get { running ? pitch.rate : 0 }
    set {
      running = newValue > 0
      if running && pitch.rate != newValue { pitch.rate = newValue }
      am_play(stream.buffer, running && ready ? 1 : 0)
    }
  }
  var volume: Float {
    get { gain.gain }
    set { gain.gain = newValue; am_eq(stream.buffer, gain) }
  }
  var seconds: Double { origin + (ready ? Double(am_position(stream.buffer)) / 48000 : 0) }
  var signal: UInt64 { ready ? am_signal_buffers(stream.buffer) : 0 }
  var filtered: Bool { am_filtered(stream.buffer) != 0 }

  func apply(_ target: AMGain, volume: Double) {
    gain = target
    self.volume = Float(volume) * target.gain
  }
  func pause() { rate = 0 }
  func stop() {
    pause()
    decoding?.cancel()
    onEnd = nil
    ready = false
    failed = false
    apply(AMGain(gain: 1, low: 1, mid: 1, high: 1), volume: 1)
  }

  func load(_ url: URL, at position: Double) {
    let previous = decoding
    stop()
    origin = position
    decoding = Task.detached(priority: .userInitiated) { [weak self, stream] in
      await previous?.value
      guard !Task.isCancelled else { return }
      am_reset(stream.buffer)
      do {
        let decoder = try Decoder(url, position: position)
        var started = false
        var more = true
        while more {
          try Task.checkCancellation()
          if am_space(stream.buffer) < 8192 {
            try await Task.sleep(nanoseconds: UInt64(180) * 1_000_000)
            continue
          }
          more = try autoreleasepool { try decoder.fill(stream) }
          if !started {
            started = true
            await self?.prepared()
          }
        }
      } catch {
        guard !Task.isCancelled else { return }
        print("Sonora decoder failed: \(error)")
        if am_space(stream.buffer) == 48000 * 4 {
          await self?.ended(failed: true)
          return
        }
      }
      // Decoding runs ahead of playback. Always drain buffered audio before
      // signaling the transport, including a partial last packet.
      do {
        while am_space(stream.buffer) < 48000 * 4 {
          try await Task.sleep(nanoseconds: UInt64(25) * 1_000_000)
        }
        try await Task.sleep(nanoseconds: UInt64(80) * 1_000_000)
        await self?.ended(failed: false)
      } catch { return }
    }
  }
  private func prepared() {
    guard !Task.isCancelled else { return }
    ready = true
    if running { am_play(stream.buffer, 1) }
  }
  private func ended(failed: Bool) {
    guard !Task.isCancelled else { return }
    self.failed = failed
    onEnd?()
  }
  deinit { decoding?.cancel() }
}

@MainActor final class AudioOutput {
  let graph = AVAudioEngine()
  let first = Deck(), second = Deck()
  init() {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    for deck in [first, second] {
      let source = deck.stream.source(format)
      graph.attach(source)
      graph.attach(deck.pitch)
      graph.connect(source, to: deck.pitch, format: format)
      graph.connect(deck.pitch, to: graph.mainMixerNode, format: format)
    }
  }
  func start() throws {
    if !graph.isRunning { try graph.start() }
  }
}
