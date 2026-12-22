import OpenScreensCore
import SwiftUI
import UniformTypeIdentifiers

/// The app's settings. A tabbed window on the Mac, a navigation list on
/// iPhone and iPad — the panes themselves are shared.
public struct SettingsView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var pane = SettingsView.initialPane
    #endif

    public init() {}

    #if os(macOS)
    /// The panes of the Mac's Settings window.
    enum Pane: String, Hashable {
        case general, connections, shortcuts, tailscale, sshKeys, privacy, updates, about
    }

    private static var initialPane: Pane {
        #if DEBUG
        // Lets a scripted launch open Settings on a given pane.
        if let requested = ProcessInfo.processInfo.environment["OPENSCREENS_SETTINGS"].flatMap(Pane.init(rawValue:)) {
            return requested
        }
        #endif
        return .general
    }
    #endif

    public var body: some View {
        #if os(macOS)
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: Pane.general) {
                GeneralSettingsPane()
            }
            Tab("Connections", systemImage: "slider.horizontal.3", value: Pane.connections) {
                DefaultConnectionPane()
            }
            Tab("Shortcuts", systemImage: "command", value: Pane.shortcuts) {
                ShortcutsSettingsPane()
            }
            Tab("Tailscale", systemImage: "point.3.connected.trianglepath.dotted", value: Pane.tailscale) {
                TailscaleSettingsPane()
            }
            Tab("SSH Keys", systemImage: "key", value: Pane.sshKeys) {
                SSHKeysSettingsPane()
            }
            Tab("Privacy", systemImage: "hand.raised", value: Pane.privacy) {
                PrivacySettingsPane()
            }
            if model.updates.canUpdate {
                Tab("Updates", systemImage: "arrow.down.circle", value: Pane.updates) {
                    UpdatesSettingsPane()
                }
            }
            Tab("About", systemImage: "info.circle", value: Pane.about) {
                AboutPane()
            }
        }
        .scenePadding()
        .frame(width: 620, height: 560)
        #else
        NavigationStack {
            List {
                StarSection()
                Section {
                    link("General", "gearshape") { GeneralSettingsPane() }
                    link("Connection Defaults", "slider.horizontal.3") { DefaultConnectionPane() }
                    link("Shortcuts", "command") { ShortcutsSettingsPane() }
                }
                Section {
                    link("Tailscale", "point.3.connected.trianglepath.dotted") { TailscaleSettingsPane() }
                    link("SSH Keys", "key") { SSHKeysSettingsPane() }
                }
                Section {
                    link("Privacy & Backup", "hand.raised") { PrivacySettingsPane() }
                    link("About", "info.circle") { AboutPane() }
                }
                FollowSection()
            }
            .navigationTitle("Settings")
        }
        #endif
    }

    #if os(iOS)
    private func link<Destination: View>(
        _ title: LocalizedStringKey,
        _ symbol: String,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        } label: {
            Label(title, systemImage: symbol)
        }
    }
    #endif
}

// MARK: - General

struct GeneralSettingsPane: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var mcpPortText = ""
    #endif

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Library") {
                Picker("Layout", selection: $settings.libraryLayout) {
                    ForEach(LibraryLayout.allCases) { layout in
                        Text(layout.title).tag(layout)
                    }
                }
                if settings.libraryLayout == .grid {
                    Picker("Card Size", selection: $settings.libraryCardSize) {
                        ForEach(LibraryCardSize.allCases) { size in
                            Text(size.title).tag(size)
                        }
                    }
                    Toggle("Group by Tag", isOn: $settings.groupsLibraryByTag)
                }
                Picker("Sort By", selection: $settings.librarySort) {
                    ForEach(LibrarySort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                Toggle("Show Nearby Computers", isOn: $settings.showsNearbyComputers)
                #if os(macOS)
                Toggle("Show OpenScreens in the Menu Bar", isOn: $settings.showsMenuBarItem)
                #endif
            }

            Section {
                #if os(macOS)
                Toggle("Open New Sessions in Tabs", isOn: $settings.opensSessionsInTabs)
                #endif
                Toggle("Keep This Device Awake While Connected", isOn: $settings.keepsDisplayAwake)
                #if os(iOS)
                // A Mac's session ends with its window, which is not closed
                // by a stray touch.
                Toggle("Ask Before Disconnecting", isOn: $settings.confirmsDisconnect)
                #endif
                Toggle("Show Connection Statistics", isOn: $settings.showsStatisticsOverlay)
                #if os(macOS)
                Picker(selection: $settings.fullScreenToolbar) {
                    ForEach(FullScreenToolbarMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    Text("Toolbar in Full Screen")
                    Text("Hidden, the top of the screen shows the remote Mac's menu bar. Press ⌃⌥⌘T to show the toolbar.")
                }
                #endif
                #if os(iOS)
                Toggle("Haptic Feedback", isOn: $settings.hapticFeedback)
                #endif
            } header: {
                Text("Sessions")
            }

            #if os(macOS)
            Section {
                Toggle("Enable Local MCP Server", isOn: $settings.mcpServerEnabled)
                if settings.mcpServerEnabled {
                    TextField("Port", text: $mcpPortText, prompt: Text(verbatim: String(AppSettings.defaultMCPServerPort)))
                        .onSubmit(applyMCPPort)
                        .onChange(of: mcpPortText) { _, value in
                            if let port = Int(value.trimmingCharacters(in: .whitespaces)),
                               (1024...65535).contains(port) {
                                settings.mcpServerPort = port
                            }
                        }
                    LabeledContent("Status") {
                        Text(mcpStatusText)
                            .foregroundStyle(mcpStatusIsError ? .orange : .secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack(spacing: 12) {
                        Button("Copy Endpoint URL") {
                            let port = Int(model.mcpServer.listeningPort ?? UInt16(settings.mcpServerPort))
                            Pasteboard.copy("http://127.0.0.1:\(port)/mcp")
                        }
                        Button("Copy Client Config") {
                            let port = Int(model.mcpServer.listeningPort ?? UInt16(settings.mcpServerPort))
                            Pasteboard.copy(LocalMCPServer.clientConfigurationJSON(port: port))
                        }
                    }
                }
            } header: {
                Text("Local MCP Server")
            } footer: {
                Text("Listens on localhost (127.0.0.1) only so local tools can list, search, add and edit computers or open sessions. Passwords never leave OpenScreens, and requests are refused while the app is locked.")
            }
            #endif
        }
        .formStyle(.grouped)
        #if os(macOS)
        .onAppear {
            mcpPortText = String(model.settings.mcpServerPort)
        }
        #endif
    }

    #if os(macOS)
    private func applyMCPPort() {
        if let port = Int(mcpPortText.trimmingCharacters(in: .whitespaces)),
           (1024...65535).contains(port) {
            model.settings.mcpServerPort = port
        } else {
            mcpPortText = String(model.settings.mcpServerPort)
        }
    }

    private var mcpStatusIsError: Bool {
        if case .failed = model.mcpServer.status { return true }
        return false
    }

    private var mcpStatusText: String {
        switch model.mcpServer.status {
        case .stopped:
            String(localized: "Off")
        case .starting:
            String(localized: "Starting…")
        case .listening(let port):
            String(localized: "Listening on http://127.0.0.1:\(String(port))/mcp")
        case .failed(let message):
            message
        }
    }
    #endif
}

// MARK: - Connection defaults

struct DefaultConnectionPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                EmptyView()
            } footer: {
                Text("New computers and quick connections start with these settings. Each computer keeps its own copy afterwards.")
            }
            ConnectionSettingsForm(settings: $settings.defaultConnection, kind: .mac)
            Section {
                Button("Restore Defaults") {
                    settings.defaultConnection = ConnectionSettings()
                }
                .disabled(settings.defaultConnection == ConnectionSettings())
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Shortcuts

struct ShortcutsSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var editing: RemoteShortcut?

    var body: some View {
        Form {
            Section {
                if model.settings.customShortcuts.isEmpty {
                    Text("No custom shortcuts yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.settings.customShortcuts) { shortcut in
                    Button {
                        editing = shortcut
                    } label: {
                        HStack {
                            Label(shortcut.name, systemImage: shortcut.symbolName)
                            Spacer()
                            KeyCap(shortcut.keyString)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Delete", systemImage: "trash", role: .destructive) {
                            model.settings.customShortcuts.removeAll { $0.id == shortcut.id }
                        }
                    }
                }
                .onDelete { offsets in
                    model.settings.customShortcuts.remove(atOffsets: offsets)
                }
                .onMove { offsets, destination in
                    model.settings.customShortcuts.move(fromOffsets: offsets, toOffset: destination)
                }
                Button("Add Shortcut", systemImage: "plus") {
                    editing = RemoteShortcut(name: "", modifiers: [.command], key: .character("k"))
                }
            } header: {
                Text("My Shortcuts")
            } footer: {
                Text("Your shortcuts appear at the top of the Shortcuts menu in every session, alongside the built-in ones for each kind of computer.")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { shortcut in
            ShortcutEditor(shortcut: shortcut) { saved in
                if let index = model.settings.customShortcuts.firstIndex(where: { $0.id == saved.id }) {
                    model.settings.customShortcuts[index] = saved
                } else {
                    model.settings.customShortcuts.append(saved)
                }
            }
        }
    }
}

private struct ShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var shortcut: RemoteShortcut
    let onSave: (RemoteShortcut) -> Void

    private enum KeyKind: CaseIterable, Identifiable {
        case character, special, function
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .character: "Character"
            case .special: "Special Key"
            case .function: "Function Key"
            }
        }
    }

    /// A key of a keyboard. Not the "Key" that signs in to an SSH server,
    /// which other languages say with another word.
    private static let keyLabel = LocalizedStringResource(
        "Key (of a keyboard)", defaultValue: "Key",
        comment: "A key of a keyboard, as opposed to a key that signs in to a server.")

    @State private var keyKind = KeyKind.character
    @State private var character = "k"
    @State private var special = SpecialKey.returnKey
    @State private var function = 1

    private var key: RemoteKey {
        switch keyKind {
        case .character: .character(String(character.prefix(1)))
        case .special: .special(special)
        case .function: .function(function)
        }
    }

    private var isValid: Bool {
        !shortcut.name.trimmingCharacters(in: .whitespaces).isEmpty && key.keysym != 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $shortcut.name, prompt: Text("Show Launchpad"))
                }
                Section("Modifiers") {
                    modifierToggle("⌃  Control", .control)
                    modifierToggle("⌥  Option / Alt", .option)
                    modifierToggle("⇧  Shift", .shift)
                    modifierToggle("⌘  Command / Windows", .command)
                }
                Section(Self.keyLabel) {
                    Picker("Type", selection: $keyKind) {
                        ForEach(KeyKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    switch keyKind {
                    case .character:
                        TextField("Character", text: $character)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .onChange(of: character) { _, value in
                                if value.count > 1 { character = String(value.suffix(1)) }
                            }
                    case .special:
                        Picker(Self.keyLabel, selection: $special) {
                            ForEach(SpecialKey.allCases) { key in
                                Text(key.title).tag(key)
                            }
                        }
                    case .function:
                        Picker(Self.keyLabel, selection: $function) {
                            ForEach(1...20, id: \.self) { number in
                                Text("F\(number)").tag(number)
                            }
                        }
                    }
                }
                Section {
                    LabeledContent("Sends") {
                        KeyCap(shortcut.modifiers.symbols + key.glyph)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Shortcut")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var saved = shortcut
                        saved.key = key
                        saved.name = saved.name.trimmingCharacters(in: .whitespaces)
                        onSave(saved)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        #if os(macOS)
        .frame(width: 420, height: 480)
        #endif
        .onAppear {
            switch shortcut.key {
            case .character(let value):
                keyKind = .character
                character = value
            case .special(let value):
                keyKind = .special
                special = value
            case .function(let value):
                keyKind = .function
                function = value
            }
        }
    }

    private func modifierToggle(_ title: String, _ modifier: KeyModifiers) -> some View {
        Toggle(title, isOn: Binding(
            get: { shortcut.modifiers.contains(modifier) },
            set: { isOn in
                if isOn {
                    shortcut.modifiers.insert(modifier)
                } else {
                    shortcut.modifiers.remove(modifier)
                }
            }))
    }
}

// MARK: - Privacy and backup

struct PrivacySettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var showsEraseConfirmation = false
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var exportDocument: LibraryBackupDocument?
    @State private var importError: String?
    @State private var backups: [LibraryStore.BackupFile] = []

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle(BiometricGate.requirementTitle, isOn: $settings.requiresAuthentication)
                Toggle("Remember What Each Screen Looked Like", isOn: $settings.savesSessionPreviews)
                Button("Clear Saved Previews") {
                    model.previews.removeAll()
                }
            } header: {
                Text("Privacy")
            } footer: {
                Text("Previews are small pictures of each computer's screen from your last session, shown in the library. They stay on this device.")
            }

            Section {
                Toggle("Sync Library with iCloud", isOn: $settings.syncsWithICloud)
                if settings.syncsWithICloud {
                    LabeledContent("Status") {
                        Text(syncStatus)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("iCloud")
            } footer: {
                Text("Keeps your computers and groups the same on all your devices. Passwords are never part of that: they stay in your keychain, and travel between devices only through iCloud Keychain if you use it.")
            }

            Section {
                Button("Export Library…", systemImage: "square.and.arrow.up") {
                    if let data = try? model.library.exportBackup() {
                        exportDocument = LibraryBackupDocument(data: data)
                        isExporting = true
                    }
                }
                Button("Import Library…", systemImage: "square.and.arrow.down") {
                    isImporting = true
                }
                if !backups.isEmpty {
                    Menu("Restore an Automatic Backup") {
                        ForEach(backups) { backup in
                            Button("\(backup.date.formatted(date: .abbreviated, time: .omitted)) — \(backup.computerCount) computers") {
                                restore(backup)
                            }
                        }
                    }
                }
                if let error = model.library.backupError {
                    Label {
                        Text("The last automatic backup could not be written. \(error)")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("Backup")
            } footer: {
                Text("Backups contain your computers and their settings, never passwords. OpenScreens also keeps a daily automatic backup on this device.")
            }

            Section {
                Button("Erase All Content and Settings…", role: .destructive) {
                    showsEraseConfirmation = true
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { backups = model.library.automaticBackups() }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: .json,
            defaultFilename: String(localized: "OpenScreens Library")
        ) { _ in }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try model.library.importBackup(Data(contentsOf: url), strategy: .merge)
            } catch {
                importError = String(localized: "That file is not an OpenScreens library backup.")
            }
        }
        .alert("Couldn't Import", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog(
            "Erase everything?",
            isPresented: $showsEraseConfirmation,
            titleVisibility: .visible
        ) {
            Button("Erase on All My Devices", role: .destructive) {
                erase(everywhere: true)
            }
            Button("Erase This Device Only", role: .destructive) {
                erase(everywhere: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Erasing on all your devices removes every saved computer through iCloud, along with every saved password and SSH key. Erasing this device only removes the library, trusted servers, previews and preferences here, turns iCloud sync off on this device, and leaves your keychain alone. Both remove this device's automatic backups. Neither can be undone.")
        }
    }

    private func erase(everywhere: Bool) {
        model.eraseAllContent(everywhere: everywhere)
        backups = model.library.automaticBackups()
    }

    private var syncStatus: String {
        switch model.sync.status {
        case .disabled: String(localized: "Off")
        case .unavailable: String(localized: "iCloud is not available on this device")
        case .syncing: String(localized: "Syncing…")
        case .idle(let lastSync):
            lastSync.map { String(localized: "Synced \($0.formatted(.relative(presentation: .named)))") }
                ?? String(localized: "Up to date")
        case .failed(let message): message
        }
    }

    private func restore(_ backup: LibraryStore.BackupFile) {
        guard let data = try? Data(contentsOf: backup.url) else { return }
        do {
            try model.library.importBackup(data, strategy: .merge)
        } catch {
            importError = String(localized: "That backup could not be read.")
        }
    }
}

/// A library backup as an exportable file.
struct LibraryBackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - About

struct AboutPane: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return String(localized: "Version \(short) (\(build))")
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    AppIconImage(size: 72)
                    Text("OpenScreens")
                        .font(.title2.weight(.semibold))
                    Text(version)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Free and open-source remote desktop for Mac, iPhone and iPad.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            #if os(macOS)
            // On iPhone and iPad these two are on the first page of
            // Settings, which is where this pane is reached from.
            StarSection()
            FollowSection()
            #endif

            Section {
                outsideLink("Source Code on GitHub", "chevron.left.forwardslash.chevron.right", AppLinks.repository)
                outsideLink("Report a Problem", "ladybug", AppLinks.issues)
                outsideLink("Release Notes", "sparkles", AppLinks.releases)
            }

            Section {
                acknowledgement(
                    "rootshellVNC",
                    "RFB protocol engine with Apple Screen Sharing support. MIT License, © Rootshell LLC, Kit Knox.")
                acknowledgement(
                    String(localized: "SwiftNIO and SwiftNIO SSH"),
                    "Networking and SSH transport. Apache License 2.0, © Apple Inc. and the SwiftNIO project authors.")
                acknowledgement(
                    "BigInt",
                    "Arbitrary-precision arithmetic. MIT License, © Károly Lőrentey.")
                acknowledgement(
                    String(localized: "Contributors"),
                    "Code contributed before OpenScreens moved to the GPL. MIT License, © Justus Tan, anatoly505, Aland Baban, Zach Langbert, Sangrak Choi, Pilar Perez, Mohammad Abu-Garbeyyeh.")
            } header: {
                Text("Acknowledgements")
            } footer: {
                Text("OpenScreens is released under the GNU General Public License, version 3 or later. It is an independent project and is not affiliated with Apple Inc. or any other remote-desktop vendor.")
            }
        }
        .formStyle(.grouped)
    }

    private func outsideLink(_ title: LocalizedStringKey, _ systemImage: String, _ destination: URL) -> some View {
        Link(destination: destination) {
            OutsideLinkLabel {
                Text(title)
                    .foregroundStyle(Color.primary)
            } icon: {
                Image(systemName: systemImage)
            }
        }
    }

    private func acknowledgement(_ name: String, _ detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.body.weight(.medium))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
