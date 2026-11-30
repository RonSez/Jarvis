import SwiftUI
import JarvisCore

@main
struct JarvisApp: App {
    var body: some Scene {
        MenuBarExtra("Jarvis", systemImage: "circle.hexagongrid.circle") {
            Button("Open Jarvis") {}
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}
