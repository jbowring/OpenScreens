import Foundation
import RFBProtocol // MEDIATRACE

/// Fixed-window duplicate detector with O(1) membership and eviction. RTP
/// sequence numbers wrap, so entries leave the set in arrival order rather
/// than being retained for the lifetime of the session.
struct BoundedRTPSequenceHistory {
    private let capacity: Int
    private var order: [UInt16] = []
    private var head = 0
    private var members: Set<UInt16> = []

    init(capacity: Int = 256) {
        precondition(capacity > 0)
        self.capacity = capacity
        order.reserveCapacity(capacity * 2)
        members.reserveCapacity(capacity)
    }

    mutating func insert(_ sequence: UInt16) -> Bool {
        guard members.insert(sequence).inserted else { return false }
        order.append(sequence)
        if order.count - head > capacity {
            members.remove(order[head])
            head += 1
        }
        if head >= capacity, head * 2 >= order.count {
            order.removeFirst(head)
            head = 0
        }
        return true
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

    struct Result {
        fileprivate var released: [(ssrc: UInt32, arrivalOrdinal: UInt64, data: Data)] = []
        fileprivate var preorderedPackets: [Data]?
        var gaps: [Gap] = []
        var retransmissionRequests: [RetransmissionRequest] = []
        var duplicateOrLatePacketCount = 0

        var packets: [Data] {
            if let preorderedPackets { return preorderedPackets }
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

    private struct StreamState {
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
        var activeFrameReceivedPacketCount = 0
        var activeFrameExpectedPacketCount: Int?
        var activeFrameSequenceNumber: UInt16?
    }

    private let startupHoldNanos: UInt64
    private let maximumGapWaitNanos: UInt64
    private let nackRetryNanos: UInt64
    private let discontinuitySilenceNanos: UInt64
    private let maximumBufferedPacketsPerStream: Int
    private var streams: [UInt32: StreamState] = [:]
    private var nextOrdinal: UInt64 = 0
    /// Packets from healthy sibling SSRCs wait here while any compound-video
    /// SSRC has an RTP hole. Letting one band advance while another waits for
    /// retransmission makes the DON reorderer skip the missing global picture
    /// and submit dependent HEVC frames before loss recovery can gate them.
    private var compoundGapHeldPackets: [Data] = []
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
        self.startupHoldNanos = startupHoldNanos
        self.maximumGapWaitNanos = maximumGapWaitNanos
        self.nackRetryNanos = nackRetryNanos
        self.discontinuitySilenceNanos = discontinuitySilenceNanos
        self.maximumBufferedPacketsPerStream = maximumBufferedPacketsPerStream
    }

    var queuedPacketCount: Int {
        streams.values.reduce(0) { $0 + $1.pending.count }
    }

    var nextDeadlineNanos: UInt64? {
        streams.values.compactMap { state in
            guard state.started else { return state.startupDeadlineNanos }
            return [state.gapDeadlineNanos, state.nextNACKDeadlineNanos]
                .compactMap { $0 }
                .min()
        }.min()
    }

    mutating func insert(
        packet: Data,
        ssrc: UInt32,
        sequence: UInt16,
        nowNanos: UInt64
    ) -> Result {
        var result = flushExpiredRaw(nowNanos: nowNanos)
        nextOrdinal &+= 1

        var state = streams[ssrc] ?? StreamState(
            firstSequence: sequence,
            startupDeadlineNanos: nowNanos &+ startupHoldNanos,
            lastAcceptedArrivalNanos: nowNanos)

        if state.pending[sequence] != nil {
            result.duplicateOrLatePacketCount += 1
            streams[ssrc] = state
            return finalizeCompoundGapHold(result)
        }

        var interruptionGapPacketCount: Int?
        if state.started, let next = state.nextSequence {
            let forward = sequence &- next
            let followedLongSilence = nowNanos &- state.lastAcceptedArrivalNanos
                >= discontinuitySilenceNanos
            if forward != 0 && (state.interruptionPending || followedLongSilence) {
                // After app suspension or a genuine media outage, more than
                // half of the 16-bit sequence space can pass. That is a known
                // forward discontinuity, not a permanently "late" packet.
                // Drop stale buffered fragments and report the exact modulo
                // distance immediately instead of waiting for impossible NACKs.
                interruptionGapPacketCount = Int(forward)
                state.pending.removeAll(keepingCapacity: true)
                state.nearestFutureSequence = nil
                state.gapDeadlineNanos = nil
                state.nextNACKDeadlineNanos = nil
                state.activeFrameTimestamp = nil
                state.activeFrameReceivedPacketCount = 0
                state.activeFrameExpectedPacketCount = nil
                state.activeFrameSequenceNumber = nil
            } else if forward >= 0x8000 {
                result.duplicateOrLatePacketCount += 1
                MediaTrace.late(ssrc: ssrc, sequence: sequence, nowNanos: nowNanos) // MEDIATRACE
                streams[ssrc] = state
                return finalizeCompoundGapHold(result)
            }
        }

        state.interruptionPending = false
        state.lastAcceptedArrivalNanos = nowNanos
        state.pending[sequence] = BufferedPacket(
            data: packet,
            arrivalNanos: nowNanos,
            ordinal: nextOrdinal)
        if state.started, let next = state.nextSequence, sequence != next {
            let distance = sequence &- next
            if distance < 0x8000 {
                if let nearest = state.nearestFutureSequence {
                    if distance < (nearest &- next) {
                        state.nearestFutureSequence = sequence
                    }
                } else {
                    state.nearestFutureSequence = sequence
                }
            }
        }
        if let missingPacketCount = interruptionGapPacketCount {
            let frame = estimateDamagedFrame(
                state: state,
                nearestSequence: sequence,
                missingPacketCount: missingPacketCount)
            result.gaps.append(Gap(
                ssrc: ssrc,
                missingPacketCount: missingPacketCount,
                frameRTPTimestamp: frame.timestamp,
                estimatedFramePacketCount: frame.packetCount,
                frameSequenceNumber: frame.sequenceNumber))
            state.nextSequence = sequence
            drain(
                &state,
                ssrc: ssrc,
                nowNanos: nowNanos,
                forceGap: false,
                into: &result)
            streams[ssrc] = state
            return finalizeCompoundGapHold(result)
        }
        if state.pending.count >= maximumBufferedPacketsPerStream {
            if !state.started { start(&state) }
            drain(&state, ssrc: ssrc, nowNanos: nowNanos, forceGap: true, into: &result)
        } else if state.started {
            drain(&state, ssrc: ssrc, nowNanos: nowNanos, forceGap: false, into: &result)
        }
        streams[ssrc] = state
        return finalizeCompoundGapHold(result)
    }

    mutating func flushExpired(nowNanos: UInt64) -> Result {
        finalizeCompoundGapHold(flushExpiredRaw(nowNanos: nowNanos))
    }

    private mutating func flushExpiredRaw(nowNanos: UInt64) -> Result {
        var result = Result()

        for ssrc in Array(streams.keys) {
            guard var state = streams[ssrc] else { continue }
            if !state.started, nowNanos >= state.startupDeadlineNanos {
                start(&state)
            }

            var streamResult = Result()
            let forceGap = state.gapDeadlineNanos.map { nowNanos >= $0 } ?? false
            drain(&state, ssrc: ssrc, nowNanos: nowNanos, forceGap: forceGap, into: &streamResult)

            result.merge(streamResult)
            streams[ssrc] = state
        }
        return result
    }

    mutating func reset() {
        streams.removeAll(keepingCapacity: false)
        compoundGapHeldPackets.removeAll(keepingCapacity: false)
        nextOrdinal = 0
        nearestFutureScanCount = 0
    }

    /// Mark a known application/media interruption. Pending pre-suspension
    /// fragments cannot complete after foregrounding, but retain the expected
    /// sequence so the first new packet yields a real measured gap.
    mutating func markMediaInterruption() {
        for ssrc in Array(streams.keys) {
            guard var state = streams[ssrc] else { continue }
            state.pending.removeAll(keepingCapacity: true)
            state.nearestFutureSequence = nil
            state.gapDeadlineNanos = nil
            state.nextNACKDeadlineNanos = nil
            state.interruptionPending = true
            streams[ssrc] = state
        }
    }

    private func start(_ state: inout StreamState) {
        guard !state.started, !state.pending.isEmpty else { return }
        let reference = state.firstSequence
        let earliest = state.pending.keys.min { lhs, rhs in
            Self.signedDistance(lhs, from: reference) < Self.signedDistance(rhs, from: reference)
        }!
        state.started = true
        state.nextSequence = earliest
        state.nearestFutureSequence = nil
    }

    private mutating func drain(
        _ state: inout StreamState,
        ssrc: UInt32,
        nowNanos: UInt64,
        forceGap: Bool,
        into result: inout Result
    ) {
        guard state.started, var next = state.nextSequence else { return }
        var shouldForceGap = forceGap

        while true {
            if let buffered = state.pending.removeValue(forKey: next) {
                if state.nearestFutureSequence == next {
                    state.nearestFutureSequence = nil
                }
                result.released.append((ssrc, buffered.ordinal, buffered.data))
                noteReleasedFramePacket(buffered.data, state: &state)
                next &+= 1
                state.nextSequence = next
                state.gapDeadlineNanos = nil
                state.nextNACKDeadlineNanos = nil
                shouldForceGap = false
                continue
            }

            let cachedNearest = state.nearestFutureSequence.flatMap { candidate -> UInt16? in
                let distance = candidate &- next
                guard distance != 0, distance < 0x8000,
                      state.pending[candidate] != nil else { return nil }
                return candidate
            }
            let nearest = cachedNearest ?? nearestFutureSequence(
                to: next,
                in: state.pending)
            state.nearestFutureSequence = nearest
            guard let nearest else {
                state.nearestFutureSequence = nil
                state.gapDeadlineNanos = nil
                state.nextNACKDeadlineNanos = nil
                break
            }

            let missing = Int(nearest &- next)
            if shouldForceGap || state.pending.count >= maximumBufferedPacketsPerStream {
                let frame = estimateDamagedFrame(
                    state: state,
                    nearestSequence: nearest,
                    missingPacketCount: missing)
                result.gaps.append(Gap(
                    ssrc: ssrc,
                    missingPacketCount: missing,
                    frameRTPTimestamp: frame.timestamp,
                    estimatedFramePacketCount: frame.packetCount,
                    frameSequenceNumber: frame.sequenceNumber))
                MediaTrace.gaveUp(ssrc: ssrc, first: next, count: missing, nowNanos: nowNanos) // MEDIATRACE
                next = nearest
                state.nextSequence = nearest
                state.gapDeadlineNanos = nil
                state.nextNACKDeadlineNanos = nil
                shouldForceGap = false
                continue
            }

            if state.gapDeadlineNanos == nil {
                let oldestArrival = state.pending.values.map(\.arrivalNanos).min() ?? nowNanos
                state.gapDeadlineNanos = oldestArrival &+ maximumGapWaitNanos
                state.nextNACKDeadlineNanos = nowNanos
            }
            if let nackDeadline = state.nextNACKDeadlineNanos,
               nowNanos >= nackDeadline {
                // RFC 4585 Generic NACK can describe many holes, but cap one
                // request to a bounded window. A pathological jump must not
                // allocate tens of thousands of sequence numbers.
                let requestCount = min(missing, 256)
                let sequences = (0..<requestCount).map { next &+ UInt16($0) }
                result.retransmissionRequests.append(.init(
                    ssrc: ssrc,
                    missingSequences: sequences))
                state.nextNACKDeadlineNanos = nowNanos &+ nackRetryNanos
            }
            break
        }
    }

    private mutating func nearestFutureSequence(
        to sequence: UInt16,
        in pending: [UInt16: BufferedPacket]
    ) -> UInt16? {
        nearestFutureScanCount &+= 1
        return pending.keys
            .filter {
                let distance = $0 &- sequence
                return distance != 0 && distance < 0x8000
            }
            .min { ($0 &- sequence) < ($1 &- sequence) }
    }

    /// Keep every band at the same pre-loss decode point while NACK has a
    /// chance to repair a sequence hole. When repair succeeds, the recovered
    /// stream is emitted first so its missing DON reaches the decoder before
    /// sibling pictures accumulated behind it. When loss is confirmed, the
    /// same ordering makes VideoStreamManager observe and gate the sequence
    /// jump before any held sibling-band picture can be decoded.
    private mutating func finalizeCompoundGapHold(_ input: Result) -> Result {
        let hasPendingGap = streams.values.contains { $0.gapDeadlineNanos != nil }
        // Normal media never pays for packet materialization or array copies.
        // The holding path is cold and exists only for an observed RTP hole.
        guard hasPendingGap || !compoundGapHeldPackets.isEmpty else { return input }

        var result = input
        let packets = result.packets
        result.released.removeAll(keepingCapacity: false)
        if hasPendingGap {
            compoundGapHeldPackets.append(contentsOf: packets)
            result.preorderedPackets = []
            return result
        }

        result.preorderedPackets = Self.releaseOrder(
            released: packets,
            held: compoundGapHeldPackets)
        compoundGapHeldPackets.removeAll(keepingCapacity: true)
        return result
    }

    /// This function orders the packets released when a hole closes. The
    /// newly released packets go before the held packets of sibling streams,
    /// so a repaired band unblocks first. Within one SSRC, the held packets
    /// came earlier in sequence and go first: a single-stream H.264 picture
    /// otherwise reaches the depacketizer out of order after every hole.
    static func releaseOrder(released: [Data], held: [Data]) -> [Data] {
        guard !held.isEmpty else { return released }
        var heldBySSRC: [UInt32: [Data]] = [:]
        var heldSSRCOrder: [UInt32] = []
        for packet in held {
            let ssrc = rtpSSRC(packet) ?? 0
            if heldBySSRC[ssrc] == nil { heldSSRCOrder.append(ssrc) }
            heldBySSRC[ssrc, default: []].append(packet)
        }
        var ordered: [Data] = []
        ordered.reserveCapacity(released.count + held.count)
        for packet in released {
            if let ssrc = rtpSSRC(packet), let earlier = heldBySSRC.removeValue(forKey: ssrc) {
                ordered.append(contentsOf: earlier)
            }
            ordered.append(packet)
        }
        for ssrc in heldSSRCOrder {
            if let remaining = heldBySSRC[ssrc] { ordered.append(contentsOf: remaining) }
        }
        return ordered
    }

    private static func rtpSSRC(_ packet: Data) -> UInt32? {
        guard packet.count >= 12 else { return nil }
        let base = packet.startIndex
        return UInt32(packet[base + 8]) << 24 | UInt32(packet[base + 9]) << 16
            | UInt32(packet[base + 10]) << 8 | UInt32(packet[base + 11])
    }

    private struct RTPFrameBoundary {
        let timestamp: UInt32
        let marker: Bool
        let expectedPacketCount: Int?
        let sequenceNumber: UInt16?
    }

    /// Read only standard RTP fields. The full RTP parser remains in the
    /// rendering layer; loss accounting needs no HEVC payload bytes.
    private func frameBoundary(in packet: Data) -> RTPFrameBoundary? {
        guard packet.count >= 12 else { return nil }
        let base = packet.startIndex
        guard packet[base] >> 6 == 2 else { return nil }
        let timestamp = UInt32(packet[base + 4]) << 24
            | UInt32(packet[base + 5]) << 16
            | UInt32(packet[base + 6]) << 8
            | UInt32(packet[base + 7])
        let mediaControl = appleMediaRTPMediaControlInfo(packet)
        return RTPFrameBoundary(
            timestamp: timestamp,
            marker: packet[base + 1] & 0x80 != 0,
            expectedPacketCount: mediaControl?.totalPacketsPerFrame.map(Int.init),
            sequenceNumber: mediaControl?.frameSequenceNumber)
    }

    private func noteReleasedFramePacket(
        _ packet: Data,
        state: inout StreamState
    ) {
        guard let boundary = frameBoundary(in: packet) else { return }
        let changedFrame = state.activeFrameTimestamp != boundary.timestamp
            || (state.activeFrameSequenceNumber != nil
                && boundary.sequenceNumber != nil
                && state.activeFrameSequenceNumber != boundary.sequenceNumber)
        if changedFrame {
            state.activeFrameTimestamp = boundary.timestamp
            state.activeFrameReceivedPacketCount = 0
            state.activeFrameExpectedPacketCount = boundary.expectedPacketCount
            state.activeFrameSequenceNumber = boundary.sequenceNumber
        } else {
            state.activeFrameExpectedPacketCount = boundary.expectedPacketCount
                ?? state.activeFrameExpectedPacketCount
            state.activeFrameSequenceNumber = boundary.sequenceNumber
                ?? state.activeFrameSequenceNumber
        }
        state.activeFrameReceivedPacketCount += 1
        if boundary.marker {
            state.activeFrameTimestamp = nil
            state.activeFrameReceivedPacketCount = 0
            state.activeFrameExpectedPacketCount = nil
            state.activeFrameSequenceNumber = nil
        }
    }

    /// Use Apple's advertised packets-per-frame value when present. Standard
    /// RTP marker/timestamp accounting remains the fallback for peers that omit
    /// the version-2 frame extension.
    private func estimateDamagedFrame(
        state: StreamState,
        nearestSequence: UInt16,
        missingPacketCount: Int
    ) -> (timestamp: UInt32, packetCount: Int, sequenceNumber: UInt16?) {
        let nearestBoundary = state.pending[nearestSequence]
            .flatMap { frameBoundary(in: $0.data) }
        let timestamp = state.activeFrameTimestamp
            ?? nearestBoundary?.timestamp
            ?? 0
        let exactPacketCount = state.activeFrameExpectedPacketCount
            ?? nearestBoundary?.expectedPacketCount
        let frameSequenceNumber = state.activeFrameSequenceNumber
            ?? nearestBoundary?.sequenceNumber
        var received = state.activeFrameTimestamp == nil
            ? 0
            : state.activeFrameReceivedPacketCount
        var sequence = nearestSequence

        while let buffered = state.pending[sequence],
              let boundary = frameBoundary(in: buffered.data) {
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
