import SonoraKit
import SwiftUI

@main struct SonoraApp: App {
  @State private var session = Session()
  var body: some Scene {
    #if os(macOS)
      WindowGroup("SONORA") { Root(session: session) }
        .defaultSize(width: 1160, height: 800)
        .commands { PlaybackCommands(session: session) }
      MenuBarExtra("SONORA", systemImage: "waveform") { MenuControls(session: session) }
      Settings { Preferences(session: session) }
    #else
      WindowGroup("SONORA") { Root(session: session) }
    #endif
  }
}
