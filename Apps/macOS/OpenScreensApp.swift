import Darwin
import OpenScreensUI
import SwiftUI

@main
struct OpenScreensApp: App {
    @NSApplicationDelegateAdaptor private var delegate: OpenScreensAppDelegate
    @State private var model = AppModel.shared

    init() {
        // A write to a closed socket or pipe returns EPIPE instead of ending
        // the app. Each connection handles the error on its own.
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        OpenScreensScenes(model: model)
    }
}
