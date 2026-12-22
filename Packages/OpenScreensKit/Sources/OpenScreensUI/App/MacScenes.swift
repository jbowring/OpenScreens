#if os(macOS)
import AppKit
import OpenScreensCore
import SwiftUI

/// Identifiers of the app's windows.
public enum WindowID {
    public static let library = "library"
    public static let session = "session"
    public static let files = "files"
}

/// Every scene of the Mac app: the library, one window per session, and
/// Settings. The app target only has to create the model and return this.
public struct OpenScreensScenes: Scene {
    @Environment(\.openWindow) private var openWindow
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
        // Let AppKit offer Show Tab Bar, Merge All Windows and tab dragging
        // for session windows. Non-session windows opt out individually.
        NSWindow.allowsAutomaticWindowTabbing = true
    }

    public var body: some Scene {
        Window("OpenScreens", id: WindowID.library) {
            LibraryView()
                .disallowsWindowTabbing()
                .updateNotices()
                .appLock()
                .environment(model)
                .frame(minWidth: 720, minHeight: 440)
                .onReceive(NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification)) { _ in
                    // Look for computers and catch up with iCloud whenever
                    // the app comes to the front; both are no-ops when
                    // there is nothing new.
                    model.becomeActive()
                }
                .task {
                    model.becomeActive()
                }
                .onWindowVisibilityChange { model.isLibraryVisible = $0 }
        }
        .defaultSize(width: 980, height: 640)
        // Always start with the library on screen, whichever windows were
        // open when the app last quit.
        .defaultLaunchBehavior(.presented)
        .commands {
            LibraryCommands(model: model)
        }
        .onChange(of: model.pendingLink) {
            // The library takes a link in as soon as it sees it. One that is
            // still there after a moment has found its window closed, or the
            // app locked.
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                openWaitingLink()
            }
        }

        WindowGroup(id: WindowID.session, for: RemoteSession.ID.self) { $sessionID in
            SessionWindow(sessionID: sessionID)
                .appLock()
                .environment(model)
        }
        .defaultSize(width: 1280, height: 800)
        .restorationBehavior(.disabled)
        .commands {
            SessionCommands(model: model)
        }

        WindowGroup("Files", id: WindowID.files, for: Computer.self) { $computer in
            if let computer {
                FileBrowserView(computer: computer)
                    .disallowsWindowTabbing()
                    .appLock()
                    .environment(model)
                    .frame(minWidth: 520, minHeight: 360)
            }
        }
        .defaultSize(width: 720, height: 520)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                // The switch for the lock is in here too.
                .appLock()
                .environment(model)
        }

        MenuBarExtra(
            "OpenScreens",
            systemImage: "macbook.and.iphone",
            isInserted: Binding(
                get: { model.settings.showsMenuBarItem },
                set: { model.settings.showsMenuBarItem = $0 })
        ) {
            MenuBarContent()
                .environment(model)
        }
    }

    private func openWaitingLink() {
        switch model.pendingLink {
        case .computer(let id) where !model.isLocked:
            // As from the menu bar, where the library stays closed as well.
            model.pendingLink = nil
            guard let computer = model.library.computer(id) else { return }
            openWindow(id: WindowID.session, value: model.sessions.open(computer).id)
        case .some:
            // Whether to connect to an address is the library's to ask, and
            // it is where the app is unlocked.
            openWindow(id: WindowID.library)
        case nil:
            break
        }
    }
}

/// The menu bar item: favourites and recents, one click from anywhere.
private struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // A locked app does not list its computers here either.
        let favorites: [Computer] = model.isLocked ? [] : model.library.favorites
        let recents: [Computer] = model.isLocked
            ? []
            : Array(model.library.recents.filter { !$0.isFavorite }.prefix(6))

        if model.isLocked {
            Text("OpenScreens Is Locked")
        } else if favorites.isEmpty, recents.isEmpty {
            Text("No Favorites or Recent Computers")
        }
        if !favorites.isEmpty {
            Section("Favorites") {
                ForEach(favorites) { computer in
                    button(for: computer)
                }
            }
        }
        if !recents.isEmpty {
            Section("Recents") {
                ForEach(recents) { computer in
                    button(for: computer)
                }
            }
        }
        Divider()
        Button("Show Library") {
            openWindow(id: WindowID.library)
            NSApp.activate()
        }
        SettingsLink {
            Text("Settings…")
        }
        Divider()
        Button("Quit OpenScreens") {
            NSApp.terminate(nil)
        }
    }

    private func button(for computer: Computer) -> some View {
        Button {
            let session = model.sessions.open(computer)
            openWindow(id: WindowID.session, value: session.id)
            NSApp.activate()
        } label: {
            Label(computer.displayName, systemImage: computer.kind.symbolName)
        }
    }
}

/// The window that hosts one session.
struct SessionWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    let sessionID: RemoteSession.ID?
    @State private var isFullScreen = false

    var body: some View {
        if let session = model.sessions.session(sessionID) {
            SessionView(session: session) {
                close(session)
            }
            .navigationTitle(session.computer.displayName)
            .navigationSubtitle(subtitle(for: session))
            .sessionToolbar(for: session)
            // In full screen the remote screen gets all of it: the title and
            // toolbar come back with the menu bar when the pointer goes to
            // the top, unless they are to stay.
            .toolbar(hidesTopEdge(for: session) ? .hidden : .automatic, for: .windowToolbar)
            .windowToolbarFullScreenVisibility(
                model.settings.fullScreenToolbar == .alwaysShown || session.revealsFullScreenToolbar
                    ? .visible : .onHover)
            .background {
                FullScreenTopEdge(hidesMenuBar: hidesTopEdge(for: session)) { fullScreen in
                    isFullScreen = fullScreen
                    if !fullScreen { session.revealsFullScreenToolbar = false }
                }
            }
            .focusedSceneValue(\.activeSession, session)
            .keepsDisplayAwake(session.isConnected && model.settings.keepsDisplayAwake)
            .frame(minWidth: 480, minHeight: 320)
            // Close the session only when the window itself closes, never when
            // switching to another tab in the same window.
            .sessionWindowTabbing(
                opensInTabs: model.settings.opensSessionsInTabs,
                tabToolTip: session.computer.displayAddress
            ) {
                model.sessions.close(session)
            }
        } else {
            // A session window restored without its session has nothing to show.
            Color.black
                .onAppear {
                    dismissWindow(id: WindowID.session, value: sessionID)
                }
        }
    }

    /// Whether the window gives the top edge of the screen to the remote Mac:
    /// in full screen, with the toolbar setting at Hide, until Show Toolbar.
    private func hidesTopEdge(for session: RemoteSession) -> Bool {
        isFullScreen && model.settings.fullScreenToolbar == .hidden && !session.revealsFullScreenToolbar
    }

    private func subtitle(for session: RemoteSession) -> String {
        switch session.phase {
        case .connected:
            let size = session.remoteSize
            guard size.width > 0 else { return session.modeTitle }
            return "\(session.modeTitle) — \(Int(size.width)) × \(Int(size.height))"
        case .connecting, .idle: return String(localized: "Connecting…")
        case .reconnecting: return String(localized: "Reconnecting…")
        case .awaitingCredentials: return String(localized: "Waiting for sign in")
        case .awaitingHostKey(let prompt):
            return prompt.subject == .sshServer
                ? String(localized: "Verifying the SSH server")
                : String(localized: "Verifying the computer")
        case .awaitingSessionChoice: return String(localized: "Choosing a session")
        case .failed: return String(localized: "Not connected")
        case .ended: return ""
        }
    }

    private func close(_ session: RemoteSession) {
        model.sessions.close(session)
        dismissWindow(id: WindowID.session, value: session.id)
    }
}

// MARK: - Focused session

struct ActiveSessionKey: FocusedValueKey {
    typealias Value = RemoteSession
}

extension FocusedValues {
    /// The session in the key window, for menu commands to act on.
    var activeSession: RemoteSession? {
        get { self[ActiveSessionKey.self] }
        set { self[ActiveSessionKey.self] = newValue }
    }
}
#endif
