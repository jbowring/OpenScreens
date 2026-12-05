import Foundation

/// This struct fits an H.264 stream into a decoder that keeps fewer reference
/// pictures than the stream declares.
///
/// A Mac's encoder declares 12 reference pictures at a Retina size and uses
/// all of them: it marks pictures as long-term references 0 to 10 in turn. An
/// Intel Mac's hardware decoder keeps at most 10 pictures. When a picture
/// refers to a long-term index the decoder does not keep, the decoder predicts
/// from another picture and reports no error, so the damage stays until the
/// next keyframe.
///
/// The encoder refers to the newest long-term pictures only. The limiter
/// therefore gives each long-term picture one of the slots that the decoder
/// has, and reuses the slot of the oldest one when they run out. It writes the
/// new numbers into the slice headers. The picture data stays the same.
struct H264ReferenceLimiter {
    enum Outcome: Equatable {
        /// These NAL units replace those of the picture.
        case ready([Data])
        /// The picture refers to one that the limiter dropped. Only a keyframe
        /// repairs this.
        case referenceDropped
        /// The stream uses a feature that the limiter does not rewrite.
        case unsupported
    }

    private struct Parameters {
        var frameNumberBits: Int
        var orderType: Int
        var orderBits = 0
        var orderDeltaAlwaysZero = false
        var bottomFieldOrderPresent: Bool
        var weightedPrediction: Bool
        var deblockingControlPresent: Bool
        var redundantPictureCountPresent: Bool
    }

    /// The decoder's long-term slots by the index that the encoder uses, and
    /// the number of short-term references.
    private struct State {
        var slots: [Int: Int] = [:]
        /// The encoder's indexes, from the oldest marked to the newest.
        var order: [Int] = []
        var shortTermCount = 0

        mutating func remove(_ index: Int) {
            slots[index] = nil
            order.removeAll { $0 == index }
        }

        mutating func removeAll() {
            slots.removeAll()
            order.removeAll()
        }

        /// This method returns the slot for a newly marked picture.
        mutating func assign(_ index: Int, limit: Int) -> Int {
            if slots[index] == nil, slots.count >= limit, let oldest = order.first {
                let slot = slots[oldest]!
                remove(oldest)
                slots[index] = slot
            } else if slots[index] == nil {
                let used = Set(slots.values)
                slots[index] = (0..<limit).first { !used.contains($0) }!
            }
            order.removeAll { $0 == index }
            order.append(index)
            return slots[index]!
        }
    }

    private struct Failure: Error {
        var outcome: Outcome
        static let unsupported = Failure(outcome: .unsupported)
        static let referenceDropped = Failure(outcome: .referenceDropped)
    }

    private let parameters: Parameters
    private let referenceCount: Int
    private var state = State()
    /// One reference is left for the picture before the current one.
    private var longTermLimit: Int { referenceCount - 1 }

    /// This initializer returns nil when the limiter cannot rewrite a stream
    /// with these parameter sets.
    init?(sps: Data, pps: Data, referenceCount: Int) {
        guard referenceCount >= 3,
              let parameters = Self.parameters(sps: sps, pps: pps) else { return nil }
        self.parameters = parameters
        self.referenceCount = referenceCount
    }

    /// This method takes the NAL units of one picture, in decoding order.
    mutating func process(_ nalUnits: [Data]) -> Outcome {
        var next = state
        var output: [Data] = []
        do {
            for nal in nalUnits {
                guard let first = nal.first else { continue }
                switch first & 0x1f {
                case 1, H264NALType.idr:
                    // Every slice of a picture carries the same marking.
                    next = state
                    output.append(try rewrite(nal, state: &next))
                case 2...4:
                    throw Failure.unsupported
                default:
                    output.append(nal)
                }
            }
        } catch {
            return (error as? Failure)?.outcome ?? .unsupported
        }
        state = next
        return .ready(output)
    }

    /// This method rewrites the header of one slice (ITU-T H.264 7.3.3) and
    /// applies its reference marking to `state`.
    private func rewrite(_ nal: Data, state: inout State) throws -> Data {
        let bytes = H264RBSP.unescaped(nal)
        guard bytes.count > 4 else { throw Failure.unsupported }
        let isIDR = bytes[0] & 0x1f == H264NALType.idr
        let isReference = bytes[0] & 0x60 != 0
        var header = HeaderCopier(bytes: bytes)

        try header.copyBits(8)
        _ = try header.copyUE() // first_mb_in_slice
        let sliceType = try header.copyUE() % 5
        guard sliceType == 0 || sliceType == 2 else { throw Failure.unsupported }
        let isPredicted = sliceType == 0
        _ = try header.copyUE() // pic_parameter_set_id
        try header.copyBits(parameters.frameNumberBits)
        if isIDR { _ = try header.copyUE() } // idr_pic_id
        if parameters.orderType == 0 {
            try header.copyBits(parameters.orderBits)
            if parameters.bottomFieldOrderPresent { _ = try header.copyUE() }
        } else if parameters.orderType == 1, !parameters.orderDeltaAlwaysZero {
            _ = try header.copyUE()
            if parameters.bottomFieldOrderPresent { _ = try header.copyUE() }
        }
        if parameters.redundantPictureCountPresent { _ = try header.copyUE() }

        if isPredicted {
            if try header.copyBit() { _ = try header.copyUE() } // num_ref_idx_l0_active_minus1
            if try header.copyBit() {
                modifications: while true {
                    switch try header.copyUE() {
                    case 0, 1:
                        _ = try header.copyUE()
                    case 2:
                        guard let slot = state.slots[try header.readUE()] else {
                            throw Failure.referenceDropped
                        }
                        header.writeUE(slot)
                    case 3:
                        break modifications
                    default:
                        throw Failure.unsupported
                    }
                }
            }
            if parameters.weightedPrediction { throw Failure.unsupported }
        }

        if isReference {
            if isIDR {
                _ = try header.copyBit() // no_output_of_prior_pics_flag
                state = State()
                if try header.copyBit() {
                    _ = state.assign(0, limit: longTermLimit)
                } else {
                    state.shortTermCount = 1
                }
            } else {
                try rewriteMarking(&header, state: &state)
            }
        }

        if isPredicted { _ = try header.copyUE() } // cabac_init_idc
        _ = try header.copyUE() // slice_qp_delta
        if parameters.deblockingControlPresent, try header.copyUE() != 1 {
            _ = try header.copyUE()
            _ = try header.copyUE()
        }
        return try header.finish()
    }

    private func rewriteMarking(_ header: inout HeaderCopier, state: inout State) throws {
        var isLongTerm = false
        if try header.copyBit() {
            operations: while true {
                let operation = try header.readUE()
                switch operation {
                case 0:
                    header.writeUE(0)
                    break operations
                case 1:
                    header.writeUE(1)
                    _ = try header.copyUE()
                    state.shortTermCount -= 1
                case 2:
                    let index = try header.readUE()
                    // A dropped picture needs no removal.
                    if let slot = state.slots[index] {
                        header.writeUE(2)
                        header.writeUE(slot)
                        state.remove(index)
                    }
                case 3:
                    header.writeUE(3)
                    _ = try header.copyUE()
                    header.writeUE(state.assign(try header.readUE(), limit: longTermLimit))
                    state.shortTermCount -= 1
                case 4:
                    // The decoder may use all of its slots, whatever the
                    // highest index of the encoder is.
                    let count = try header.readUE()
                    header.writeUE(4)
                    header.writeUE(count == 0 ? 0 : longTermLimit)
                    for index in state.order where index >= count { state.remove(index) }
                case 5:
                    header.writeUE(5)
                    state = State()
                case 6:
                    header.writeUE(6)
                    header.writeUE(state.assign(try header.readUE(), limit: longTermLimit))
                    isLongTerm = true
                default:
                    throw Failure.unsupported
                }
            }
            if !isLongTerm { state.shortTermCount += 1 }
        } else {
            // The decoder drops its oldest short-term pictures by itself.
            state.shortTermCount = min(
                state.shortTermCount + 1, max(1, referenceCount - state.slots.count))
        }
        // A picture marked for removal may be one that was lost.
        state.shortTermCount = max(0, state.shortTermCount)
        guard state.shortTermCount + state.slots.count <= referenceCount else {
            throw Failure.unsupported
        }
    }

    private static func parameters(sps: Data, pps: Data) -> Parameters? {
        var sps = HeaderCopier(bytes: H264RBSP.unescaped(sps))
        var pps = HeaderCopier(bytes: H264RBSP.unescaped(pps))
        do {
            try sps.copyBits(8)
            let profile = try sps.readBits(8)
            _ = try sps.readBits(16)
            _ = try sps.readUE()
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
                // Separate color planes and scaling lists are not read.
                guard try sps.readUE() != 3 else { return nil }
                _ = try sps.readUE()
                _ = try sps.readUE()
                _ = try sps.readBits(1)
                guard try sps.readBits(1) == 0 else { return nil }
            }
            let frameNumberBits = try sps.readUE() + 4
            let orderType = try sps.readUE()
            var orderBits = 0
            var orderDeltaAlwaysZero = false
            if orderType == 0 {
                orderBits = try sps.readUE() + 4
            } else if orderType == 1 {
                orderDeltaAlwaysZero = try sps.readBits(1) == 1
                _ = try sps.readUE()
                _ = try sps.readUE()
                for _ in 0..<min(256, try sps.readUE()) { _ = try sps.readUE() }
            }
            _ = try sps.readUE() // max_num_ref_frames
            _ = try sps.readBits(1)
            _ = try sps.readUE()
            _ = try sps.readUE()
            guard try sps.readBits(1) == 1 else { return nil } // frame_mbs_only_flag

            try pps.copyBits(8)
            _ = try pps.readUE()
            _ = try pps.readUE()
            // Slice data starts at a whole byte with CABAC only.
            guard try pps.readBits(1) == 1 else { return nil }
            let bottomFieldOrderPresent = try pps.readBits(1) == 1
            guard try pps.readUE() == 0 else { return nil } // num_slice_groups_minus1
            _ = try pps.readUE()
            _ = try pps.readUE()
            let weightedPrediction = try pps.readBits(1) == 1
            _ = try pps.readBits(2)
            for _ in 0..<3 { _ = try pps.readUE() }
            let deblockingControlPresent = try pps.readBits(1) == 1
            _ = try pps.readBits(1)
            return Parameters(
                frameNumberBits: frameNumberBits,
                orderType: orderType,
                orderBits: orderBits,
                orderDeltaAlwaysZero: orderDeltaAlwaysZero,
                bottomFieldOrderPresent: bottomFieldOrderPresent,
                weightedPrediction: weightedPrediction,
                deblockingControlPresent: deblockingControlPresent,
                redundantPictureCountPresent: try pps.readBits(1) == 1)
        } catch {
            return nil
        }
    }

    /// This struct reads a slice header and writes a copy with changed values.
    private struct HeaderCopier {
        let bytes: [UInt8]
        private var position = 0
        private var output: [Bool] = []

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func readBit() throws -> Bool {
            guard position < bytes.count * 8 else { throw Failure.unsupported }
            defer { position += 1 }
            return bytes[position / 8] >> UInt8(7 - position % 8) & 1 == 1
        }

        mutating func readBits(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count { value = value << 1 | (try readBit() ? 1 : 0) }
            return value
        }

        mutating func readUE() throws -> Int {
            var zeros = 0
            while try !readBit() {
                zeros += 1
                guard zeros < 32 else { throw Failure.unsupported }
            }
            return (1 << zeros) - 1 + (try readBits(zeros))
        }

        mutating func copyBit() throws -> Bool {
            let bit = try readBit()
            output.append(bit)
            return bit
        }

        mutating func copyBits(_ count: Int) throws {
            for _ in 0..<count { _ = try copyBit() }
        }

        /// This method copies one Exp-Golomb value, signed or unsigned: both
        /// have the same bits.
        mutating func copyUE() throws -> Int {
            let value = try readUE()
            writeUE(value)
            return value
        }

        mutating func writeUE(_ value: Int) { output += BitString.ue(value) }

        /// This method fills the last byte of the header with ones, as CABAC
        /// requires, and appends the slice data.
        mutating func finish() throws -> Data {
            while position % 8 != 0 {
                guard try readBit() else { throw Failure.unsupported }
            }
            while output.count % 8 != 0 { output.append(true) }
            var result = [UInt8]()
            result.reserveCapacity(output.count / 8 + bytes.count - position / 8)
            for start in stride(from: 0, to: output.count, by: 8) {
                result.append(output[start..<start + 8].reduce(0) { $0 << 1 | ($1 ? 1 : 0) })
            }
            result += bytes[(position / 8)...]
            return H264RBSP.escaped(result)
        }
    }
}

/// These functions remove and add the emulation prevention bytes of a NAL
/// unit (ITU-T H.264 7.4.1).
enum H264RBSP {
    static func unescaped(_ nal: Data) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(nal.count)
        nal.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var zeros = 0
            for byte in bytes {
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                output.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
            }
        }
        return output
    }

    static func escaped(_ bytes: [UInt8]) -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + bytes.count / 64 + 1)
        bytes.withUnsafeBufferPointer { bytes in
            var zeros = 0
            for byte in bytes {
                if zeros >= 2, byte <= 3 { output.append(3); zeros = 0 }
                output.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
            }
            // Zero words that pad the slice data end in one of these bytes too.
            if zeros >= 2 { output.append(3) }
        }
        return Data(output)
    }
}
