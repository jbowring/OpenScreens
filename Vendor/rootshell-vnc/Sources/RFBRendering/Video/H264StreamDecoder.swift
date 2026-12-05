import CoreMedia
import CoreVideo
import Foundation
import RFBProtocol
import VideoToolbox

// A High Performance Mac sends H.264 instead of HEVC when the viewer's offer
// lists only RTP payload type 123. The stream is one picture of the whole
// display per access unit, packetized as RFC 6184 describes, with one
// exception: the Mac sends no parameter sets as NAL units of their own. At
// each keyframe the Mac sends a NAL unit of type 18 instead, which carries an
// MP4 `avc1` sample description, and the `avcC` box in the description
// contains the sequence and picture parameter sets.
//
// VideoToolbox returns pictures in decoding order, so the decoder needs no
// rewrite of the sequence parameter set to avoid reordering delay.

/// This class turns Apple's H.264 RTP packets back into access units.
final class H264Depacketizer {
    /// The result of one packet.
    struct Output {
        var parameterSets: (sps: Data, pps: Data)?
        var accessUnits: [AccessUnit] = []
        var lostPackets = false
        /// This flag is true when the packet starts a stream with a new SSRC.
        var streamRestarted = false
    }

    /// One picture's NAL units, in order, without start codes.
    struct AccessUnit {
        var nalUnits: [Data]
        var timestamp: UInt32
        var isKeyframe: Bool {
            nalUnits.contains { nal in
                guard let first = nal.first else { return false }
                return first & 0x1f == H264NALType.idr
            }
        }
    }

    private var currentNALUnits: [Data] = []
    private var currentTimestamp: UInt32?
    private var currentIsDamaged = false
    private var fragment: Data?
    private var lastSequenceNumber: UInt16?
    private var latestSPS: Data?
    private var latestPPS: Data?
    /// The next sequence number expected, once the first packet has come.
    ///
    /// The transport's jitter buffer puts packets back in sequence order and
    /// waits a short time for each missing one. A packet that is still
    /// missing here is lost, because a Mac never sends a packet again.
    private var expectedSequenceNumber: UInt16?
    private var currentSSRC: UInt32?

    func reset() {
        expectedSequenceNumber = nil
        currentSSRC = nil
        currentNALUnits.removeAll()
        currentTimestamp = nil
        currentIsDamaged = false
        fragment = nil
        lastSequenceNumber = nil
        latestSPS = nil
        latestPPS = nil
    }

    /// This method takes one packet in sequence order and returns what the
    /// packet completes. A gap in the sequence marks the current picture
    /// damaged. A packet older than the expected one is a duplicate or came
    /// too late, and the method ignores it.
    func feed(_ packet: RTPDemuxer.RTPPacket) -> Output {
        // A new media generation sends a new SSRC with unrelated sequence
        // numbers. Without this reset, a new stream that starts below the
        // old sequence number would look late until it caught up.
        var restarted = false
        if let currentSSRC, currentSSRC != packet.ssrc {
            reset()
            restarted = true
        }
        currentSSRC = packet.ssrc
        var output = feedInStream(packet)
        output.streamRestarted = restarted
        return output
    }

    private func feedInStream(_ packet: RTPDemuxer.RTPPacket) -> Output {
        if let expected = expectedSequenceNumber,
           Int16(bitPattern: packet.sequenceNumber &- expected) < 0 {
            MediaTrace.count("6.h264.latePacketsDropped") // MEDIATRACE
            return Output()
        }
        expectedSequenceNumber = packet.sequenceNumber &+ 1
        return process(packet)
    }

    /// This method processes one packet in sequence order.
    private func process(_ packet: RTPDemuxer.RTPPacket) -> Output {
        var output = Output()
        MediaTrace.first(80, "6.h264.packet", "seq=\(packet.sequenceNumber) ts=\(packet.timestamp) m=\(packet.marker) len=\(packet.payload.count) nal=\(packet.payload.first.map { $0 & 0x1f } ?? 255) fu=\(packet.payload.count > 1 && packet.payload.first.map { $0 & 0x1f } == 28 ? "s\(packet.payload[packet.payload.startIndex + 1] >> 7)e\((packet.payload[packet.payload.startIndex + 1] >> 6) & 1)t\(packet.payload[packet.payload.startIndex + 1] & 0x1f)" : "-") head=\(MediaTrace.hex(packet.payload, limit: 8))") // MEDIATRACE

        if let last = lastSequenceNumber, packet.sequenceNumber != last &+ 1 {
            MediaTrace.count("6.h264.seqGaps"); MediaTrace.first(20, "6.h264.gap", "expected=\(last &+ 1) got=\(packet.sequenceNumber)") // MEDIATRACE
            output.lostPackets = true
            currentIsDamaged = true
            fragment = nil
        }
        lastSequenceNumber = packet.sequenceNumber

        // A new timestamp starts a new picture. The picture before it ends
        // here if no packet with the marker bit ended it.
        if let timestamp = currentTimestamp, timestamp != packet.timestamp,
           let finished = finishAccessUnit() {
            output.accessUnits.append(finished)
        }
        currentTimestamp = packet.timestamp

        output.parameterSets = parse(packet.payload)

        if packet.marker, let finished = finishAccessUnit() {
            output.accessUnits.append(finished)
        }
        return output
    }

    private func finishAccessUnit() -> AccessUnit? {
        defer {
            currentNALUnits.removeAll()
            currentTimestamp = nil
            currentIsDamaged = false
            fragment = nil
        }
        if currentIsDamaged { MediaTrace.count("6.h264.unitsDroppedDamaged") } // MEDIATRACE
        guard !currentIsDamaged, !currentNALUnits.isEmpty, let timestamp = currentTimestamp else {
            return nil
        }
        return AccessUnit(nalUnits: currentNALUnits, timestamp: timestamp)
    }

    /// This method parses one RTP payload and returns new parameter sets, if
    /// the payload carried any.
    private func parse(_ payload: Data) -> (sps: Data, pps: Data)? {
        guard let first = payload.first else { return nil }
        let bytes = [UInt8](payload)
        switch first & 0x1f {
        case H264NALType.stapA:
            var parameterSets: (sps: Data, pps: Data)?
            var at = 1
            while at + 2 <= bytes.count {
                let size = Int(bytes[at]) << 8 | Int(bytes[at + 1])
                at += 2
                guard size > 0, at + size <= bytes.count else { break }
                if let sets = take(Data(bytes[at..<at + size])) {
                    parameterSets = sets
                }
                at += size
            }
            return parameterSets
        case H264NALType.fuA:
            guard bytes.count >= 2 else { return nil }
            let indicator = bytes[0]
            let header = bytes[1]
            let isStart = header & 0x80 != 0
            let isEnd = header & 0x40 != 0
            if isStart {
                var nal = Data([(indicator & 0xe0) | (header & 0x1f)])
                nal.append(contentsOf: bytes[2...])
                fragment = nal
            } else if fragment != nil {
                fragment?.append(contentsOf: bytes[2...])
            } else {
                // The start of the unit was lost.
                currentIsDamaged = true
                return nil
            }
            if isEnd, let nal = fragment {
                fragment = nil
                return take(nal)
            }
            return nil
        default:
            return take(payload)
        }
    }

    /// This method adds one whole NAL unit to the current picture, or reads
    /// parameter sets from it.
    private func take(_ nal: Data) -> (sps: Data, pps: Data)? {
        guard let first = nal.first else { return nil }
        switch first & 0x1f {
        case H264NALType.appleDescription:
            guard let sets = Self.parameterSets(inSampleDescription: nal) else { return nil }
            latestSPS = sets.sps
            latestPPS = sets.pps
            return sets
        case H264NALType.sps:
            latestSPS = nal
        case H264NALType.pps:
            latestPPS = nal
        case 1...5:
            currentNALUnits.append(nal)
            return nil
        default:
            return nil
        }
        if let sps = latestSPS, let pps = latestPPS {
            return (sps, pps)
        }
        return nil
    }

    /// This function reads the first SPS and PPS from the `avcC` box in an
    /// MP4 sample description (ISO/IEC 14496-15 5.3.3.1).
    static func parameterSets(inSampleDescription description: Data) -> (sps: Data, pps: Data)? {
        let bytes = [UInt8](description)
        let name: [UInt8] = Array("avcC".utf8)
        guard bytes.count > 4,
              let boxStart = (0...(bytes.count - 4)).first(where: { Array(bytes[$0..<$0 + 4]) == name })
        else { return nil }
        let record = Array(bytes[(boxStart + 4)...])
        // The record starts with version, profile, compatibility, level and
        // length size. A count in five bits precedes the SPS list, and a
        // count in eight bits precedes the PPS list.
        var at = 5
        var lists: [[Data]] = []
        for mask: UInt8 in [0x1f, 0xff] {
            guard at < record.count else { return nil }
            let count = Int(record[at] & mask)
            at += 1
            var list: [Data] = []
            for _ in 0..<count {
                guard at + 2 <= record.count else { return nil }
                let size = Int(record[at]) << 8 | Int(record[at + 1])
                at += 2
                guard size > 0, at + size <= record.count else { return nil }
                list.append(Data(record[at..<at + size]))
                at += size
            }
            lists.append(list)
        }
        guard let sps = lists[0].first, let pps = lists[1].first else { return nil }
        return (sps, pps)
    }
}

enum H264NALType {
    static let idr: UInt8 = 5
    static let sps: UInt8 = 7
    static let pps: UInt8 = 8
    static let appleDescription: UInt8 = 18
    static let stapA: UInt8 = 24
    static let fuA: UInt8 = 28
}

/// This class decodes Apple's H.264 screen stream with VideoToolbox.
///
/// The class is not thread-safe. The owner calls ``feed(_:)`` from one queue.
final class H264StreamDecoder: @unchecked Sendable {
    typealias FrameCallback = @Sendable (CVPixelBuffer, UInt32, VideoFrameTiming) -> Void

    private let depacketizer = H264Depacketizer()
    private let frameCallback: FrameCallback
    private let onLoss: @Sendable (UInt32?) -> Void
    private let onGeometry: (Int, Int) -> Void
    private let log = VNCLogger(category: "H264Decoder")

    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var currentSPS: Data?
    private var currentPPS: Data?
    private var awaitingKeyframe = true
    /// This limiter is set while the session keeps fewer reference pictures
    /// than the stream declares.
    private var referenceLimiter: H264ReferenceLimiter?
    /// This flag is true when the limiter cannot rewrite the current stream,
    /// so only a decoder that keeps every reference picture is correct.
    private var needsEveryReference = false
    /// The time the hardware decoder was first found busy, while it still is.
    private var hardwareUnavailableSinceNanos: UInt64?
    /// This flag is true while the session decodes in software.
    private var usingSoftwareDecoder = false
    private var lastHardwareRetryNanos: UInt64 = 0
    /// VideoToolbox takes a few seconds to release the hardware decoder of a
    /// session that was shut down. The decoder waits this long for it before
    /// it decodes in software, and retries hardware at keyframes meanwhile.
    static let hardwareWaitNanos: UInt64 = 5_000_000_000
    static let hardwareRetryIntervalNanos: UInt64 = 2_000_000_000
    private var frameIndex: Int64 = 0
    private var lastKeyframeRequestNanos: UInt64 = 0
    private let failureLock = NSLock()
    private var decodeFailed = false

    init(
        frameCallback: @escaping FrameCallback,
        onLoss: @escaping @Sendable (UInt32?) -> Void,
        onGeometry: @escaping (Int, Int) -> Void
    ) {
        self.frameCallback = frameCallback
        self.onLoss = onLoss
        self.onGeometry = onGeometry
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        depacketizer.reset()
    }

    /// This method takes one RTP packet with payload type 123 and returns the
    /// number of pictures sent to the decoder.
    @discardableResult
    func feed(_ packet: RTPDemuxer.RTPPacket) -> Int {
        let output = depacketizer.feed(packet)
        if output.streamRestarted {
            log.info("H.264 stream changed SSRC; waiting for a keyframe")
            awaitingKeyframe = true
        }
        MediaTrace.count("6.h264.packets"); MediaTrace.count("6.h264.units", by: output.accessUnits.count); MediaTrace.count("6.h264.keyframes", by: output.accessUnits.filter(\.isKeyframe).count) // MEDIATRACE
        if output.parameterSets != nil { MediaTrace.log("h264 parameter sets seq=\(packet.sequenceNumber)") } // MEDIATRACE

        failureLock.lock()
        let failed = decodeFailed
        decodeFailed = false
        failureLock.unlock()

        if failed {
            if !awaitingKeyframe {
                log.info("H.264 decode failed; waiting for a keyframe")
            }
            awaitingKeyframe = true
            requestKeyframe(ssrc: packet.ssrc, newLoss: true)
        } else if output.lostPackets {
            // The depacketizer drops the damaged picture. Decoding goes on
            // with the pictures after it: they show stale content where the
            // lost picture changed the screen, until the keyframe requested
            // here replaces it. Waiting for that keyframe instead would
            // freeze the picture for a second or more.
            requestKeyframe(ssrc: packet.ssrc, newLoss: true)
        } else if awaitingKeyframe, formatDescription != nil {
            // The request is repeated while no keyframe has come.
            requestKeyframe(ssrc: packet.ssrc)
        }

        if let sets = output.parameterSets {
            configure(sps: sets.sps, pps: sets.pps)
        }

        var decodedCount = 0
        for unit in output.accessUnits {
            if awaitingKeyframe {
                guard unit.isKeyframe else {
                    MediaTrace.count("6.h264.skippedAwaitingKeyframe") // MEDIATRACE
                    continue
                }
                awaitingKeyframe = false
            }
            guard let session, let formatDescription else {
                awaitingKeyframe = true
                continue
            }
            var unit = unit
            switch referenceLimiter?.process(unit.nalUnits) {
            case nil:
                break
            case .ready(let nalUnits):
                unit.nalUnits = nalUnits
            case .referenceDropped:
                log.info("H.264 picture refers to one the decoder no longer keeps; waiting for a keyframe")
                awaitingKeyframe = true
                requestKeyframe(ssrc: packet.ssrc, newLoss: true)
                continue
            case .unsupported:
                log.warning("H.264 references cannot be reduced; decoding in software")
                decodeInSoftwareWithEveryReference()
                requestKeyframe(ssrc: packet.ssrc, newLoss: true)
                continue
            }
            if decode(unit, ssrc: packet.ssrc, session: session, format: formatDescription) {
                decodedCount += 1
                MediaTrace.count("7.vt.submitted") // MEDIATRACE
            }
        }
        return decodedCount
    }

    /// This method asks the sender for a keyframe. A new loss is always
    /// reported, also within a second of the last request: a loss right
    /// after a keyframe needs another keyframe, and the transport repeats
    /// the request until one arrives. A repeat while the decoder waits for
    /// a keyframe goes out at most once a second.
    private func requestKeyframe(ssrc: UInt32, newLoss: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard newLoss || now &- lastKeyframeRequestNanos >= 1_000_000_000
                || lastKeyframeRequestNanos == 0 else {
            return
        }
        lastKeyframeRequestNanos = now
        MediaTrace.count("6.h264.keyframeRequests") // MEDIATRACE
        onLoss(ssrc)
    }


    private func configure(sps: Data, pps: Data) {
        let now = DispatchTime.now().uptimeNanoseconds
        let retryHardware = usingSoftwareDecoder
            && now &- lastHardwareRetryNanos >= Self.hardwareRetryIntervalNanos
        guard sps != currentSPS || pps != currentPPS || session == nil || retryHardware else { return }

        var newFormat: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBuffer in
            pps.withUnsafeBytes { ppsBuffer in
                let pointers = [
                    spsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                ]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat)
            }
        }
        guard status == noErr, let newFormat else {
            log.warning("Failed to read the H.264 parameter sets: \(status)")
            return
        }
        if sps != currentSPS || pps != currentPPS { needsEveryReference = false }
        currentSPS = sps
        currentPPS = pps

        if retryHardware, let session,
           VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            // The stream is the same; only the decoder may change. The
            // software session stays until a hardware one exists.
            lastHardwareRetryNanos = now
            if let hardware = makeSession(format: newFormat, requireHardware: true) {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
                VTDecompressionSessionInvalidate(session)
                self.session = hardware
                usingSoftwareDecoder = false
                awaitingKeyframe = true
                log.info("H.264 decoding moved from software to hardware")
            }
            formatDescription = newFormat
            return
        } else if let session, referenceLimiter == nil,
                  VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            formatDescription = newFormat
        } else {
            if let session {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
                VTDecompressionSessionInvalidate(session)
                self.session = nil
            }
            formatDescription = newFormat
            createSession(format: newFormat)
            awaitingKeyframe = true
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
        log.info("H.264 stream \(dimensions.width)x\(dimensions.height) \(Self.describeProfile(sps: sps))")
        onGeometry(Int(dimensions.width), Int(dimensions.height))
    }

    /// This function names the profile and level in a sequence parameter set,
    /// and the chroma format for the high profiles that carry one.
    static func describeProfile(sps: Data) -> String {
        let bytes = [UInt8](sps)
        guard bytes.count >= 4 else { return "profile=?" }
        let profile = bytes[1]
        var text = "profile=\(profile) constraints=0x\(String(bytes[2], radix: 16)) level=\(bytes[3])"
        // In the high profiles, chroma_format_idc is the second Exp-Golomb
        // value after the level: seq_parameter_set_id, then chroma_format_idc.
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            var reader = ExpGolombReader(bytes: Array(bytes.dropFirst(4)))
            if reader.readUE() != nil, let chroma = reader.readUE() {
                text += " chroma=\(["4:0:0", "4:2:0", "4:2:2", "4:4:4"][min(Int(chroma), 3)])"
            }
        }
        return text
    }

    /// This method creates the session for a new format. It requires the
    /// hardware decoder. While the hardware is busy it leaves no session, so
    /// the next keyframe's parameter sets try again, and it decodes in
    /// software only after `hardwareWaitNanos`.
    private func createSession(format: CMVideoFormatDescription) {
        let now = DispatchTime.now().uptimeNanoseconds
        referenceLimiter = nil
        if let hardware = makeSession(format: format, requireHardware: true) {
            session = hardware
            usingSoftwareDecoder = false
            hardwareUnavailableSinceNanos = nil
            return
        }
        if !needsEveryReference,
           let (hardware, reduced, count, limiter) = makeSessionWithFewerReferenceFrames() {
            session = hardware
            referenceLimiter = limiter
            formatDescription = reduced
            usingSoftwareDecoder = false
            hardwareUnavailableSinceNanos = nil
            log.info("H.264 hardware decoder accepts the stream with \(count) reference frames declared")
            return
        }
        let since = hardwareUnavailableSinceNanos ?? now
        hardwareUnavailableSinceNanos = since
        guard now &- since >= Self.hardwareWaitNanos else {
            log.info("Hardware H.264 decoder busy; trying again at the next keyframe")
            return
        }
        log.warning("No hardware H.264 decoder for \((now &- since) / 1_000_000) ms; decoding in software")
        session = makeSession(format: format, requireHardware: false)
        usingSoftwareDecoder = session != nil
        lastHardwareRetryNanos = now
        hardwareUnavailableSinceNanos = nil
    }

    /// This method retries the hardware decoder with fewer reference frames
    /// declared. A Mac's encoder declares 12 at a Retina size. An Intel
    /// Mac's decoder takes at most 10 at any size, and refuses more as if it
    /// were busy. The encoder uses all 12, so a smaller declared count is
    /// correct only for pictures that the returned limiter has rewritten. The
    /// method returns the session, the format to decode with, the count
    /// declared and the limiter, or nil.
    private func makeSessionWithFewerReferenceFrames()
        -> (VTDecompressionSession, CMVideoFormatDescription, Int, H264ReferenceLimiter)? {
        guard let sps = currentSPS, let pps = currentPPS,
              let declared = Self.referenceFrameCount(sps: sps), declared > 1 else { return nil }
        for count in stride(from: declared - 1, through: 1, by: -1) {
            guard let limiter = H264ReferenceLimiter(sps: sps, pps: pps, referenceCount: count),
                  let reduced = Self.sps(sps, declaringReferenceFrames: count),
                  let format = Self.makeFormat(sps: reduced, pps: pps),
                  let hardware = makeSession(format: format, requireHardware: true) else { continue }
            return (hardware, format, count, limiter)
        }
        return nil
    }

    /// This method replaces the session with one that keeps every reference
    /// picture that the stream declares.
    private func decodeInSoftwareWithEveryReference() {
        awaitingKeyframe = true
        needsEveryReference = true
        referenceLimiter = nil
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        guard let sps = currentSPS, let pps = currentPPS,
              let format = Self.makeFormat(sps: sps, pps: pps) else { return }
        formatDescription = format
        session = makeSession(format: format, requireHardware: false)
        usingSoftwareDecoder = session != nil
        lastHardwareRetryNanos = DispatchTime.now().uptimeNanoseconds
    }

    static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var format: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBuffer in
            pps.withUnsafeBytes { ppsBuffer in
                let pointers = [
                    spsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                ]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        }
        return status == noErr ? format : nil
    }

    /// This function returns the max_num_ref_frames of a sequence parameter
    /// set, or nil if the set is one this parser does not read.
    static func referenceFrameCount(sps: Data) -> Int? {
        guard let (bits, offset) = referenceFrameField(sps: sps) else { return nil }
        var reader = BitString(bits: bits, position: offset)
        return reader.readUE()
    }

    /// This function returns `sps` with max_num_ref_frames set to `count`.
    static func sps(_ sps: Data, declaringReferenceFrames count: Int) -> Data? {
        guard count >= 0, let (bits, offset) = referenceFrameField(sps: sps) else { return nil }
        var reader = BitString(bits: bits, position: offset)
        guard reader.readUE() != nil else { return nil }
        var rest = Array(bits[reader.position...])
        // The trailing stop bit and the zero padding are rebuilt after the change.
        while rest.last == false { rest.removeLast() }
        guard rest.last == true else { return nil }
        rest.removeLast()
        var out = Array(bits[..<offset]) + BitString.ue(count) + rest + [true]
        while out.count % 8 != 0 { out.append(false) }
        var bytes = [UInt8](repeating: 0, count: out.count / 8)
        for (index, bit) in out.enumerated() where bit {
            bytes[index / 8] |= 0x80 >> UInt8(index % 8)
        }
        return Data(addingEmulationPrevention(bytes))
    }

    /// This function returns the bits of `sps`, emulation prevention bytes
    /// removed, and where max_num_ref_frames starts in them.
    private static func referenceFrameField(sps: Data) -> ([Bool], Int)? {
        let bytes = removingEmulationPrevention([UInt8](sps))
        guard bytes.count >= 5 else { return nil }
        var bits: [Bool] = []
        bits.reserveCapacity(bytes.count * 8)
        for byte in bytes { for shift in (0..<8).reversed() { bits.append(byte >> UInt8(shift) & 1 == 1) } }
        // The NAL header, profile_idc, the constraint flags and level_idc.
        var reader = BitString(bits: bits, position: 32)
        let profile = bytes[1]
        guard reader.readUE() != nil else { return nil }
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = reader.readUE() else { return nil }
            if chroma == 3 { guard reader.readBit() != nil else { return nil } }
            guard reader.readUE() != nil, reader.readUE() != nil,
                  reader.readBit() != nil, let scaling = reader.readBit(), !scaling else { return nil }
        }
        guard reader.readUE() != nil, let orderType = reader.readUE() else { return nil }
        if orderType == 0 {
            guard reader.readUE() != nil else { return nil }
        } else if orderType == 1 {
            guard reader.readBit() != nil, reader.readUE() != nil, reader.readUE() != nil,
                  let cycle = reader.readUE(), cycle < 256 else { return nil }
            for _ in 0..<cycle { guard reader.readUE() != nil else { return nil } }
        }
        return (bits, reader.position)
    }

    private static func removingEmulationPrevention(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var zeros = 0
        for byte in bytes {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    private static func addingEmulationPrevention(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var zeros = 0
        for byte in bytes {
            if zeros >= 2, byte <= 3 { out.append(3); zeros = 0 }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    private func makeSession(format: CMVideoFormatDescription, requireHardware: Bool) -> VTDecompressionSession? {
        // The single-tile renderer shows NV12 as the decoder made it. NV12 is
        // also the native output of Intel's and Apple's H.264 hardware, so
        // the request costs no conversion.
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let specification: [String: Any] = requireHardware
            ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: true]
            : [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession)
        guard status == noErr, let newSession else {
            if !requireHardware { log.warning("Failed to create the H.264 decoder: \(status)") }
            let size = CMVideoFormatDescriptionGetDimensions(format) // MEDIATRACE
            MediaTrace.log("h264 hardware decoder refused status=\(status) size=\(size.width)x\(size.height) sps=\(currentSPS.map { MediaTrace.hex($0, limit: 64) } ?? "-") pps=\(currentPPS.map { MediaTrace.hex($0, limit: 64) } ?? "-")") // MEDIATRACE
            return nil
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        var usingHardware: CFTypeRef?
        VTSessionCopyProperty(
            newSession,
            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: kCFAllocatorDefault,
            valueOut: &usingHardware)
        log.info("H.264 decoder created, hardware=\((usingHardware as? Bool) ?? false)")
        return newSession
    }

    private func decode(
        _ unit: H264Depacketizer.AccessUnit,
        ssrc: UInt32,
        session: VTDecompressionSession,
        format: CMVideoFormatDescription
    ) -> Bool {
        // VideoToolbox takes AVCC: each NAL unit behind its length in four bytes.
        var avcc = Data()
        for nal in unit.nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return false }
        status = avcc.withUnsafeBytes { buffer in
            CMBlockBufferReplaceDataBytes(
                with: buffer.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count)
        }
        guard status == kCMBlockBufferNoErr else { return false }

        frameIndex += 1
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 600),
            decodeTimeStamp: .invalid)
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return false }

        let rtpTimestamp = unit.timestamp
        let callback = frameCallback
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr else {
                self?.noteDecodeFailure(status)
                return
            }
            guard let imageBuffer else { return }
            MediaTrace.count("7.vt.decoded") // MEDIATRACE
            callback(imageBuffer, ssrc, VideoFrameTiming(rtpTimestamp: rtpTimestamp))
        }
        if decodeStatus != noErr {
            MediaTrace.first(10, "7.vt.submitFailure", "status=\(decodeStatus)") // MEDIATRACE
            log.warning("H.264 decode submission failed: \(decodeStatus)")
            awaitingKeyframe = true
            return false
        }
        return true
    }

    private func noteDecodeFailure(_ status: OSStatus) {
        failureLock.lock()
        decodeFailed = true
        failureLock.unlock()
        MediaTrace.count("7.vt.failed"); MediaTrace.first(10, "7.vt.failure", "status=\(status)") // MEDIATRACE
    }
}


/// This struct reads unsigned Exp-Golomb values from an RBSP. It ignores
/// emulation-prevention bytes, which do not occur in the first few bits of a
/// sequence parameter set.
struct ExpGolombReader {
    let bytes: [UInt8]
    var bitPosition = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func readBit() -> UInt32? {
        guard bitPosition < bytes.count * 8 else { return nil }
        let bit = (bytes[bitPosition / 8] >> (7 - UInt8(bitPosition % 8))) & 1
        bitPosition += 1
        return UInt32(bit)
    }

    mutating func readUE() -> UInt32? {
        var zeros = 0
        while true {
            guard let bit = readBit() else { return nil }
            if bit == 1 { break }
            zeros += 1
            if zeros > 31 { return nil }
        }
        var value: UInt32 = 0
        for _ in 0..<zeros {
            guard let bit = readBit() else { return nil }
            value = value << 1 | bit
        }
        return (1 << UInt32(zeros)) - 1 + value
    }
}

/// This struct reads Exp-Golomb codes from a string of bits.
struct BitString {
    let bits: [Bool]
    var position: Int

    mutating func readBit() -> Bool? {
        guard position < bits.count else { return nil }
        defer { position += 1 }
        return bits[position]
    }

    mutating func readUE() -> Int? {
        var zeros = 0
        while true {
            guard let bit = readBit() else { return nil }
            if bit { break }
            zeros += 1
            if zeros > 31 { return nil }
        }
        var value = 0
        for _ in 0..<zeros {
            guard let bit = readBit() else { return nil }
            value = value << 1 | (bit ? 1 : 0)
        }
        return (1 << zeros) - 1 + value
    }

    static func ue(_ value: Int) -> [Bool] {
        let coded = value + 1
        let width = Int.bitWidth - coded.leadingZeroBitCount
        return [Bool](repeating: false, count: width - 1)
            + (0..<width).reversed().map { coded >> $0 & 1 == 1 }
    }
}
