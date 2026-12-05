import XCTest
@testable import RFBRendering

/// These tests check the limiter with slice headers like those of a Mac mini
/// on macOS 27.2.1, which marks its pictures as long-term references 0 to 10.
final class H264ReferenceLimiterTests: XCTestCase {
    /// The parameter sets for a 2560 x 1504 virtual display, with 12 reference
    /// frames declared.
    private static let sps = Data([
        0x27, 0x64, 0x00, 0x33, 0xac, 0x13, 0x14, 0x34, 0x02, 0x80, 0x0b, 0xda, 0x6e, 0x18, 0x1a, 0x02, 0x04,
    ])
    private static let pps = Data([0x28, 0xee, 0x3c, 0xb0])
    /// The data holds zeros, so it needs emulation prevention bytes.
    private static let sliceData: [UInt8] = [0x9a, 0, 0, 1, 0x55, 0, 0, 0, 0x80, 0, 0, 3]

    private func makeLimiter(count: Int = 10) throws -> H264ReferenceLimiter {
        try XCTUnwrap(H264ReferenceLimiter(sps: Self.sps, pps: Self.pps, referenceCount: count))
    }

    func testRenumbersLongTermReferencesToFitTheDecoder() throws {
        var limiter = try makeLimiter()
        XCTAssertEqual(try slice(limiter.process([Self.keyframe()])).data, Self.sliceData)

        // Each picture refers to the newest long-term one and becomes the next.
        var slotOfNewest = 0
        for number in 1...40 {
            let input = Self.picture(
                number: number, reference: (number - 1) % 11,
                marking: [(4, min(number, 10) + 1), (6, number % 11)])
            let output = try slice(limiter.process([input]))
            XCTAssertEqual(output.reference, slotOfNewest, "picture \(number)")
            XCTAssertEqual(output.marking.first?.0, 4)
            XCTAssertEqual(output.marking.first?.1, 9)
            slotOfNewest = try XCTUnwrap(output.marking.last?.1)
            XCTAssertLessThan(slotOfNewest, 9, "picture \(number)")
            XCTAssertEqual(output.number, number)
            XCTAssertEqual(output.data, Self.sliceData)
        }
    }

    func testLeavesPicturesWithoutLongTermReferencesUnchanged() throws {
        var limiter = try makeLimiter()
        let keyframe = Self.keyframe()
        XCTAssertEqual(limiter.process([keyframe]), .ready([keyframe]))
        let picture = Self.picture(number: 1)
        XCTAssertEqual(limiter.process([picture]), .ready([picture]))
    }

    func testReportsAReferenceToADroppedPictureUntilTheNextKeyframe() throws {
        var limiter = try makeLimiter()
        _ = limiter.process([Self.keyframe()])
        for number in 1...10 {
            _ = limiter.process([Self.picture(
                number: number, reference: number - 1, marking: [(4, number + 1), (6, number)])])
        }
        let toOldest = Self.picture(number: 11, reference: 0)
        XCTAssertEqual(limiter.process([toOldest]), .referenceDropped)
        XCTAssertEqual(try slice(limiter.process([Self.picture(number: 11, reference: 2)])).number, 11)

        _ = limiter.process([Self.keyframe()])
        XCTAssertEqual(try slice(limiter.process([toOldest])).reference, 0)
    }

    func testEverySliceOfAPictureGetsTheSameNumbers() throws {
        var limiter = try makeLimiter(count: 3)
        _ = limiter.process([Self.keyframe()])
        for number in 1...6 {
            let input = Self.picture(
                number: number, reference: number - 1, marking: [(4, number + 1), (6, number)])
            guard case .ready(let units) = limiter.process([input, input]) else {
                return XCTFail("picture \(number)")
            }
            XCTAssertEqual(units.count, 2)
            XCTAssertEqual(units.first, units.last)
        }
    }

    func testRefusesWhatItCannotRewrite() throws {
        var limiter = try makeLimiter()
        _ = limiter.process([Self.keyframe()])
        XCTAssertEqual(limiter.process([Self.picture(number: 1, type: 1)]), .unsupported, "B slice")
        XCTAssertEqual(limiter.process([Data([0x42, 0x80, 0, 0, 0, 0])]), .unsupported, "data partition")
        XCTAssertNil(H264ReferenceLimiter(sps: Self.sps, pps: Self.pps, referenceCount: 2))
        XCTAssertNil(H264ReferenceLimiter(sps: Self.sps.prefix(5), pps: Self.pps, referenceCount: 10))
    }

    func testRefusesMoreShortTermReferencesThanTheDecoderKeeps() throws {
        var limiter = try makeLimiter()
        _ = limiter.process([Self.keyframe()])
        for number in 1...20 { _ = limiter.process([Self.picture(number: number)]) }
        // The decoder is full, and this marking frees no picture.
        let full = Self.picture(number: 21, marking: [(4, 2), (6, 1)])
        XCTAssertEqual(limiter.process([full]), .unsupported)
        // This one removes a short-term picture first.
        let freed = Self.picture(number: 21, marking: [(1, 0), (4, 2), (6, 1)])
        XCTAssertEqual(try slice(limiter.process([freed])).marking.last?.1, 1)
    }

    func testEmulationPreventionRoundTrip() {
        for bytes: [UInt8] in [[1, 0, 0], [1, 0, 0, 0, 0], [1, 0, 0, 1, 0, 0, 2], [1, 0, 0, 3], [1, 0, 0, 0, 0, 0, 3, 7]] {
            let escaped = H264RBSP.escaped(bytes)
            XCTAssertEqual(H264RBSP.unescaped(escaped), bytes)
            XCTAssertNotEqual(escaped.last, 0)
        }
    }

    // MARK: - Slices

    private struct Slice {
        var number = 0
        var reference: Int?
        var marking: [(Int, Int)] = []
        var data: [UInt8] = []
    }

    private static let numberBits = 12
    private static let orderBits = H264ReferenceLimiterTests.pictureOrderBits()

    /// This function reads log2_max_pic_order_cnt_lsb of the parameter set.
    private static func pictureOrderBits() -> Int {
        let bits = bits(of: [UInt8](sps))
        var reader = BitString(bits: bits, position: 32)
        for _ in 0..<4 { _ = reader.readUE() } // id, chroma format, two bit depths
        for _ in 0..<2 { _ = reader.readBit() }
        precondition(reader.readUE()! + 4 == numberBits)
        precondition(reader.readUE()! == 0)
        return reader.readUE()! + 4
    }

    private static func bits(of bytes: [UInt8]) -> [Bool] {
        var bits: [Bool] = []
        for byte in bytes { bits += fixed(Int(byte), 8) }
        return bits
    }

    private static func fixed(_ value: Int, _ count: Int) -> [Bool] {
        (0..<count).reversed().map { value >> $0 & 1 == 1 }
    }

    private static func finish(_ bits: [Bool]) -> Data {
        var bits = bits + BitString.ue(0) + BitString.ue(1) // slice_qp_delta, no deblocking
        while bits.count % 8 != 0 { bits.append(true) }
        let header = stride(from: 0, to: bits.count, by: 8).map { start in
            bits[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
        return H264RBSP.escaped(header + sliceData)
    }

    /// This function makes a keyframe that is marked as long-term reference 0.
    private static func keyframe() -> Data {
        finish(fixed(0x25, 8) + BitString.ue(0) + BitString.ue(7) + BitString.ue(0)
            + fixed(0, numberBits) + BitString.ue(0) + fixed(0, orderBits) + [false, true])
    }

    private static func picture(
        number: Int, type: Int = 0, reference: Int? = nil, marking: [(Int, Int)] = []
    ) -> Data {
        var bits = fixed(0x21, 8) + BitString.ue(0) + BitString.ue(5 + type) + BitString.ue(0)
            + fixed(number, numberBits) + fixed(number, orderBits) + [false]
        bits.append(reference != nil)
        if let reference { bits += BitString.ue(2) + BitString.ue(reference) + BitString.ue(3) }
        bits.append(!marking.isEmpty)
        if !marking.isEmpty {
            for (operation, value) in marking { bits += BitString.ue(operation) + BitString.ue(value) }
            bits += BitString.ue(0)
        }
        return finish(bits + BitString.ue(0)) // cabac_init_idc
    }

    /// This method reads back the fields of the only slice in `outcome`.
    private func slice(_ outcome: H264ReferenceLimiter.Outcome) throws -> Slice {
        guard case .ready(let units) = outcome else {
            XCTFail("unexpected outcome \(outcome)")
            throw CancellationError()
        }
        let bytes = H264RBSP.unescaped(try XCTUnwrap(units.first))
        let bits = Self.bits(of: bytes)
        var reader = BitString(bits: bits, position: 8)
        func fixed(_ count: Int) -> Int { (0..<count).reduce(0) { value, _ in value << 1 | (reader.readBit()! ? 1 : 0) } }
        var result = Slice()
        for _ in 0..<3 { _ = reader.readUE() }
        result.number = fixed(Self.numberBits)
        let isKeyframe = bytes[0] & 0x1f == 5
        if isKeyframe { _ = reader.readUE() }
        _ = fixed(Self.orderBits)
        if isKeyframe {
            _ = fixed(2)
        } else {
            XCTAssertEqual(reader.readBit(), false)
            if reader.readBit() == true {
                XCTAssertEqual(reader.readUE(), 2)
                result.reference = reader.readUE()
                XCTAssertEqual(reader.readUE(), 3)
            }
            if reader.readBit() == true {
                while let operation = reader.readUE(), operation != 0 {
                    result.marking.append((operation, reader.readUE()!))
                }
            }
            _ = reader.readUE()
        }
        _ = reader.readUE()
        XCTAssertEqual(reader.readUE(), 1)
        while reader.position % 8 != 0 { XCTAssertEqual(reader.readBit(), true) }
        result.data = Array(bytes[(reader.position / 8)...])
        return result
    }
}
