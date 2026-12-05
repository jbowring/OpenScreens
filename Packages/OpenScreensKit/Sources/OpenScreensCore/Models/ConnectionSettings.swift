import CoreGraphics
import Foundation

/// Everything that can be tuned for one computer's connections.
///
/// A new computer starts from the app-wide defaults and keeps its own copy, so
/// changing how one computer behaves never affects another.
public struct ConnectionSettings: Codable, Hashable, Sendable {

    // MARK: Picture

    public var quality: QualityMode
    public var resolution: ResolutionMode
    /// On a screen smaller than a Mac's, ask for a desktop with room for any
    /// Mac window rather than one sized for the screen. See
    /// ``minimumDesktopSize``.
    public var moreSpace: Bool

    // Missing in existing libraries. A saved preference survives switching modes.
    // As with `nativeTouch` below, the key stays absent until somebody has
    // chosen, and turning HDR off again is a choice: versions before 1.8.0 do
    // not know of it, and leave it out of whatever they save.
    private var hdr: Bool?
    public var prefersHDR: Bool {
        get { hdr ?? false }
        set { if newValue != prefersHDR { hdr = newValue } }
    }

    public var requestsHDR: Bool {
        prefersHDR && quality == .highPerformance && resolution == .matchWindow && displays == .single
    }
    public var displays: DisplayLayout
    /// Which of a Mac's displays One Display shows in Standard and Full
    /// Quality: the Mac's own identifier for it. Nil, or a display the Mac
    /// no longer has, shows the first one it lists.
    public var preferredDisplayID: UInt32?
    public var scaling: ScalingMode
    public var colorDepth: ColorDepth
    /// Frames per second requested from the remote computer.
    public var frameRate: Int
    /// Brightness multiplier applied to the picture on HDR-capable screens.
    public var brightnessBoost: Double
    /// The most a Mac may send in High Performance mode.
    public var maximumBitrate: VideoBitrateLimit

    // MARK: Remote Desktop

    /// How much of Windows' look a Remote Desktop session keeps.
    public var windowsLook: WindowsLook
    /// How large Windows draws text, apps and the rest, in percent, as its
    /// own Scale setting has it: 100 to 500.
    public var windowsScale: Int
    /// Give Windows a desktop with every pixel of this screen, and have it
    /// draw that much larger, so what is on it is sharp and the same size.
    public var windowsFullResolution: Bool

    // MARK: Sound

    public var remoteAudio: Bool
    /// Hold video back so it stays in step with remote sound.
    public var syncVideoToAudio: Bool

    // MARK: Picture in Picture

    /// Whether a session on iPhone and iPad can go into Picture in Picture,
    /// and whether it does so by itself when the app is left.
    public var pictureInPicture: PictureInPictureMode
    /// How often the Picture in Picture window is drawn.
    public var pictureInPictureFrameRate: PictureInPictureFrameRate

    // MARK: Control

    /// Watch without sending any keyboard, pointer or clipboard input.
    public var observeOnly: Bool
    public var cursor: CursorMode
    /// How touches are interpreted on iPhone and iPad.
    public var touchInput: TouchInputMode

    // Leave the key absent when an older computer is decoded and saved again:
    // versions before 1.7.0 do not know of it, and what they do not say is
    // not to be taken for an answer.
    private var nativeTouch: Bool?

    public var usesNativeTouch: Bool {
        get { nativeTouch ?? true }
        set { nativeTouch = newValue }
    }

    /// Takes over what these settings do not say and `other` do.
    /// - Returns: Whether there was anything to take over.
    mutating func fillGaps(from other: ConnectionSettings) -> Bool {
        let before = (nativeTouch, hdr)
        nativeTouch = nativeTouch ?? other.nativeTouch
        hdr = hdr ?? other.hdr
        return (nativeTouch, hdr) != before
    }

    /// Says outright what `previous` said and these settings leave to the
    /// default. Settings put back to their defaults are a choice, and would
    /// otherwise read as one that was never made.
    mutating func answerWhat(_ previous: ConnectionSettings) {
        if nativeTouch == nil, previous.nativeTouch != nil { nativeTouch = usesNativeTouch }
        if hdr == nil, previous.hdr != nil { hdr = prefersHDR }
    }
    public var naturalScrolling: Bool
    public var scrollSpeed: Double
    /// Tracking speed of the virtual pointer in trackpad mode.
    public var pointerSpeed: Double
    public var keyboardInput: KeyboardInputMode
    /// Send the shortcuts OpenScreens' own menus would take (⌘Q, ⌘W, ⌘H…) to
    /// the remote computer while the pointer is over its screen.
    public var captureSystemShortcuts: Bool
    /// Send the ones the Mac keeps for itself as well (⌘Tab, ⌘Space, Mission
    /// Control, screenshots…), on the same terms. Only a Mac can hand these
    /// over: on an iPad, iPadOS keeps them.
    public var captureSystemHotKeys: Bool
    /// What three fingers swiped over the screen do.
    public var threeFingerSwipes: ThreeFingerSwipeAction
    /// Swap ⌘ and ⌃ for computers that are not Macs.
    public var swapCommandAndControl: Bool

    // MARK: Clipboard and privacy

    public var sharedClipboard: Bool
    public var curtainOnConnect: Bool
    public var curtainMessage: String
    public var lockOnDisconnect: Bool
    /// Offer to type the saved password when the remote Mac shows its login window.
    public var offerPasswordAtLoginWindow: Bool

    // MARK: Reliability

    public var reconnectAutomatically: Bool
    /// Fall back to Standard when High Performance cannot be established.
    public var fallBackToStandard: Bool

    // MARK: Folding

    /// What to change about these settings for each way a folding phone is
    /// held. Empty on a phone that does not fold, and on one whose hinge the
    /// system does not report.
    public var postures: PosturePresets

    public init(
        quality: QualityMode = .highPerformance,
        resolution: ResolutionMode = .matchWindow,
        moreSpace: Bool = false,
        displays: DisplayLayout = .single,
        preferredDisplayID: UInt32? = nil,
        scaling: ScalingMode = .fit,
        colorDepth: ColorDepth = .full,
        frameRate: Int = 60,
        brightnessBoost: Double = 1.0,
        windowsLook: WindowsLook = WindowsLook(),
        windowsScale: Int = 100,
        windowsFullResolution: Bool = false,
        maximumBitrate: VideoBitrateLimit = .unlimited,
        remoteAudio: Bool = true,
        syncVideoToAudio: Bool = false,
        pictureInPicture: PictureInPictureMode = .onDemand,
        pictureInPictureFrameRate: PictureInPictureFrameRate = .fifteen,
        observeOnly: Bool = false,
        cursor: CursorMode = .local,
        touchInput: TouchInputMode = .trackpad,
        naturalScrolling: Bool = true,
        scrollSpeed: Double = 1.0,
        pointerSpeed: Double = 1.0,
        keyboardInput: KeyboardInputMode = .automatic,
        captureSystemShortcuts: Bool = true,
        captureSystemHotKeys: Bool = false,
        threeFingerSwipes: ThreeFingerSwipeAction = .panPicture,
        swapCommandAndControl: Bool = true,
        sharedClipboard: Bool = true,
        curtainOnConnect: Bool = false,
        curtainMessage: String = "",
        lockOnDisconnect: Bool = false,
        offerPasswordAtLoginWindow: Bool = true,
        reconnectAutomatically: Bool = true,
        fallBackToStandard: Bool = true,
        postures: PosturePresets = PosturePresets()
    ) {
        self.quality = quality
        self.resolution = resolution
        self.moreSpace = moreSpace
        self.displays = displays
        self.preferredDisplayID = preferredDisplayID
        self.scaling = scaling
        self.colorDepth = colorDepth
        self.frameRate = frameRate
        self.brightnessBoost = brightnessBoost
        self.windowsLook = windowsLook
        self.windowsScale = Self.usableWindowsScale(windowsScale)
        self.windowsFullResolution = windowsFullResolution
        self.maximumBitrate = maximumBitrate
        self.remoteAudio = remoteAudio
        self.syncVideoToAudio = syncVideoToAudio
        self.pictureInPicture = pictureInPicture
        self.pictureInPictureFrameRate = pictureInPictureFrameRate
        self.observeOnly = observeOnly
        self.cursor = cursor
        self.touchInput = touchInput
        self.naturalScrolling = naturalScrolling
        self.scrollSpeed = scrollSpeed
        self.pointerSpeed = pointerSpeed
        self.keyboardInput = keyboardInput
        self.captureSystemShortcuts = captureSystemShortcuts
        self.captureSystemHotKeys = captureSystemHotKeys
        self.threeFingerSwipes = threeFingerSwipes
        self.swapCommandAndControl = swapCommandAndControl
        self.sharedClipboard = sharedClipboard
        self.curtainOnConnect = curtainOnConnect
        self.curtainMessage = curtainMessage
        self.lockOnDisconnect = lockOnDisconnect
        self.offerPasswordAtLoginWindow = offerPasswordAtLoginWindow
        self.reconnectAutomatically = reconnectAutomatically
        self.fallBackToStandard = fallBackToStandard
        self.postures = postures
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ConnectionSettings()
        quality = try c.decodeIfPresent(QualityMode.self, forKey: .quality) ?? d.quality
        resolution = try c.decodeIfPresent(ResolutionMode.self, forKey: .resolution) ?? d.resolution
        hdr = try c.decodeIfPresent(Bool.self, forKey: .hdr)
        moreSpace = try c.decodeIfPresent(Bool.self, forKey: .moreSpace) ?? d.moreSpace
        displays = try c.decodeIfPresent(DisplayLayout.self, forKey: .displays) ?? d.displays
        preferredDisplayID = try c.decodeIfPresent(UInt32.self, forKey: .preferredDisplayID)
        scaling = try c.decodeIfPresent(ScalingMode.self, forKey: .scaling) ?? d.scaling
        colorDepth = try c.decodeIfPresent(ColorDepth.self, forKey: .colorDepth) ?? d.colorDepth
        // Numbers are kept within what the interface can set. A record that
        // came from elsewhere can say anything, and a value that is not a
        // number at all cannot even be saved again.
        func number(_ key: CodingKeys, in range: ClosedRange<Double>, default fallback: Double) throws -> Double {
            guard let value = try c.decodeIfPresent(Double.self, forKey: key), value.isFinite else {
                return fallback
            }
            return min(max(value, range.lowerBound), range.upperBound)
        }
        frameRate = min(max(try c.decodeIfPresent(Int.self, forKey: .frameRate) ?? d.frameRate, 1), 240)
        brightnessBoost = try number(.brightnessBoost, in: 0.25...4, default: d.brightnessBoost)
        windowsLook = try c.decodeIfPresent(WindowsLook.self, forKey: .windowsLook) ?? d.windowsLook
        windowsScale = Self.usableWindowsScale(
            try c.decodeIfPresent(Int.self, forKey: .windowsScale) ?? d.windowsScale)
        windowsFullResolution = try c.decodeIfPresent(Bool.self, forKey: .windowsFullResolution)
            ?? d.windowsFullResolution
        maximumBitrate = try c.decodeIfPresent(VideoBitrateLimit.self, forKey: .maximumBitrate) ?? d.maximumBitrate
        remoteAudio = try c.decodeIfPresent(Bool.self, forKey: .remoteAudio) ?? d.remoteAudio
        syncVideoToAudio = try c.decodeIfPresent(Bool.self, forKey: .syncVideoToAudio) ?? d.syncVideoToAudio
        pictureInPicture = try c.decodeIfPresent(PictureInPictureMode.self, forKey: .pictureInPicture)
            ?? d.pictureInPicture
        pictureInPictureFrameRate = try c.decodeIfPresent(
            PictureInPictureFrameRate.self, forKey: .pictureInPictureFrameRate) ?? d.pictureInPictureFrameRate
        observeOnly = try c.decodeIfPresent(Bool.self, forKey: .observeOnly) ?? d.observeOnly
        cursor = try c.decodeIfPresent(CursorMode.self, forKey: .cursor) ?? d.cursor
        nativeTouch = try c.decodeIfPresent(Bool.self, forKey: .nativeTouch)
        touchInput = try c.decodeIfPresent(TouchInputMode.self, forKey: .touchInput) ?? d.touchInput
        naturalScrolling = try c.decodeIfPresent(Bool.self, forKey: .naturalScrolling) ?? d.naturalScrolling
        scrollSpeed = try number(.scrollSpeed, in: 0.1...10, default: d.scrollSpeed)
        pointerSpeed = try number(.pointerSpeed, in: 0.1...10, default: d.pointerSpeed)
        keyboardInput = try c.decodeIfPresent(KeyboardInputMode.self, forKey: .keyboardInput) ?? d.keyboardInput
        captureSystemShortcuts = try c.decodeIfPresent(Bool.self, forKey: .captureSystemShortcuts) ?? d.captureSystemShortcuts
        captureSystemHotKeys = try c.decodeIfPresent(Bool.self, forKey: .captureSystemHotKeys) ?? d.captureSystemHotKeys
        threeFingerSwipes = try c.decodeIfPresent(ThreeFingerSwipeAction.self, forKey: .threeFingerSwipes) ?? d.threeFingerSwipes
        swapCommandAndControl = try c.decodeIfPresent(Bool.self, forKey: .swapCommandAndControl) ?? d.swapCommandAndControl
        sharedClipboard = try c.decodeIfPresent(Bool.self, forKey: .sharedClipboard) ?? d.sharedClipboard
        curtainOnConnect = try c.decodeIfPresent(Bool.self, forKey: .curtainOnConnect) ?? d.curtainOnConnect
        curtainMessage = try c.decodeIfPresent(String.self, forKey: .curtainMessage) ?? d.curtainMessage
        lockOnDisconnect = try c.decodeIfPresent(Bool.self, forKey: .lockOnDisconnect) ?? d.lockOnDisconnect
        offerPasswordAtLoginWindow = try c.decodeIfPresent(Bool.self, forKey: .offerPasswordAtLoginWindow) ?? d.offerPasswordAtLoginWindow
        reconnectAutomatically = try c.decodeIfPresent(Bool.self, forKey: .reconnectAutomatically) ?? d.reconnectAutomatically
        fallBackToStandard = try c.decodeIfPresent(Bool.self, forKey: .fallBackToStandard) ?? d.fallBackToStandard
        postures = try c.decodeIfPresent(PosturePresets.self, forKey: .postures) ?? d.postures
    }

    /// The smallest desktop, in points, to ask a Mac for when the desktop
    /// follows this display. A smaller view gets a desktop of its own shape
    /// scaled up to this.
    ///
    /// A phone is some 400 points wide. A desktop of that width is no use,
    /// and one of 1024, wide enough for every Mac window, is shown at well
    /// under half size and is eight megapixels to send for a phone held
    /// upright. The middle way is the default: 720 points, the width of the
    /// widest window that cannot be made narrower, System Settings.
    public var minimumDesktopSize: CGSize {
        moreSpace ? CGSize(width: 1024, height: 600) : CGSize(width: 720, height: 600)
    }

    /// The scales Windows offers in its own settings, the ones most chosen.
    public static let windowsScales = [100, 125, 150, 175, 200]
    /// The scales Remote Desktop can ask Windows for.
    public static let windowsScaleRange = 100...500

    static func usableWindowsScale(_ percent: Int) -> Int {
        min(max(percent, windowsScaleRange.lowerBound), windowsScaleRange.upperBound)
    }

    /// How many of a desktop's pixels go to each of this screen's points,
    /// for a screen with `displayScale` pixels to the point.
    ///
    /// One, unless the desktop is to have every pixel of the screen. Then as
    /// many as the screen has, but no more than Windows can draw large
    /// enough for: a desktop with three times the pixels has to be drawn at
    /// three times the scale to look the same size, and Windows goes up to
    /// 500%, so 200% on a screen with three pixels to the point gives a
    /// desktop with two and a half.
    public func windowsPixelsPerPoint(displayScale: CGFloat) -> CGFloat {
        guard windowsFullResolution, displayScale.isFinite, displayScale > 1 else { return 1 }
        let room = CGFloat(Self.windowsScaleRange.upperBound) / CGFloat(windowsScale)
        return max(1, min(displayScale, room))
    }

    /// The scale to ask Windows for on a screen with `displayScale` pixels
    /// to the point: the one chosen, and as much again as the desktop has
    /// more pixels than the screen has points.
    public func windowsScalePercent(displayScale: CGFloat) -> Int {
        let scaled = (CGFloat(windowsScale) * windowsPixelsPerPoint(displayScale: displayScale)).rounded()
        return Self.usableWindowsScale(Int(scaled))
    }

    /// The desktop, in pixels, to ask Windows for so it fits a view of this
    /// many points; `nil` for a view with no size. See
    /// ``StandardDesktop/size(fitting:minimum:)``.
    public func windowsDesktopSize(fitting room: CGSize, displayScale: CGFloat) -> CGSize? {
        let perPoint = windowsPixelsPerPoint(displayScale: displayScale)
        let minimum = minimumDesktopSize
        return StandardDesktop.size(
            fitting: CGSize(width: room.width * perPoint, height: room.height * perPoint),
            minimum: CGSize(width: minimum.width * perPoint, height: minimum.height * perPoint))
    }

    /// These settings with what a folding phone wants for the way it is being
    /// held laid over the top.
    ///
    /// The result is what a session works to while the device is held that
    /// way, and is never what gets saved: folding a phone is not an edit to
    /// how the computer connects, and unfolding it would otherwise leave
    /// behind whatever the folded posture had asked for.
    public func overlaid(for posture: DevicePosture) -> ConnectionSettings {
        var copy = self
        postures[posture].apply(to: &copy)
        return copy
    }

    /// What to keep when the settings in force while the device is held as
    /// `posture` have been changed to `edited`, these being the computer's
    /// own.
    ///
    /// A setting in force is either the computer's own or a posture's
    /// answer, and a change is kept where the setting came from. Touch mode
    /// switched while the phone is folded, when folded has an answer for it,
    /// is the folded phone's touch mode from then on; kept as the computer's
    /// own, the answer would go on overruling it. Anything the posture has
    /// no answer for is the computer's own.
    public func keeping(_ edited: ConnectionSettings, madeWhileHeld posture: DevicePosture?) -> ConnectionSettings {
        guard let posture else { return edited }
        var kept = edited
        var answers = edited.postures[posture]
        if answers.touchInput != nil {
            answers.touchInput = edited.touchInput
            kept.touchInput = touchInput
        }
        if answers.moreSpace != nil {
            answers.moreSpace = edited.moreSpace
            kept.moreSpace = moreSpace
        }
        kept.postures[posture] = answers
        return kept
    }

    /// These settings with whatever `old` and `new` say differently as `new`
    /// says it, and everything else left as it is.
    ///
    /// While a session is open its computer's settings are changed in two
    /// places, the session and the library. A change made in the one is
    /// carried over to the other with this, so that it does not put back
    /// what was changed there in the meantime.
    public func changed(from old: ConnectionSettings, to new: ConnectionSettings) -> ConnectionSettings {
        guard old != new else { return self }
        guard self != old else { return new }
        // Compared the way they are saved, which takes in every setting there
        // is without a list of them to keep up.
        guard let current = try? fields(), let before = try? old.fields(), let after = try? new.fields(),
              let data = try? JSONSerialization.data(
                withJSONObject: Self.carryingOver(from: before, to: after, into: current)),
              let changed = try? JSONDecoder().decode(ConnectionSettings.self, from: data)
        else { return new }
        return changed
    }

    private func fields() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] ?? [:]
    }

    private static func carryingOver(
        from old: [String: Any], to new: [String: Any], into current: [String: Any]
    ) -> [String: Any] {
        var result = current
        for key in Set(old.keys).union(new.keys) {
            let (before, after) = (old[key], new[key])
            if let before = before as? NSObject, let after = after as? NSObject, before == after { continue }
            if let before = before as? [String: Any], let after = after as? [String: Any],
               let present = current[key] as? [String: Any] {
                result[key] = carryingOver(from: before, to: after, into: present)
            } else {
                result[key] = after
            }
        }
        return result
    }

    /// Sensible starting settings for a kind of computer. Only Macs can use
    /// High Performance, so everything else starts in Standard. The desktop
    /// is asked to fit either way: a VNC server that can resize its desktop
    /// does, and one that shares a real screen leaves it as it is.
    public static func defaults(for kind: ComputerKind) -> ConnectionSettings {
        var settings = ConnectionSettings()
        if !kind.isApple {
            settings.quality = .standard
            settings.remoteAudio = false
        }
        return settings
    }
}

// MARK: - Option types

/// How the picture travels from the remote computer.
public enum QualityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Apple's low-latency HEVC stream over UDP. Macs with Apple silicon only.
    case highPerformance
    /// Adaptive compressed updates over TCP. Works everywhere, including
    /// through SSH tunnels and on slow or lossy links.
    case standard
    /// Lossless updates. Best on a fast local network.
    case fullQuality

    public var id: Self { self }

    public var title: String {
        switch self {
        case .highPerformance: String(localized: "High Performance")
        case .standard: String(localized: "Standard")
        case .fullQuality: String(localized: "Full Quality")
        }
    }

    public var summary: String {
        switch self {
        case .highPerformance:
            String(localized: "Low-latency video with sound, HDR and a desktop that resizes to fit. Needs a Mac with Apple silicon and a fast connection.")
        case .standard:
            String(localized: "Reliable adaptive picture over any connection, including SSH tunnels and VPNs.")
        case .fullQuality:
            String(localized: "Pixel-perfect lossless picture. Uses more bandwidth.")
        }
    }

    public var symbolName: String {
        switch self {
        case .highPerformance: "bolt.fill"
        case .standard: "dial.medium"
        case .fullQuality: "sparkles"
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = QualityMode(rawValue: raw) ?? .standard
    }
}

/// How much of Windows' look a Remote Desktop session keeps. Everything is
/// kept to begin with, as at the computer; each part left out is less for
/// Windows to draw and send.
public struct WindowsLook: Codable, Hashable, Sendable {
    /// The picture behind the desktop's icons, or a plain colour.
    public var wallpaper: Bool
    /// What is in a window, or only its outline, while it is moved or resized.
    public var windowContentsWhileDragging: Bool
    /// Windows, menus and tooltips moving and fading as they open and close.
    public var animations: Bool
    /// Windows, buttons and the taskbar drawn in Windows' theme, or plainly.
    public var visualStyles: Bool
    /// Smoothed text, with ClearType.
    public var fontSmoothing: Bool

    public init(
        wallpaper: Bool = true,
        windowContentsWhileDragging: Bool = true,
        animations: Bool = true,
        visualStyles: Bool = true,
        fontSmoothing: Bool = true
    ) {
        self.wallpaper = wallpaper
        self.windowContentsWhileDragging = windowContentsWhileDragging
        self.animations = animations
        self.visualStyles = visualStyles
        self.fontSmoothing = fontSmoothing
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WindowsLook()
        wallpaper = try c.decodeIfPresent(Bool.self, forKey: .wallpaper) ?? d.wallpaper
        windowContentsWhileDragging = try c.decodeIfPresent(Bool.self, forKey: .windowContentsWhileDragging)
            ?? d.windowContentsWhileDragging
        animations = try c.decodeIfPresent(Bool.self, forKey: .animations) ?? d.animations
        visualStyles = try c.decodeIfPresent(Bool.self, forKey: .visualStyles) ?? d.visualStyles
        fontSmoothing = try c.decodeIfPresent(Bool.self, forKey: .fontSmoothing) ?? d.fontSmoothing
    }
}

/// The most a Mac may send in High Performance mode.
///
/// A Mac sends its High Performance stream at 20 Mbit/s or more, and sends
/// each frame as one burst. On a slower connection the bursts lose packets,
/// and the picture smears until the next keyframe. A limit below the
/// connection's speed keeps the picture sharp.
public enum VideoBitrateLimit: Int, Codable, CaseIterable, Identifiable, Sendable {
    case unlimited = 0
    case fifty = 50
    case thirty = 30
    case twenty = 20
    case fifteen = 15
    case ten = 10
    case five = 5

    public var id: Self { self }

    /// The limit in bits per second, or nil for no limit.
    public var bitsPerSecond: UInt64? {
        self == .unlimited ? nil : UInt64(rawValue) * 1_000_000
    }

    public var title: String {
        self == .unlimited
            ? String(localized: "No Limit")
            : String(localized: "\(rawValue) Mbit/s")
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Int.self)
        self = VideoBitrateLimit(rawValue: raw) ?? .unlimited
    }
}

/// Who decides the size of the remote desktop.
public enum ResolutionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Resize the remote desktop to fit this window or screen, and keep it
    /// fitted as the window resizes, the device rotates or a foldable opens.
    case matchWindow
    /// Leave the remote computer's own display resolution alone.
    case remote

    public var id: Self { self }

    public var title: String {
        switch self {
        case .matchWindow: String(localized: "Fit This Display")
        case .remote: String(localized: "Remote Display")
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ResolutionMode(rawValue: raw) ?? .remote
    }
}

/// Which of the remote computer's displays are shown.
public enum DisplayLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    case single
    /// Every physical display side by side as one wide desktop.
    case allCombined
    /// Two virtual displays, each sized to fit and streamed independently.
    case twoVirtual

    public var id: Self { self }

    public var title: String {
        switch self {
        case .single: String(localized: "One Display")
        case .allCombined: String(localized: "All Displays")
        case .twoVirtual: String(localized: "Two Virtual Displays")
        }
    }

    public var symbolName: String {
        switch self {
        case .single: "display"
        case .allCombined: "display.2"
        case .twoVirtual: "rectangle.split.2x1"
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = DisplayLayout(rawValue: raw) ?? .single
    }

    /// How two displays share a view: beside each other in one that is at
    /// least as wide as it is tall, one above the other in a taller one.
    /// Either way each display comes out closer to the shape of a desktop
    /// than the other way would leave it.
    public func axis(in viewSize: CGSize) -> DisplayArrangement.Axis {
        self == .twoVirtual && viewSize.width < viewSize.height ? .stacked : .sideBySide
    }

    /// The part of a view one display is sized for when the desktop follows
    /// the window: all of it, or with two virtual displays the half each one
    /// is shown in, so that together they fill the view.
    public func room(forOneDisplayIn viewSize: CGSize) -> CGSize {
        guard self == .twoVirtual else { return viewSize }
        switch axis(in: viewSize) {
        case .sideBySide:
            return CGSize(width: (viewSize.width / 2).rounded(.down), height: viewSize.height)
        case .stacked:
            return CGSize(width: viewSize.width, height: (viewSize.height / 2).rounded(.down))
        }
    }
}

/// How the remote picture is fitted into the local window.
public enum ScalingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Show the whole desktop, letterboxed if the shapes differ.
    case fit
    /// Fill the window, cropping whatever does not fit.
    case fill
    /// One remote pixel per local pixel; pan to see the rest.
    case actualSize

    public var id: Self { self }

    public var title: String {
        switch self {
        case .fit: String(localized: "Fit")
        case .fill: String(localized: "Fill")
        case .actualSize: String(localized: "Actual Size")
        }
    }

    public var symbolName: String {
        switch self {
        case .fit: "arrow.down.right.and.arrow.up.left"
        case .fill: "arrow.up.left.and.arrow.down.right"
        case .actualSize: "1.magnifyingglass"
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ScalingMode(rawValue: raw) ?? .fit
    }
}

public enum ColorDepth: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 24-bit colour.
    case full
    /// 15-bit colour. Roughly halves the bandwidth of Standard connections.
    case thousands

    public var id: Self { self }

    public var title: String {
        switch self {
        case .full: String(localized: "Millions of Colours")
        case .thousands: String(localized: "Thousands of Colours")
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ColorDepth(rawValue: raw) ?? .full
    }
}

/// When a session's remote screen can go into Picture in Picture.
public enum PictureInPictureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// From a button among the session's controls.
    case onDemand
    /// From the button, and by itself when the app is left during a session.
    case automatic
    case off

    public var id: Self { self }

    public var title: String {
        switch self {
        case .onDemand: String(localized: "On Demand")
        case .automatic: String(localized: "Automatically")
        case .off: String(localized: "Off")
        }
    }

    /// A choice this version does not know is read as the default.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PictureInPictureMode(rawValue: raw) ?? .onDemand
    }
}

/// How often the Picture in Picture window is drawn.
public enum PictureInPictureFrameRate: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Enough to see a build finish or a window move, at the least cost.
    case fifteen
    case thirty
    /// Every new picture, as the session gets it.
    case full

    public var id: Self { self }

    public var title: String {
        switch self {
        case .fifteen: String(localized: "15 fps")
        case .thirty: String(localized: "30 fps")
        case .full: String(localized: "Full", comment: "A frame rate: every picture, as it comes.")
        }
    }

    /// Frames a second, or nil for every picture as it comes.
    public var framesPerSecond: Int? {
        switch self {
        case .fifteen: 15
        case .thirty: 30
        case .full: nil
        }
    }

    /// A rate this version does not know is read as the default.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PictureInPictureFrameRate(rawValue: raw) ?? .fifteen
    }
}

/// Who draws the pointer.
public enum CursorMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Draw the remote pointer's shape locally, so it moves without lag.
    case local
    /// Show the pointer exactly as the remote computer draws it.
    case remote

    public var id: Self { self }

    public var title: String {
        switch self {
        case .local: String(localized: "Instant (Drawn Locally)")
        case .remote: String(localized: "Exact (Drawn Remotely)")
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CursorMode(rawValue: raw) ?? .local
    }
}

public enum TouchInputMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The screen is a trackpad: drag to move the pointer, tap to click.
    case trackpad
    /// Touch the thing you want to click.
    case touch

    public var id: Self { self }

    public var title: String {
        switch self {
        case .trackpad: String(localized: "Trackpad")
        case .touch: String(localized: "Touch")
        }
    }

    public var symbolName: String {
        switch self {
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .touch: "hand.tap"
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TouchInputMode(rawValue: raw) ?? .trackpad
    }
}

/// How keys pressed on a physical keyboard are sent.
public enum KeyboardInputMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Send what the local keyboard types, so the two keyboard layouts do
    /// not have to match. On a computer that is not a Mac, Option works as
    /// Alt unless the local layout needs it to type a symbol.
    case automatic
    /// Send keys rather than characters. A Mac is told which key was pressed
    /// and its own keyboard layout decides what that types, as with Apple's
    /// Screen Sharing; anywhere else Option is always Alt.
    case keystrokes
    /// Always send the character Option produces, never Alt. Only differs
    /// from `automatic` on computers that are not Macs.
    case unicode

    public var id: Self { self }

    /// The modes that behave differently on a kind of computer.
    public static func choices(
        for kind: ComputerKind, over remoteProtocol: ScreenSharingProtocol = .vnc
    ) -> [KeyboardInputMode] {
        kind.isApple ? [.automatic, .keystrokes] : [.automatic, .keystrokes, .unicode]
    }

    public func title(for kind: ComputerKind, over remoteProtocol: ScreenSharingProtocol = .vnc) -> String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .keystrokes:
            kind.isApple || remoteProtocol == .rdp
                ? String(localized: "Key Positions") : String(localized: "Option Is Alt")
        case .unicode: String(localized: "Option Types Characters")
        }
    }

    public func explanation(for kind: ComputerKind, over remoteProtocol: ScreenSharingProtocol = .vnc) -> String {
        if remoteProtocol == .rdp {
            switch self {
            case .automatic:
                return String(localized: "Types what your keyboard types, whichever keyboard layout Windows uses. Option works as Alt, except where your keyboard layout needs it to type a symbol such as @ or {.")
            case .keystrokes:
                return String(localized: "Sends which key you pressed, as a keyboard plugged into the computer would, and Windows\u{2019}s keyboard layout decides what it types. Games need this.")
            case .unicode:
                return String(localized: "Option always types the character your keyboard layout gives it, and never works as Alt.")
            }
        }
        return switch (self, kind.isApple) {
        case (.keystrokes, true):
            String(localized: "Sends which key you pressed, as Apple\u{2019}s Screen Sharing does, and the remote Mac\u{2019}s keyboard layout decides what it types.")
        case (_, true):
            String(localized: "Types what your keyboard types, whichever keyboard layout the remote Mac uses.")
        case (.automatic, false):
            String(localized: "Option works as Alt, except where your keyboard layout needs it to type a symbol such as @ or {.")
        case (.keystrokes, false):
            String(localized: "Option always works as Alt.")
        case (.unicode, false):
            String(localized: "Option always types the character your keyboard layout gives it, and never works as Alt.")
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = KeyboardInputMode(rawValue: raw) ?? .automatic
    }
}

// MARK: - SSH

/// Secure-tunnel configuration for a computer. When enabled, the screen
/// sharing connection travels inside an SSH session instead of directly.
public struct SSHSettings: Codable, Hashable, Sendable {
    public var isEnabled: Bool
    /// SSH server address. Empty means the computer's own address.
    public var host: String
    public var port: Int
    /// Empty means the computer's own username.
    public var username: String
    public var authentication: SSHAuthentication
    /// The key to sign in with when ``authentication`` is `.key`.
    public var keyID: UUID?

    public init(
        isEnabled: Bool = false,
        host: String = "",
        port: Int = 22,
        username: String = "",
        authentication: SSHAuthentication = .password,
        keyID: UUID? = nil
    ) {
        self.isEnabled = isEnabled
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.keyID = keyID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(SSHAuthentication.self, forKey: .authentication) ?? .password
        keyID = try c.decodeIfPresent(UUID.self, forKey: .keyID)
    }
}

public enum SSHAuthentication: String, Codable, CaseIterable, Identifiable, Sendable {
    case password
    case key

    public var id: Self { self }

    public var title: String {
        switch self {
        case .password: String(localized: "Password")
        case .key: String(localized: "SSH Key")
        }
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SSHAuthentication(rawValue: raw) ?? .password
    }
}
