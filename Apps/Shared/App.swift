import SonoraKit
import SwiftUI

@main struct SonoraApp: App {
    @State private var session = Session()
    var body: some Scene {
        WindowGroup("SONORA") { Root(session:session) }
        #if os(macOS)
        .defaultSize(width:1160,height:800)
        .commands { PlaybackCommands(session:session) }
        MenuBarExtra("SONORA",systemImage:"waveform") { MenuControls(session:session) }
        Settings { Preferences(session:session) }
        #endif
    }
}
