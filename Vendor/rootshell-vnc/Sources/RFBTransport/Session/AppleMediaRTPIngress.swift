import Foundation
import RFBProtocol // MEDIATRACE

/// Fixed-window duplicate detector with O(1) membership and eviction. RTP
/// sequence numbers wrap, so entries leave the set in arrival order rather
/// than being retained for the lifetime of the session.
///
/// Every packet is looked up here, so what is remembered is a bit for each of
/// the 65,536 numbers there are and the last ones to arrive, in a ring.
/// Nothing is hashed, and nothing is made after the first.
struct BoundedRTPSequenceHistory {
    private let capacity: Int
    private var members = [UInt64](repeating: 0, count: 65_536 / 64)
    private var recent: [UInt16] = []
    /// Where in `recent` the oldest is, once it is full.
    private var oldest = 0

    init(capacity: Int = 256) {
        precondition(capacity > 0)
        self.capacity = capacity
        recent.reserveCapacity(capacity)
    }

    mutating func insert(_ sequence: UInt16) -> Bool {
        let (word, bit) = Self.place(of: sequence)
        guard members[word] & bit == 0 else { return false }
        members[word] |= bit
        if recent.count < capacity {
            recent.append(sequence)
        } else {
            let (oldWord, oldBit) = Self.place(of: recent[oldest])
            members[oldWord] &= ~oldBit
            recent[oldest] = sequence
            oldest = oldest + 1 == capacity ? 0 : oldest + 1
        }
        return true
    }

    private static func place(of sequence: UInt16) -> (word: Int, bit: UInt64) {
        (Int(sequence >> 6), 1 << UInt64(sequence & 63))
    }
}

/// Ordered handoff between the transport actor and the media decode queue.
///
/// Packets received before the decoder installs its sink stay here instead of
/// taking a second delivery path through `AsyncStream`. Installing the sink and
/// draining this buffer happen in one actor turn, so packets on either side of
/// the handoff cannot overtake one another.
struct AppleMediaPacketHandoff {
    typealias Sink = @Sendable (Data, Int?) -> Void

    struct DrainResult: Equatable {
        let packetCount: Int
        let byteCount: Int
        let overflowed: Bool
        let droppedPacketCount: Int
    }

    enum DeliveryResult: Equatable {
        case delivered
        case buffered
        case overflow
    }

    private let maximumPackets: Int
    private let maximumBytes: Int
    private var sink: Sink?
    private var pending: [(data: Data, displayIndex: Int?)] = []
    private var pendingBytes = 0
    private(set) var overflowed = false
    private(set) var droppedPacketCount = 0

    init(maximumPackets: Int = 16_384, maximumBytes: Int = 64 * 1024 * 1024) {
        self.maximumPackets = maximumPackets
        self.maximumBytes = maximumBytes
    }

    var bufferedPacketCount: Int { pending.count }
    var bufferedByteCount: Int { pendingBytes }

    mutating func deliver(
        _ packet: Data,
        displayIndex: Int? = nil
    ) -> DeliveryResult {
        if let sink {
            sink(packet, displayIndex)
            return .delivered
        }

        guard pending.count < maximumPackets,
              pendingBytes <= maximumBytes - packet.count else {
            // Keep the oldest startup packets (parameter sets and the initial
            // IRAP) and reject the newest data. The caller requests a refresh
            // after the sink is installed if this ever occurs.
            overflowed = true
            droppedPacketCount += 1
            return .overflow
        }

        pending.append((packet, displayIndex))
        pendingBytes += packet.count
        return .buffered
    }

    mutating func installSink(_ newSink: Sink?) -> DrainResult {
        sink = newSink
        guard let newSink else {
            return DrainResult(
                packetCount: 0,
                byteCount: 0,
                overflowed: overflowed,
                droppedPacketCount: droppedPacketCount)
        }

        let packets = pending
        let bytes = pendingBytes
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        for packet in packets {
            newSink(packet.data, packet.displayIndex)
        }
        return DrainResult(
            packetCount: packets.count,
            byteCount: bytes,
            overflowed: overflowed,
            droppedPacketCount: droppedPacketCount)
    }

    mutating func reset() {
        sink = nil
        pending.removeAll(keepingCapacity: false)
        pendingBytes = 0
        overflowed = false
        droppedPacketCount = 0
    }
}

/// Small packet-level jitter buffer for Apple's per-SSRC RTP sequence spaces.
/// It restores benign UDP reordering before HEVC FU reassembly and reports a
/// loss only after the missing packet has exceeded a bounded wait.
struct AppleMediaRTPReorderBuffer {
    struct Gap: Equatable {
        let ssrc: UInt32
        let missingPacketCount: Int
        let frameRTPTimestamp: UInt32
        let estimatedFramePacketCount: Int
        let frameSequenceNumber: UInt16?

        init(
            ssrc: UInt32,
            missingPacketCount: Int,
            frameRTPTimestamp: UInt32 = 0,
            estimatedFramePacketCount: Int? = nil,
            frameSequenceNumber: UInt16? = nil
        ) {
            self.ssrc = ssrc
            self.missingPacketCount = missingPacketCount
            self.frameRTPTimestamp = frameRTPTimestamp
            self.estimatedFramePacketCount = estimatedFramePacketCount
                ?? missingPacketCount
            self.frameSequenceNumber = frameSequenceNumber
        }
    }

    struct RetransmissionRequest: Equatable {
        let ssrc: UInt32
        let missingSequences: [UInt16]
    }

    fileprivate typealias Release = (ssrc: UInt32, arrivalOrdinal: UInt64, data: Data)

    struct Result {
        fileprivate var released: [Release] = []
        fileprivate var preorderedPackets: [Data]?
        var gaps: [Gap] = []
        var retransmissionRequests: [RetransmissionRequest] = []
        var duplicateOrLatePacketCount = 0

        var packets: [Data] {
            if let preorderedPackets { return preorderedPackets }
            guard let first = released.first else { return [] }
            // The packets of one source are in order already.
            if released.allSatisfy({ $0.ssrc == first.ssrc }) { return released.map(\.data) }
            return packetsOrderedByArrivalSlots()
        }

        private func packetsOrderedByArrivalSlots() -> [Data] {
            // Preserve arrival ordering between independent SSRCs, but assign
            // each stream's arrival slots to its sequence-ordered releases.
            // Sorting directly by each packet's original arrival ordinal would
            // undo the exact within-SSRC reordering this buffer exists to do.
            let streams = Dictionary(grouping: released, by: \.ssrc)
            var globallyOrdered: [(ordinal: UInt64, data: Data)] = []
            globallyOrdered.reserveCapacity(released.count)
            for packets in streams.values {
                let arrivalSlots = packets.map(\.arrivalOrdinal).sorted()
                for (index, packet) in packets.enumerated() {
                    globallyOrdered.append((arrivalSlots[index], packet.data))
                }
            }
            return globallyOrdered.sorted { $0.ordinal < $1.ordinal }.map(\.data)
        }

        mutating func merge(_ other: Result) {
            released.append(contentsOf: other.released)
            gaps.append(contentsOf: other.gaps)
            retransmissionRequests.append(contentsOf: other.retransmissionRequests)
            duplicateOrLatePacketCount += other.duplicateOrLatePacketCount
        }
    }

    private struct BufferedPacket {
        let data: Data
        let arrivalNanos: UInt64
        let ordinal: UInt64
    }

    private struct Limits {
        let startupHoldNanos: UInt64
        let maximumGapWaitNanos: UInt64
        let nackRetryNanos: UInt64
        let discontinuitySilenceNanos: UInt64
        let maximumBufferedPacketsPerStream: Int
    }

    private let limits: Limits
    /// One for each source there is, of which there are one to eight: found by
    /// looking through them, and changed where they are. Taken out of a
    /// dictionary to be changed and put back, a source and all the packets it
    /// held were copied for every packet that came.
    private var streams: [StreamState] = []
    /// How many of them hold packets back, for a hole or until they start.
    private var waitingStreamCount = 0
    private var nextOrdinal: UInt64 = 0
    /// Packets from healthy sibling SSRCs wait here while any compound-video
    /// SSRC has an RTP hole. Letting one band advance while another waits for
    /// retransmission makes the DON reorderer skip the missing global picture
    /// and submit dependent HEVC frames before loss recovery can gate them.
    private var compoundGapHeldPackets: [Release] = []
    private var compoundGapSources: Set<UInt32> = []
    /// Internal diagnostic used by regression tests to ensure loss handling
    /// scales with sequence holes rather than packets buffered behind them.
    private(set) var nearestFutureScanCount: UInt64 = 0

    init(
        startupHoldNanos: UInt64 = 8_000_000,
        // This wait is entered only after a sequence hole, and holds every
        // packet behind the hole. A Mac never sends a lost packet again,
        // whatever is asked of it, so the wait is for a packet that came out
        // of order and nothing else. It was 300 ms: every packet lost on
        // Wi-Fi stopped the picture for that long and then let a dozen
        // pictures through at once, and a loss of one packet in five hundred
        // made a moving picture look like a slide show. A picture that is
        // lost is stood in for (see HEVCReferenceTracker), so a hole given up
        // on early costs a picture and no more.
        maximumGapWaitNanos: UInt64 = 20_000_000,
        nackRetryNanos: UInt64 = 25_000_000,
        discontinuitySilenceNanos: UInt64 = 1_000_000_000,
        // Leave generous headroom above the native 40 Mbps receive ceiling.
        // The former 512-packet cap could force a loss before the time deadline
        // during high-bitrate motion.
        maximumBufferedPacketsPerStream: Int = 4096
    ) {
        limits = Limits(
            startupHoldNanos: startupHoldNanos,
            maximumGapWaitNanos: maximumGapWaitNanos,
            nackRetryNanos: nackRetryNanos,
            discontinuitySilenceNanos: discontinuitySilenceNanos,
            maximumBufferedPacketsPerStream: maximumBufferedPacketsPerStream)
    }

    var queuedPacketCount: Int {
        streams.reduce(0) { $0 + $1.pending.count }
    }

    var nextDeadlineNanos: UInt64? {
        guard waitingStreamCount > 0 else { return nil }
        var earliest: UInt64?
        for index in streams.indices {
            guard let deadline = streams[index].nextDeadlineNanos else { continue }
            earliest = min(earliest ?? deadline, deadline)
        }
        return earliest
    }

    mutating func insert(
        packet: Data,
        ssrc: UInt32,
        sequence: UInt16,
        nowNanos: UInt64
    ) -> Result {
        let known = streams.firstIndex { $0.ssrc == ssrc }
        // Nearly every packet there is: the next one of its source, with
        // nothing held back anywhere. There is nothing to put it in order
        // with, and it goes on as it came.
        if let known, waitingStreamCount == 0, compoundGapHeldPackets.isEmpty,
           streams[known].nextSequence == sequence {
            nextOrdinal &+= 1
            streams[known].passThrough(packet, nowNanos: nowNanos)
            var result = Result()
            result.preorderedPackets = [packet]
            return result
        }

        var result = flushExpiredRaw(nowNanos: nowNanos)
        nextOrdinal &+= 1
        let index: Int
        if let known {
            index = known
        } else {
            index = streams.count
            streams.append(StreamState(
                ssrc: ssrc,
                firstSequence: sequence,
                startupDeadlineNanos: nowNanos &+ limits.startupHoldNanos,
                lastAcceptedArrivalNanos: nowNanos))
        }
        streams[index].insert(
            BufferedPacket(data: packet, arrivalNanos: nowNanos, ordinal: nextOrdinal),
            sequence: sequence,
            limits: limits,
            into: &result,
            scanCount: &nearestFutureScanCount)
        return settle(result)
    }

    mutating func flushExpired(nowNanos: UInt64) -> Result {
        settle(flushExpiredRaw(nowNanos: nowNanos))
    }

    private mutating func flushExpiredRaw(nowNanos: UInt64) -> Result {
        var result = Result()
        guard waitingStreamCount > 0 else { return result }
        for index in streams.indices where streams[index].isWaiting {
            if !streams[index].started, nowNanos >= streams[index].startupDeadlineNanos {
                streams[index].start()
            }
            let forceGap = streams[index].gapDeadlineNanos.map { nowNanos >= $0 } ?? false
            streams[index].drain(
                limits: limits,
                nowNanos: nowNanos,
                forceGap: forceGap,
                into: &result,
                scanCount: &nearestFutureScanCount)
        }
        return result
    }

    mutating func reset() {
        streams.removeAll(keepingCapacity: false)
        waitingStreamCount = 0
        compoundGapHeldPackets.removeAll(keepingCapacity: false)
        compoundGapSources.removeAll(keepingCapacity: false)
        nextOrdinal = 0
        nearestFutureScanCount = 0
    }

    /// Mark a known application/media interruption. Pending pre-suspension
    /// fragments cannot complete after foregrounding, but retain the expected
    /// sequence so the first new packet yields a real measured gap.
    mutating func markMediaInterruption() {
        for index in streams.indices {
            streams[index].forgetHeldPackets()
            streams[index].interruptionPending = true
        }
        waitingStreamCount = 0
    }

    /// What every way of changing a stream but the straight one ends with.
    private mutating func settle(_ result: Result) -> Result {
        waitingStreamCount = streams.reduce(0) { $0 + ($1.isWaiting ? 1 : 0) }
        return finalizeCompoundGapHold(result)
    }

    /// Keep every band at the same pre-loss decode point while NACK has a
    /// chance to repair a sequence hole. When repair succeeds, the recovered
    /// stream is emitted first so its missing DON reaches the decoder before
    /// sibling pictures accumulated behind it. When loss is confirmed, the
    /// same ordering makes VideoStreamManager observe and gate the sequence
    /// jump before any held sibling-band picture can be decoded.
    private mutating func finalizeCompoundGapHold(_ input: Result) -> Result {
        // A single band is already drained in sequence. A second gap must
        // not hold back the packets that closed the first one.
        guard streams.count > 1 else { return input }
        let hasPendingGap = streams.contains { $0.gapDeadlineNanos != nil }
        guard hasPendingGap || !compoundGapHeldPackets.isEmpty else { return input }

        var result = input
        result.released = []
        compoundGapHeldPackets.append(contentsOf: input.released)
        if hasPendingGap {
            // Remember which bands are waiting. An insert on a healthy band
            // can also expire a gap, releasing both bands in the same call.
            compoundGapSources.removeAll(keepingCapacity: true)
            for stream in streams where stream.gapDeadlineNanos != nil {
                compoundGapSources.insert(stream.ssrc)
            }
            result.preorderedPackets = []
            return result
        }

        // Earlier fragments of the repaired band must precede its repair,
        // even across sequence wraparound. Only siblings wait behind it.
        var repaired = Result()
        var siblings = Result()
        for packet in compoundGapHeldPackets {
            if compoundGapSources.contains(packet.ssrc) {
                repaired.released.append(packet)
            } else {
                siblings.released.append(packet)
            }
        }
        result.preorderedPackets = repaired.packets + siblings.packets
        compoundGapHeldPackets.removeAll(keepingCapacity: true)
        compoundGapSources.removeAll(keepingCapacity: true)
        return result
    }
}

extension AppleMediaRTPReorderBuffer {
    /// The packets of one source, and where it is in their numbers.
    private struct StreamState {
        let ssrc: UInt32
        var firstSequence: UInt16
        var startupDeadlineNanos: UInt64
        var lastAcceptedArrivalNanos: UInt64
        var interruptionPending = false
        var started = false
        var nextSequence: UInt16?
        /// Closest packet ahead of `nextSequence` while that sequence is
        /// missing. Keeping this incrementally avoids an O(buffer size) scan
        /// for every packet received behind the same hole.
        var nearestFutureSequence: UInt16?
        var gapDeadlineNanos: UInt64?
        var nextNACKDeadlineNanos: UInt64?
        var pending: [UInt16: BufferedPacket] = [:]
        /// RTP marker delimits frames even on Apple screen streams whose RTP
        /// timestamp does not advance. These fields let confirmed loss report
        /// the observed damaged-frame size instead of inventing a constant.
        var activeFrameTimestamp: UInt32?
        var activeFrameCountIsConsistent = false
        var activeFrameReceivedPacketCount = 0
        var activeFrameExpectedPacketCount: Int?
        var activeFrameSequenceNumber: UInt16?

        init(
            ssrc: UInt32,
            firstSequence: UInt16,
            startupDeadlineNanos: UInt64,
            lastAcceptedArrivalNanos: UInt64
        ) {
            self.ssrc = ssrc
            self.firstSequence = firstSequence
            self.startupDeadlineNanos = startupDeadlineNanos
            self.lastAcceptedArrivalNanos = lastAcceptedArrivalNanos
        }

        var isWaiting: Bool { !pending.isEmpty }

        /// When something is to be done about the packets held back.
        var nextDeadlineNanos: UInt64? {
            guard isWaiting else { return nil }
            guard started else { return startupDeadlineNanos }
            guard let gapDeadlineNanos else { return nextNACKDeadlineNanos }
            return min(gapDeadlineNanos, nextNACKDeadlineNanos ?? gapDeadlineNanos)
        }

        /// The packet expected next, with none held back.
        mutating func passThrough(_ packet: Data, nowNanos: UInt64) {
            interruptionPending = false
            lastAcceptedArrivalNanos = nowNanos
            nextSequence = nextSequence.map { $0 &+ 1 }
            noteReleased(packet)
        }

        mutating func forgetHeldPackets() {
            pending.removeAll(keepingCapacity: true)
            nearestFutureSequence = nil
            gapDeadlineNanos = nil
            nextNACKDeadlineNanos = nil
        }

        private mutating func forgetActiveFrame() {
            activeFrameTimestamp = nil
            activeFrameReceivedPacketCount = 0
            activeFrameExpectedPacketCount = nil
            activeFrameSequenceNumber = nil
        }

        mutating func insert(
            _ packet: BufferedPacket,
            sequence: UInt16,
            limits: Limits,
            into result: inout Result,
            scanCount: inout UInt64
        ) {
            let nowNanos = packet.arrivalNanos
            guard pending[sequence] == nil else {
                result.duplicateOrLatePacketCount += 1
                return
            }

            var interruptionGapPacketCount: Int?
            if started, let next = nextSequence {
                let forward = sequence &- next
                let followedLongSilence = nowNanos &- lastAcceptedArrivalNanos
                    >= limits.discontinuitySilenceNanos
                if forward != 0 && (interruptionPending || followedLongSilence) {
                    // After app suspension or a genuine media outage, more than
                    // half of the 16-bit sequence space can pass. That is a known
                    // forward discontinuity, not a permanently "late" packet.
                    // Drop stale buffered fragments and report the exact modulo
                    // distance immediately instead of waiting for impossible NACKs.
                    interruptionGapPacketCount = Int(forward)
                    forgetHeldPackets()
                    forgetActiveFrame()
                } else if forward >= 0x8000 {
                    result.duplicateOrLatePacketCount += 1
                    MediaTrace.late(ssrc: ssrc, sequence: sequence, nowNanos: nowNanos) // MEDIATRACE
                    return
                }
            }

            interruptionPending = false
            lastAcceptedArrivalNanos = nowNanos
            pending[sequence] = packet
            if started, let next = nextSequence, sequence != next {
                let distance = sequence &- next
                if distance < 0x8000 {
                    if let nearest = nearestFutureSequence {
                        if distance < (nearest &- next) {
                            nearestFutureSequence = sequence
                        }
                    } else {
                        nearestFutureSequence = sequence
                    }
                }
            }
            if let interruptionGapPacketCount {
                noteGap(
                    missing: interruptionGapPacketCount, nearestSequence: sequence, into: &result)
                nextSequence = sequence
                drain(
                    limits: limits, nowNanos: nowNanos, forceGap: false,
                    into: &result, scanCount: &scanCount)
                return
            }
            if pending.count >= limits.maximumBufferedPacketsPerStream {
                if !started { start() }
                drain(
                    limits: limits, nowNanos: nowNanos, forceGap: true,
                    into: &result, scanCount: &scanCount)
            } else if started {
                drain(
                    limits: limits, nowNanos: nowNanos, forceGap: false,
                    into: &result, scanCount: &scanCount)
            }
        }

        mutating func start() {
            guard !started, !pending.isEmpty else { return }
            let reference = firstSequence
            let earliest = pending.keys.min { lhs, rhs in
                Self.signedDistance(lhs, from: reference) < Self.signedDistance(rhs, from: reference)
            }!
            started = true
            nextSequence = earliest
            nearestFutureSequence = nil
        }

        mutating func drain(
            limits: Limits,
            nowNanos: UInt64,
            forceGap: Bool,
            into result: inout Result,
            scanCount: inout UInt64
        ) {
            guard started, var next = nextSequence else { return }
            var shouldForceGap = forceGap

            while true {
                if let buffered = pending.removeValue(forKey: next) {
                    if nearestFutureSequence == next {
                        nearestFutureSequence = nil
                    }
                    result.released.append((ssrc, buffered.ordinal, buffered.data))
                    noteReleased(buffered.data)
                    next &+= 1
                    nextSequence = next
                    gapDeadlineNanos = nil
                    nextNACKDeadlineNanos = nil
                    shouldForceGap = false
                    continue
                }

                let cachedNearest = nearestFutureSequence.flatMap { candidate -> UInt16? in
                    let distance = candidate &- next
                    guard distance != 0, distance < 0x8000,
                          pending[candidate] != nil else { return nil }
                    return candidate
                }
                let nearest = cachedNearest ?? nearestPendingSequence(
                    after: next, scanCount: &scanCount)
                nearestFutureSequence = nearest
                guard let nearest else {
                    gapDeadlineNanos = nil
                    nextNACKDeadlineNanos = nil
                    break
                }

                let missing = Int(nearest &- next)
                if shouldForceGap || pending.count >= limits.maximumBufferedPacketsPerStream {
                    noteGap(missing: missing, nearestSequence: nearest, into: &result)
                    MediaTrace.gaveUp(ssrc: ssrc, first: next, count: missing, nowNanos: nowNanos) // MEDIATRACE
                    next = nearest
                    nextSequence = nearest
                    gapDeadlineNanos = nil
                    nextNACKDeadlineNanos = nil
                    shouldForceGap = false
                    continue
                }

                if gapDeadlineNanos == nil {
                    let oldestArrival = pending.values.map(\.arrivalNanos).min() ?? nowNanos
                    gapDeadlineNanos = oldestArrival &+ limits.maximumGapWaitNanos
                    nextNACKDeadlineNanos = nowNanos
                }
                if let nackDeadline = nextNACKDeadlineNanos, nowNanos >= nackDeadline {
                    // RFC 4585 Generic NACK can describe many holes, but cap one
                    // request to a bounded window. A pathological jump must not
                    // allocate tens of thousands of sequence numbers.
                    let requestCount = min(missing, 256)
                    let sequences = (0..<requestCount).map { next &+ UInt16($0) }
                    result.retransmissionRequests.append(.init(
                        ssrc: ssrc,
                        missingSequences: sequences))
                    nextNACKDeadlineNanos = nowNanos &+ limits.nackRetryNanos
                }
                break
            }
        }

        private func nearestPendingSequence(
            after sequence: UInt16,
            scanCount: inout UInt64
        ) -> UInt16? {
            guard !pending.isEmpty else { return nil }
            scanCount &+= 1
            var nearest: UInt16?
            for candidate in pending.keys {
                let distance = candidate &- sequence
                guard distance != 0, distance < 0x8000 else { continue }
                if let current = nearest, distance >= current &- sequence { continue }
                nearest = candidate
            }
            return nearest
        }

        private func noteGap(
            missing: Int, nearestSequence: UInt16, into result: inout Result
        ) {
            let frame = estimateDamagedFrame(
                nearestSequence: nearestSequence, missingPacketCount: missing)
            result.gaps.append(Gap(
                ssrc: ssrc,
                missingPacketCount: missing,
                frameRTPTimestamp: frame.timestamp,
                estimatedFramePacketCount: frame.packetCount,
                frameSequenceNumber: frame.sequenceNumber))
        }

        private mutating func noteReleased(_ packet: Data) {
            guard let boundary = RTPFrameBoundary(packet) else { return }
            let changedFrame = activeFrameTimestamp != boundary.timestamp
                || (activeFrameSequenceNumber != nil
                    && boundary.sequenceNumber != nil
                    && activeFrameSequenceNumber != boundary.sequenceNumber)
            if changedFrame {
                activeFrameTimestamp = boundary.timestamp
                activeFrameCountIsConsistent = boundary.expectedPacketCount != nil
                activeFrameReceivedPacketCount = 0
                activeFrameExpectedPacketCount = boundary.expectedPacketCount
                activeFrameSequenceNumber = boundary.sequenceNumber
            } else {
                if boundary.expectedPacketCount != activeFrameExpectedPacketCount {
                    activeFrameCountIsConsistent = false
                }
                activeFrameExpectedPacketCount = boundary.expectedPacketCount
                    ?? activeFrameExpectedPacketCount
                activeFrameSequenceNumber = boundary.sequenceNumber
                    ?? activeFrameSequenceNumber
            }
            activeFrameReceivedPacketCount += 1
            if boundary.marker {
                forgetActiveFrame()
            }
        }

        /// Use Apple's advertised packets-per-frame value when present. Standard
        /// RTP marker/timestamp accounting remains the fallback for peers that omit
        /// the version-2 frame extension.
        private func estimateDamagedFrame(
            nearestSequence: UInt16,
            missingPacketCount: Int
        ) -> (timestamp: UInt32, packetCount: Int, sequenceNumber: UInt16?) {
            let nearestBoundary = pending[nearestSequence]
                .flatMap { RTPFrameBoundary($0.data) }
            // A frame can be complete without a marker. Only move the loss to
            // its immediate successor when that frame can contain the whole gap.
            if activeFrameCountIsConsistent,
               activeFrameReceivedPacketCount == activeFrameExpectedPacketCount,
               let previous = activeFrameSequenceNumber,
               let next = nearestBoundary, next.sequenceNumber == previous &+ 1,
               let count = next.expectedPacketCount, count > missingPacketCount {
                return (next.timestamp, count, next.sequenceNumber)
            }
            let timestamp = activeFrameTimestamp
                ?? nearestBoundary?.timestamp
                ?? 0
            let exactPacketCount = activeFrameExpectedPacketCount
                ?? nearestBoundary?.expectedPacketCount
            let frameSequenceNumber = activeFrameSequenceNumber
                ?? nearestBoundary?.sequenceNumber
            var received = activeFrameTimestamp == nil
                ? 0
                : activeFrameReceivedPacketCount
            var sequence = nearestSequence

            while let buffered = pending[sequence],
                  let boundary = RTPFrameBoundary(buffered.data) {
                if received > 0, boundary.timestamp != timestamp { break }
                if let frameSequenceNumber,
                   let sequenceNumber = boundary.sequenceNumber,
                   sequenceNumber != frameSequenceNumber { break }
                received += 1
                if boundary.marker { break }
                sequence &+= 1
            }
            return (
                timestamp,
                max(missingPacketCount, exactPacketCount ?? (received + missingPacketCount)),
                frameSequenceNumber)
        }

        private static func signedDistance(_ sequence: UInt16, from reference: UInt16) -> Int {
            let distance = Int(sequence &- reference)
            return distance < 0x8000 ? distance : distance - 0x1_0000
        }
    }

    /// What loss accounting needs of a packet: standard RTP fields, and the
    /// frame Apple's extension says it is of. The full RTP parser remains in
    /// the rendering layer; no HEVC payload bytes are read here.
    private struct RTPFrameBoundary {
        let timestamp: UInt32
        let marker: Bool
        let expectedPacketCount: Int?
        let sequenceNumber: UInt16?

        init?(_ packet: Data) {
            let parsed = packet.withUnsafeBytes { bytes -> (UInt32, Bool, AppleMediaRTPMediaControlInfo?)? in
                guard bytes.count >= 12, bytes[0] >> 6 == 2 else { return nil }
                let timestamp = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                return (timestamp, bytes[1] & 0x80 != 0, AppleMediaRTPMediaControlInfo(rtpPacket: bytes))
            }
            guard let (timestamp, marker, mediaControl) = parsed else { return nil }
            self.timestamp = timestamp
            self.marker = marker
            expectedPacketCount = mediaControl?.totalPacketsPerFrame.map(Int.init)
            sequenceNumber = mediaControl?.frameSequenceNumber
        }
    }
}
