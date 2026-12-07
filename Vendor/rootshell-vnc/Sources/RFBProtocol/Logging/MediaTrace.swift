import Foundation
import os

// TEMPORARY DIAGNOSTICS for the High Performance media path (H.264 bring-up).
//
// To remove this tracing:
//   1. Delete this file.
//   2. Delete every line that contains `MEDIATRACE`:
//        grep -rln MEDIATRACE Sources | xargs sed -i '' '/MEDIATRACE/d'
//
// Each call site is one line that ends in `// MEDIATRACE`, so step 2 removes
// the calls without touching the code around them.
//
// Tracing is on in Debug builds and off in Release builds.
// `ROOTSHELL_VNC_TRACE_MEDIA=1` turns tracing on, and `=0` turns it off.
// Messages go to the unified log, subsystem `com.rootshell.vnc`, category
// `MediaTrace`, unredacted:
//   log stream --level info --predicate 'category == "MediaTrace"'

/// This enum provides switchable tracing for the media path.
public enum MediaTrace {
    public static let isEnabled: Bool = {
        switch ProcessInfo.processInfo.environment["ROOTSHELL_VNC_TRACE_MEDIA"] {
        case "1": return true
        case "0": return false
        default:
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
    }()

    private static let logger = Logger(subsystem: "com.rootshell.vnc", category: "MediaTrace")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var firstCounts: [String: Int] = [:]
    nonisolated(unsafe) private static var counters: [String: Int] = [:]
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?
    nonisolated(unsafe) private static var idleSeconds = 0

    /// This method logs one message.
    public static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = message()
        logger.info("\(text, privacy: .public)")
    }

    /// This method logs a message for only the first `limit` calls with `key`.
    public static func first(_ limit: Int, _ key: String, _ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        lock.lock()
        let seen = firstCounts[key, default: 0]
        firstCounts[key] = seen + 1
        lock.unlock()
        guard seen < limit else { return }
        let text = message()
        logger.info("[\(key, privacy: .public) #\(seen + 1)] \(text, privacy: .public)")
    }

    /// This method adds to a counter. Every counter in use goes to the log
    /// once a second, zeros included, so a stream that stops shows up as zeros.
    public static func count(_ key: String, by amount: Int = 1) {
        guard isEnabled else { return }
        lock.lock()
        counters[key, default: 0] += amount
        idleSeconds = 0
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            source.schedule(deadline: .now() + 1, repeating: 1)
            source.setEventHandler { flushCounters() }
            timer = source
            source.resume()
        }
        lock.unlock()
    }

    /// This method resets the per-key limits of ``first(_:_:_:)``, so a new
    /// connection attempt logs its first packets again.
    public static func resetFirstLimits() {
        guard isEnabled else { return }
        lock.lock()
        firstCounts.removeAll()
        lock.unlock()
    }

    nonisolated(unsafe) private static var lastSequence: [String: UInt16] = [:]

    /// This method checks that one stage sees each SSRC's packets in
    /// sequence order. It counts `<stage>.inOrder`, `.ahead` (a jump
    /// forward), `.behind` (an older packet) and `.dup`, and logs the first
    /// few packets that go backwards.
    public static func order(_ stage: String, ssrc: UInt32, sequence: UInt16) {
        guard isEnabled else { return }
        let key = "\(stage).\(String(ssrc, radix: 16))"
        lock.lock()
        let last = lastSequence[key]
        if last == nil || Int16(bitPattern: sequence &- last!) > 0 { lastSequence[key] = sequence }
        lock.unlock()
        guard let last else { return }
        let step = Int16(bitPattern: sequence &- last)
        switch step {
        case 1: count("\(stage).inOrder")
        case 0: count("\(stage).dup")
        case 2...: count("\(stage).ahead")
        default:
            count("\(stage).behind")
            first(20, "\(stage).behind", "ssrc=\(String(ssrc, radix: 16)) seq=\(sequence) newest=\(last) by=\(-Int(step))")
        }
    }

    nonisolated(unsafe) private static var givenUp: [UInt64: UInt64] = [:]

    /// This method records when the reorder buffer gave up waiting for
    /// `count` packets from `first` on, so a packet that comes later shows
    /// how late it was.
    public static func gaveUp(ssrc: UInt32, first: UInt16, count: Int, nowNanos: UInt64) {
        guard isEnabled, count > 0, count <= 512 else { return }
        lock.lock()
        if givenUp.count > 20_000 {
            givenUp = givenUp.filter { nowNanos &- $0.value < 10_000_000_000 }
        }
        for offset in 0..<count {
            givenUp[UInt64(ssrc) << 16 | UInt64(first &+ UInt16(offset))] = nowNanos
        }
        lock.unlock()
    }

    /// This method logs how long after the buffer gave up on it a late
    /// packet came, and counts it in a bucket: `8d.late.lt5ms`, `lt20ms`,
    /// `lt50ms`, `lt100ms`, `lt250ms`, `ge250ms`, or `unknown`.
    public static func late(ssrc: UInt32, sequence: UInt16, nowNanos: UInt64) {
        guard isEnabled else { return }
        lock.lock()
        let since = givenUp.removeValue(forKey: UInt64(ssrc) << 16 | UInt64(sequence))
        lock.unlock()
        guard let since else {
            count("8d.late.unknown")
            return
        }
        let ms = Double(nowNanos &- since) / 1_000_000
        let bucket = ms < 5 ? "lt5ms" : ms < 20 ? "lt20ms" : ms < 50 ? "lt50ms"
            : ms < 100 ? "lt100ms" : ms < 250 ? "lt250ms" : "ge250ms"
        count("8d.late.\(bucket)")
        log("late packet ssrc=\(String(ssrc, radix: 16)) seq=\(sequence) came \(String(format: "%.1f", ms)) ms after the buffer gave up on it")
    }

    /// This function returns up to `limit` bytes of `data` as hex.
    public static func hex(_ data: Data, limit: Int = 32) -> String {
        let bytes = data.prefix(limit).map { String(format: "%02x", $0) }.joined()
        return data.count > limit ? bytes + "…(\(data.count))" : bytes
    }

    private static func flushCounters() {
        lock.lock()
        let snapshot = counters
        let isIdle = snapshot.values.allSatisfy { $0 == 0 }
        idleSeconds = isIdle ? idleSeconds + 1 : 0
        for key in counters.keys { counters[key] = 0 }
        // The counters stop after 15 idle seconds and start again on the next count.
        if idleSeconds >= 15 {
            counters.removeAll()
            timer?.cancel()
            timer = nil
            idleSeconds = 0
        }
        lock.unlock()
        guard !snapshot.isEmpty else { return }
        let line = snapshot.keys.sorted().map { "\($0)=\(snapshot[$0]!)" }.joined(separator: " ")
        logger.info("counters/s \(line, privacy: .public)")
    }
}
