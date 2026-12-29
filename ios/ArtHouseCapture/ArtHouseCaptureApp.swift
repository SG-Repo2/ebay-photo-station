import SwiftUI

@main
struct ArtHouseCaptureApp: App {
    var body: some Scene {
        WindowGroup {
            // Hosted tests must never start a real camera or contact configured intake.
            if NSClassFromString("XCTestCase") == nil { RootView() }
        }
    }
}
