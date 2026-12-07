import Foundation

/// This struct decides when to renegotiate the media stream with a lower or
/// higher maximum bitrate in the offer.
///
/// A High Performance Mac keeps its screen stream between 20 and 60 Mbit/s
/// (`AVCMediaStreamNegotiatorSettingsRemoteDesktopScreenSharing` in
/// AVConference). Rate-control feedback and TMMBR both act only inside that
/// range. The maximum bitrate in the viewer's offer is the only limit below
/// 20 Mbit/s, and the offer changes only with a new media generation. On a
/// path slower than 20 Mbit/s, the viewer must therefore renegotiate.
///
/// The controller works in windows of `windowSeconds`. A window is congested
/// when at least `minimumLostPackets` packets were lost in it. One packet is
/// enough: each loss makes the viewer request a keyframe, and on a slow path
/// that keyframe's burst loses the next packet. One loss a second then
/// keeps the picture smeared without ever losing three packets at once.
/// - When `congestedWindowsToLower` of the last `recentWindowCount` windows
///   were congested, the new cap is `lowerFactor` times the median rate
///   received in those windows. A path that drops packets delivers at its
///   capacity, so the received rate measures the capacity. The factor leaves
///   room for the bursts of large frames, which the Mac sends faster than
///   its average rate. A lowered cap is always at most `repeatLowerFactor`
///   times the current cap.
/// - After `raiseAfterSeconds` without a congested window, the cap rises by
///   `raiseFactor`, and a cap above `uncappedBps` is removed.
/// - A raise that meets congestion within `failedRaiseSeconds` doubles the
///   wait before the next raise, up to `maximumRaiseWaitSeconds`.
/// - For `settleSeconds` after every change, and `generationStartupSeconds`
///   after the start of every media generation, windows are ignored, because
///   a new stream starts with a keyframe burst.
struct AppleMediaBitrateCapController {
    static let windowSeconds = 0.5
    static let minimumLostPackets = 1
    static let recentWindowCount = 10
    static let congestedWindowsToLower = 4
    static let lowerFactor = 0.75
    static let repeatLowerFactor = 0.85
    static let raiseFactor = 1.25
    static let raiseAfterSeconds = 30.0
    static let failedRaiseSeconds = 20.0
    static let maximumRaiseWaitSeconds = 600.0
    static let settleSeconds = 6.0
    static let generationStartupSeconds = 10.0
    static let minimumCapBps: Double = 2_000_000
    static let uncappedBps: Double = 60_000_000

    /// The cap for the next offer in bits per second, or nil for no cap.
    private(set) var capBps: Double?

    private var windowStart: Double?
    private var windowLost = 0
    private var windowReceivedKbps = 0.0
    private var recentWindows: [(congested: Bool, receivedKbps: Double)] = []
    private var lastChange = -Double.infinity
    private var lastCongestion = -Double.infinity
    private var lastRaise: Double?
    private var raiseWait = raiseAfterSeconds

    /// This method takes the packets lost since the last call and the rate
    /// received in kbps. It returns the new cap when the stream must be
    /// renegotiated: a number for a cap, or nil inside `.some` to remove it.
    mutating func update(now: Double, lostPackets: Int, receivedKbps: Double) -> Double?? {
        if windowStart == nil { windowStart = now }
        windowLost += max(0, lostPackets)
        windowReceivedKbps = max(windowReceivedKbps, receivedKbps)
        guard let start = windowStart, now - start >= Self.windowSeconds else { return nil }

        let congested = windowLost >= Self.minimumLostPackets
        let received = windowReceivedKbps
        windowStart = now
        windowLost = 0
        windowReceivedKbps = 0

        guard now - lastChange >= Self.settleSeconds else { return nil }
        if congested { lastCongestion = now }
        recentWindows.append((congested, received))
        if recentWindows.count > Self.recentWindowCount {
            recentWindows.removeFirst(recentWindows.count - Self.recentWindowCount)
        }

        let congestedRates = recentWindows.filter(\.congested).map(\.receivedKbps).sorted()
        if congestedRates.count >= Self.congestedWindowsToLower {
            if let lastRaise, now - lastRaise <= Self.failedRaiseSeconds {
                raiseWait = min(Self.maximumRaiseWaitSeconds, raiseWait * 2)
            }
            let measuredBps = congestedRates[congestedRates.count / 2] * 1_000
            var newCap = measuredBps * Self.lowerFactor
            if let capBps { newCap = min(newCap, capBps * Self.repeatLowerFactor) }
            newCap = max(Self.minimumCapBps, newCap)
            return change(to: newCap, now: now)
        }

        if let capBps, now - max(lastCongestion, lastChange) >= raiseWait {
            let raised = capBps * Self.raiseFactor
            lastRaise = now
            return change(to: raised >= Self.uncappedBps ? nil : raised, now: now)
        }
        return nil
    }

    /// This method notes the start of a media generation. The first seconds
    /// of a stream carry its keyframes, and a Mac starts two or three
    /// generations in a row while the viewer settles its display size, so
    /// loss in that time says nothing about the path.
    mutating func noteMediaGeneration(now: Double) {
        lastChange = max(lastChange, now + Self.generationStartupSeconds - Self.settleSeconds)
        recentWindows.removeAll()
    }

    private mutating func change(to newCap: Double?, now: Double) -> Double?? {
        capBps = newCap
        lastChange = now
        recentWindows.removeAll()
        return .some(newCap)
    }
}
