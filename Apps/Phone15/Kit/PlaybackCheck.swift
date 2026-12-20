#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import SonoraCore

@MainActor func checkPlayback(_ store: Store, _ player: Player) async throws {
  var songs = [Song]()
  for frequency in [220.0, 330.0] {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("Tone \(Int(frequency)).wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 8)!
    buffer.frameLength = buffer.frameCapacity
    for i in 0..<Int(buffer.frameLength) {
      buffer.floatChannelData![0][i] = 0.08 * Float(sin(Double(i) * frequency * 2 * .pi / 44100))
    }
    try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
    songs.append(try await store.install(file))
  }
  let restored = try Store(directory: store.root)
  guard songs.allSatisfy({ restored.library.songs[$0.id] != nil }) else { throw Problem.invalid }
  player.autoMix = true
  player.play(songs, at: songs[0].id)
  let mix = player.mix
  for _ in 0..<150 {
    try await Task.sleep(nanoseconds: 100_000_000)
    if player.song?.id == songs[1].id, player.position > 1, let mix,
      mix.incomingSignalBuffers > 0, mix.canPromote {
      let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("playback-ok")
      try "Import, database reload and audio handoff passed".write(to: file, atomically: true, encoding: .utf8)
      return
    }
  }
  throw Problem.invalid
}
#endif
