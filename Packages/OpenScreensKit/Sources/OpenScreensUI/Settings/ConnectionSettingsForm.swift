import OpenScreensCore
import SwiftUI

/// The form sections that edit a ``ConnectionSettings`` value.
///
/// Used in three places — a computer's editor, the app-wide defaults, and the
/// live session inspector — so a setting looks and reads the same wherever it
/// is changed.
struct ConnectionSettingsForm: View {
    @Binding var settings: ConnectionSettings
    /// The kind of computer being configured, which decides what is offered.
    var kind: ComputerKind = .mac
    /// How its screen is shared. Remote Desktop has no modes to choose.
    var remoteProtocol: ScreenSharingProtocol = .vnc
    #if os(iOS)
    /// The posture the folding section is editing the settings of.
    @State private var editedPosture: DevicePosture = .folded
    #endif
    /// Windows' scale is being chosen by the percent rather than from the
    /// list, which a scale on the list would otherwise be shown as.
    @State private var choosesOwnWindowsScale = false

    private var isHighPerformance: Bool {
        settings.quality == .highPerformance
    }

    var body: some View {
        pictureSection
        if remoteProtocol == .rdp {
            windowsLookSection
        }
        #if os(iOS)
        if PictureInPicture.isSupported {
            pictureInPictureSection
        }
        #endif
        if kind.isApple {
            soundSection
        }
        controlSection
        #if os(iOS)
        // Only a phone whose hinge says how it is held has a use for the
        // answers, though they are kept with the computer on every device.
        if DeviceHinge.shared.isReported {
            foldingSection
        }
        #endif
        keyboardSection
        privacySection
        reliabilitySection
    }

    @ViewBuilder
    private var pictureSection: some View {
        if remoteProtocol == .rdp {
            remoteDesktopPictureSection
        } else {
            vncPictureSection
        }
    }

    /// Remote Desktop sends the picture without loss and the pointer as its
    /// shape, so of the picture's settings only the size and the scaling
    /// are anyone's to choose.
    private var remoteDesktopPictureSection: some View {
        Section {
            Picker("Desktop Size", selection: $settings.resolution) {
                ForEach(ResolutionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if settings.resolution == .matchWindow {
                Toggle(isOn: $settings.moreSpace) {
                    Text("More Space on Small Screens")
                    Text("A wider desktop on a phone. What is on it is smaller.")
                }
            }
            Picker("Scaling", selection: $settings.scaling) {
                ForEach(ScalingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Picker("Windows Scale", selection: windowsScaleChoice) {
                ForEach(ConnectionSettings.windowsScales, id: \.self) { percent in
                    Text(Double(percent) / 100, format: .percent).tag(percent)
                }
                Text("Custom").tag(0)
            }
            if windowsScaleChoice.wrappedValue == 0 {
                Stepper(value: $settings.windowsScale, in: ConnectionSettings.windowsScaleRange, step: 5) {
                    Text(Double(settings.windowsScale) / 100, format: .percent)
                }
            }
            if settings.resolution == .matchWindow {
                Toggle(isOn: $settings.windowsFullResolution) {
                    Text("Full Resolution")
                    Text("Windows gets every pixel of this screen and draws everything larger to match, so text is sharp. It takes more to send.")
                }
            }
        } header: {
            Text("Picture")
        } footer: {
            Text("Remote Desktop sends the picture without losing any of its detail. Fit This Display has Windows make its desktop the size of the window. Windows Scale is how large Windows draws text and apps, as in its own Display settings.")
        }
    }

    /// The scale on the list that Windows is to draw at, or 0 for one of
    /// the person's own choosing.
    private var windowsScaleChoice: Binding<Int> {
        Binding {
            choosesOwnWindowsScale || !ConnectionSettings.windowsScales.contains(settings.windowsScale)
                ? 0 : settings.windowsScale
        } set: { choice in
            choosesOwnWindowsScale = choice == 0
            if choice != 0 {
                settings.windowsScale = choice
            }
        }
    }

    /// What of Windows' look a Remote Desktop session keeps. Microsoft's
    /// own client calls these its experience settings.
    private var windowsLookSection: some View {
        Section {
            Toggle("Desktop Wallpaper", isOn: $settings.windowsLook.wallpaper)
            Toggle("Window Contents While Dragging", isOn: $settings.windowsLook.windowContentsWhileDragging)
            Toggle("Animations", isOn: $settings.windowsLook.animations)
            Toggle("Visual Styles", isOn: $settings.windowsLook.visualStyles)
            Toggle("Font Smoothing", isOn: $settings.windowsLook.fontSmoothing)
        } header: {
            Text("Windows Look")
        } footer: {
            Text("Each one turned off is less for Windows to draw and send, which helps on a slow connection. A change reconnects the session.")
        }
    }

    private var vncPictureSection: some View {
        Section {
            Picker("Mode", selection: $settings.quality) {
                ForEach(QualityMode.allCases) { mode in
                    if mode != .highPerformance || kind.isApple {
                        Text(mode.title).tag(mode)
                    }
                }
            }

            if kind.isApple {
                Picker("Desktop Size", selection: $settings.resolution) {
                    ForEach(ResolutionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .disabled(!isHighPerformance)

                Picker(selection: $settings.maximumBitrate) {
                    ForEach(VideoBitrateLimit.allCases) { limit in
                        Text(limit.title).tag(limit)
                    }
                } label: {
                    Text("Maximum Bitrate")
                    Text("Lower it on a slow connection if the picture smears. The Mac otherwise sends at least 20 Mbit/s.")
                }
                .disabled(!isHighPerformance)

                if isHighPerformance, settings.resolution == .matchWindow {
                    Toggle(isOn: $settings.moreSpace) {
                        Text("More Space on Small Screens")
                        Text("A desktop wide enough for every Mac window, even on a phone. Text is smaller and the picture takes more to send.")
                    }
                }

                if isHighPerformance, settings.resolution == .matchWindow, settings.displays == .single {
                    Toggle(isOn: $settings.prefersHDR) {
                        Text("HDR")
                        Text("Request 10-bit HDR video from the Mac. Changing this reconnects the session.")
                    }
                }

                Picker("Displays", selection: $settings.displays) {
                    ForEach(DisplayLayout.allCases) { layout in
                        if layout != .twoVirtual || isHighPerformance {
                            Text(layout.title).tag(layout)
                        }
                    }
                }
            } else {
                Picker("Desktop Size", selection: $settings.resolution) {
                    ForEach(ResolutionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                if settings.resolution == .matchWindow {
                    Toggle(isOn: $settings.moreSpace) {
                        Text("More Space on Small Screens")
                        Text("A wider desktop on a phone. What is on it is smaller.")
                    }
                }
            }

            Picker("Scaling", selection: $settings.scaling) {
                ForEach(ScalingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            if !isHighPerformance {
                Picker("Colours", selection: $settings.colorDepth) {
                    ForEach(ColorDepth.allCases) { depth in
                        Text(depth.title).tag(depth)
                    }
                }
            }

            Picker("Frame Rate", selection: $settings.frameRate) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
        } header: {
            Text("Picture")
        } footer: {
            if kind.isApple {
                Text(settings.quality.summary)
            } else {
                Text("\(settings.quality.summary) Fit This Display works with a server that has a desktop of its own to resize, such as TigerVNC. A server that shares a real screen keeps that screen's size.")
            }
        }
        .onChange(of: settings.quality) { _, quality in
            // Keep dependent options valid for the chosen mode.
            if kind.isApple, quality != .highPerformance {
                settings.resolution = .remote
                if settings.displays == .twoVirtual {
                    settings.displays = .single
                }
            }
        }
        .onChange(of: settings.displays) { _, layout in
            switch layout {
            case .twoVirtual: settings.resolution = .matchWindow
            case .allCombined: settings.resolution = .remote
            case .single: break
            }
        }
    }

    #if os(iOS)
    private var pictureInPictureSection: some View {
        Section {
            Picker("Picture in Picture", selection: $settings.pictureInPicture) {
                ForEach(PictureInPictureMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if settings.pictureInPicture != .off {
                Picker("Frame Rate", selection: $settings.pictureInPictureFrameRate) {
                    ForEach(PictureInPictureFrameRate.allCases) { rate in
                        Text(rate.title).tag(rate)
                    }
                }
            }
        } header: {
            Text("Picture in Picture")
        } footer: {
            // Every choice at once: the difference between them is the point.
            Text("Keep the screen in view while you use other apps. On Demand adds a button to a session's controls. Automatically does it whenever you leave the app during a session: more convenient, but it uses more battery.")
        }
    }
    #endif

    private var soundSection: some View {
        Section {
            Toggle("Play Sound from the Remote Mac", isOn: $settings.remoteAudio)
            Toggle("Keep Video in Sync with Sound", isOn: $settings.syncVideoToAudio)
                .disabled(!settings.remoteAudio)
        } header: {
            Text("Sound")
        } footer: {
            Text("Sound needs High Performance mode with the desktop sized to fit. The Mac's own speakers are then silent until the session ends, even with its sound off here: to keep the sound on the Mac, choose Remote Display. Syncing adds a little delay and is best for watching video.")
        }
        .disabled(!isHighPerformance || settings.resolution != .matchWindow)
    }

    private var controlSection: some View {
        Section {
            Toggle("Observe Only", isOn: $settings.observeOnly)

            Picker("Pointer", selection: $settings.cursor) {
                ForEach(CursorMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            #if os(iOS)
            Picker("Touch Controls", selection: $settings.touchInput) {
                ForEach(TouchInputMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if kind.isApple && remoteProtocol == .vnc {
                Toggle(isOn: $settings.usesNativeTouch) {
                    Text("Use native touch when available")
                    Text("Requires macOS 27.3 or later and a single display.")
                }
            }
            Picker("Three-Finger Swipes", selection: $settings.threeFingerSwipes) {
                ForEach(ThreeFingerSwipeAction.allCases) { action in
                    Text(action.title).tag(action)
                }
            }
            LabeledContent("Pointer Speed") {
                Slider(value: $settings.pointerSpeed, in: 0.5...2.5, step: 0.1)
            }
            #endif

            Toggle("Natural Scrolling", isOn: $settings.naturalScrolling)
            LabeledContent("Scroll Speed") {
                Slider(value: $settings.scrollSpeed, in: 0.25...3, step: 0.25)
            }

        } header: {
            Text("Control")
        }
    }

    #if os(iOS)
    /// What to change for each way a folding phone is held.
    ///
    /// Every choice here has a "leave as set" answer, because a posture that
    /// said something about everything would undo whatever the person above
    /// had chosen the moment the device changed hands.
    private var foldingSection: some View {
        Section {
            Picker("When the Phone Is", selection: $editedPosture) {
                ForEach(DevicePosture.allCases) { posture in
                    Text(posture.title).tag(posture)
                }
            }
            .pickerStyle(.segmented)

            Picker("Touch Controls", selection: postureTouchInput) {
                Text("Leave as Set").tag(TouchInputMode?.none)
                ForEach(TouchInputMode.allCases) { mode in
                    Text(mode.title).tag(TouchInputMode?.some(mode))
                }
            }

            Picker("Desktop Size", selection: postureMoreSpace) {
                Text("Leave as Set").tag(Bool?.none)
                Text("Fit This Display").tag(Bool?.some(false))
                Text("More Space").tag(Bool?.some(true))
            }

            Picker("Trackpad Deck", selection: postureDeck) {
                Text("Leave as Set").tag(Bool?.none)
                Text("Out").tag(Bool?.some(true))
                Text("Put Away").tag(Bool?.some(false))
            }

            // Not the answers above for every posture: a set of answers for
            // each of them that suits most people.
            Button("Use the Suggested Answers") {
                settings.postures = .foldableDefaults
            }
        } header: {
            Text("Folding")
        } footer: {
            Text("What changes when the phone is held this way; anything left as set stays as it is above. The suggested answers are Touch and a desktop that fits the screen folded, the deck out half open, and Trackpad with more space open.")
        }
    }

    private var postureTouchInput: Binding<TouchInputMode?> {
        postureChoice({ $0.touchInput }, set: { $0.touchInput = $1 })
    }

    private var postureMoreSpace: Binding<Bool?> {
        postureChoice({ $0.moreSpace }, set: { $0.moreSpace = $1 })
    }

    private var postureDeck: Binding<Bool?> {
        postureChoice({ $0.showsDeck }, set: { $0.showsDeck = $1 })
    }

    /// One choice of one posture's, read and written through the binding the
    /// form edits.
    private func postureChoice<Value>(
        _ get: @escaping (PosturePresets.Preset) -> Value?,
        set: @escaping (inout PosturePresets.Preset, Value?) -> Void
    ) -> Binding<Value?> {
        Binding {
            get(settings.postures[self.editedPosture])
        } set: { value in
            var preset = settings.postures[self.editedPosture]
            set(&preset, value)
            settings.postures[self.editedPosture] = preset
        }
    }
    #endif

    private var keyboardSection: some View {
        Section {
            Picker("Typing", selection: keyboardInput) {
                ForEach(KeyboardInputMode.choices(for: kind, over: remoteProtocol)) { mode in
                    Text(mode.title(for: kind, over: remoteProtocol)).tag(mode)
                }
            }

            Toggle("Send System Shortcuts", isOn: $settings.captureSystemShortcuts)
            #if os(macOS)
            if settings.captureSystemShortcuts {
                Toggle("Include ⌘Tab and ⌘Space", isOn: $settings.captureSystemHotKeys)
            }
            #endif

            if !kind.isApple {
                Toggle("Use ⌘ as Control", isOn: $settings.swapCommandAndControl)
            }
        } header: {
            Text("Keyboard")
        } footer: {
            Text(RemoteSession.sentences(
                keyboardInput.wrappedValue.explanation(for: kind, over: remoteProtocol), shortcutsFooter))
        }
    }

    /// The typing mode, shown as one of the choices this kind of computer
    /// has: a setting carried over from another kind falls back to Automatic.
    private var keyboardInput: Binding<KeyboardInputMode> {
        Binding {
            KeyboardInputMode.choices(for: kind, over: remoteProtocol).contains(settings.keyboardInput)
                ? settings.keyboardInput
                : .automatic
        } set: {
            settings.keyboardInput = $0
        }
    }

    private var shortcutsFooter: String {
        let footer = kind.isApple
            ? String(localized: "With system shortcuts on, combinations such as ⌘Q and ⌘W act on the remote Mac while the pointer is over its screen.")
            : String(localized: "With ⌘ as Control, familiar shortcuts such as ⌘C and ⌘V work as Ctrl+C and Ctrl+V on the remote computer.")
        #if os(macOS)
        if settings.captureSystemShortcuts, settings.captureSystemHotKeys {
            return RemoteSession.sentences(footer, String(localized: "⌘Tab, ⌘Space, Mission Control and the other shortcuts this Mac keeps for itself go to the remote computer too while the pointer is over its screen; move the pointer off it to use them here."))
        }
        #endif
        return footer
    }

    private var privacySection: some View {
        Section {
            Toggle("Share Clipboard", isOn: $settings.sharedClipboard)
            if kind.isApple {
                Toggle("Turn On Curtain Mode When Connecting", isOn: $settings.curtainOnConnect)
                if settings.curtainOnConnect {
                    TextField("Message on the Locked Screen", text: $settings.curtainMessage, prompt: Text("Optional"))
                }
                Toggle("Lock the Mac When Disconnecting", isOn: $settings.lockOnDisconnect)
                Toggle("Offer to Type the Password at the Login Window", isOn: $settings.offerPasswordAtLoginWindow)
            }
        } header: {
            Text("Clipboard & Privacy")
        } footer: {
            if kind.isApple {
                Text("Curtain Mode hides the remote Mac's own display behind a lock screen while you work.")
            }
        }
    }

    private var reliabilitySection: some View {
        Section("Reliability") {
            Toggle("Reconnect Automatically", isOn: $settings.reconnectAutomatically)
            if kind.isApple {
                Toggle("Fall Back to Standard If Needed", isOn: $settings.fallBackToStandard)
                    .disabled(!isHighPerformance)
            }
        }
    }
}

/// Chooses which SSH key a computer signs in with.
struct SSHKeyPicker: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: UUID?

    var body: some View {
        if let keys = try? model.sshKeys.keys() {
            if keys.isEmpty {
                LabeledContent("Key") {
                    Text("No keys yet — add one in Settings › SSH Keys")
                        .foregroundStyle(.secondary)
                }
            } else {
                Picker("Key", selection: $selection) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(keys) { key in
                        Text(key.name).tag(UUID?.some(key.id))
                    }
                }
            }
        } else {
            // Not the same as having none: Settings › SSH Keys says why.
            LabeledContent("Key") {
                Text("Your keys could not be read from the keychain")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
