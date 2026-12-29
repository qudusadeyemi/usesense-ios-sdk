import SwiftUI
import UseSenseSDK
import UseSenseAddress
import UseSenseAR

@main
struct SPMApp: App {
    var body: some Scene {
        WindowGroup { Text("UseSense \(UseSense.version)") }
    }
}
