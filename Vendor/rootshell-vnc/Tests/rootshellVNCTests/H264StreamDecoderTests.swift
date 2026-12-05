import CoreMedia
import XCTest
@testable import RFBRendering

/// These tests check the H.264 depacketizer against a keyframe description
/// captured from a Mac by the zDesk project (macOS 26.6, 1600×1000, H.264 in strips).
final class H264StreamDecoderTests: XCTestCase {
    private static let descriptionUnit = hex(
        "92e6c0a30000009761766331000000000000ffff0000000000000000000002000000020006400100004800000048000000000000000105482e32363400000000000000000000000000000000000000000000000000000018ffff0000002b6176634301640020ffe1001027640020ac1314340640869b8606808101000428ee3cb0fdf8f80000000012636f6c726e636c63000c000d000100000000"
    )
    private static let stripSPS = hex("27640020ac1314340640869b86068081")
    private static let wholeSPS = hex("27640028ac1314601901ffe59b86068081")
    private static let pps = hex("28ee3cb0")

    func testReadsParameterSetsFromAppleSampleDescription() throws {
        let sets = try XCTUnwrap(H264Depacketizer.parameterSets(inSampleDescription: Self.descriptionUnit))
        XCTAssertEqual(sets.sps, Self.stripSPS)
        XCTAssertEqual(sets.pps, Self.pps)

        XCTAssertNil(H264Depacketizer.parameterSets(
            inSampleDescription: Self.descriptionUnit.prefix(120)), "cut short")
        XCTAssertNil(H264Depacketizer.parameterSets(
            inSampleDescription: Data("\u{92}\u{e6}\u{c0}\u{a3} no record".utf8)))
    }

    /// The sequence parameter set a Mac mini on macOS 27.2.1 sent for a
    /// 2560 x 1504 virtual display. It declares 12 reference frames, and an
    /// Intel Mac's hardware decoder refuses more than 10.
    private static let retinaSPS = hex("27640033ac13143402800bda6e181a0204")

    func testReadsTheDeclaredReferenceFrames() {
        XCTAssertEqual(H264StreamDecoder.referenceFrameCount(sps: Self.retinaSPS), 12)
        XCTAssertNotNil(H264StreamDecoder.referenceFrameCount(sps: Self.stripSPS))
    }

    func testRewritesOnlyTheDeclaredReferenceFrames() throws {
        let ten = try XCTUnwrap(H264StreamDecoder.sps(Self.retinaSPS, declaringReferenceFrames: 10))
        XCTAssertEqual(ten, Self.hex("27640033ac13142c02800bda6e181a0204"))
        let three = try XCTUnwrap(H264StreamDecoder.sps(Self.retinaSPS, declaringReferenceFrames: 3))
        XCTAssertEqual(three, Self.hex("27640033ac1314400a002f69b860680810"))
        XCTAssertEqual(H264StreamDecoder.referenceFrameCount(sps: three), 3)

        let original = try XCTUnwrap(H264StreamDecoder.makeFormat(sps: Self.retinaSPS, pps: Self.pps))
        let reduced = try XCTUnwrap(H264StreamDecoder.makeFormat(sps: ten, pps: Self.pps))
        let size = CMVideoFormatDescriptionGetDimensions(original)
        XCTAssertEqual(size.width, 2560)
        XCTAssertEqual(size.height, 1504)
        let reducedSize = CMVideoFormatDescriptionGetDimensions(reduced)
        XCTAssertEqual(reducedSize.width, size.width)
        XCTAssertEqual(reducedSize.height, size.height)
    }

    func testFormatDescriptionUsesTheCroppedDisplaySize() throws {
        let format = try Self.formatDescription(sps: Self.wholeSPS, pps: Self.pps)
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        XCTAssertEqual(dimensions.width, 1600)
        XCTAssertEqual(dimensions.height, 1000, "cropped from 1008 rows")
    }

    func testReassemblesKeyframeFromDescriptionAndFragments() throws {
        let depacketizer = H264Depacketizer()
        // The keyframe's first packet is the description unit.
        var output = depacketizer.feed(Self.packet(seq: 1, ts: 100, payload: Self.descriptionUnit))
        XCTAssertEqual(output.parameterSets?.sps, Self.stripSPS)
        XCTAssertTrue(output.accessUnits.isEmpty)

        // The IDR slice (type 5, NRI 3) follows as FU-A fragments.
        let idr = Data([0x65]) + Data(repeating: 0xab, count: 10)
        let indicator: UInt8 = 0x60 | 28
        let fuStart: UInt8 = 0x80 | 5
        let fuEnd: UInt8 = 0x40 | 5
        output = depacketizer.feed(Self.packet(
            seq: 2, ts: 100, payload: Data([indicator, fuStart]) + idr.dropFirst().prefix(5)))
        XCTAssertTrue(output.accessUnits.isEmpty)
        output = depacketizer.feed(Self.packet(
            seq: 3, ts: 100, payload: Data([indicator, fuEnd]) + idr.dropFirst(6), marker: true))
        let keyframe = try XCTUnwrap(output.accessUnits.first)
        XCTAssertEqual(keyframe.nalUnits, [idr])
        XCTAssertTrue(keyframe.isKeyframe)
        XCTAssertEqual(keyframe.timestamp, 100)

        // A later picture comes in one packet.
        let slice = Data([0x41, 0x9a, 0x02])
        output = depacketizer.feed(Self.packet(seq: 4, ts: 200, payload: slice, marker: true))
        XCTAssertEqual(output.accessUnits.first?.nalUnits, [slice])
        XCTAssertEqual(output.accessUnits.first?.isKeyframe, false)
    }

    func testDropsPictureDamagedByLostPacketAndKeepsTheNextOnes() {
        let depacketizer = H264Depacketizer()
        let indicator: UInt8 = 0x60 | 28
        let fuStart: UInt8 = 0x80 | 5
        let fuEnd: UInt8 = 0x40 | 5
        _ = depacketizer.feed(Self.packet(seq: 10, ts: 100, payload: Data([indicator, fuStart, 1, 2])))
        // Sequence 11 is lost.
        var output = depacketizer.feed(Self.packet(
            seq: 12, ts: 100, payload: Data([indicator, fuEnd, 3, 4]), marker: true))
        XCTAssertTrue(output.lostPackets)
        XCTAssertTrue(output.accessUnits.isEmpty, "the damaged picture is dropped")
        output = depacketizer.feed(Self.packet(seq: 13, ts: 200, payload: Data([0x41, 1]), marker: true))
        XCTAssertFalse(output.lostPackets)
        XCTAssertEqual(output.accessUnits.map(\.timestamp), [200], "the picture after the loss comes through")
    }

    func testPictureAfterAGapIsDroppedBecauseItsStartMayBeLost() {
        let depacketizer = H264Depacketizer()
        _ = depacketizer.feed(Self.packet(seq: 1, ts: 100, payload: Data([0x41, 1]), marker: true))
        // Sequence 2 never comes. It may have been the first packet of the
        // picture with timestamp 300.
        var output = depacketizer.feed(Self.packet(seq: 3, ts: 300, payload: Data([0x41, 3]), marker: true))
        XCTAssertTrue(output.lostPackets)
        XCTAssertTrue(output.accessUnits.isEmpty)
        output = depacketizer.feed(Self.packet(seq: 4, ts: 400, payload: Data([0x41, 4]), marker: true))
        XCTAssertEqual(output.accessUnits.map(\.timestamp), [400])
    }

    func testLateAndDuplicatePacketsAreIgnored() {
        let depacketizer = H264Depacketizer()
        _ = depacketizer.feed(Self.packet(seq: 20, ts: 100, payload: Data([0x41, 1]), marker: true))
        _ = depacketizer.feed(Self.packet(seq: 21, ts: 200, payload: Data([0x41, 2]), marker: true))
        for seq: UInt16 in [21, 20] {
            let output = depacketizer.feed(Self.packet(seq: seq, ts: 100, payload: Data([0x41, 9]), marker: true))
            XCTAssertTrue(output.accessUnits.isEmpty)
            XCTAssertFalse(output.lostPackets)
        }
        let output = depacketizer.feed(Self.packet(seq: 22, ts: 300, payload: Data([0x41, 3]), marker: true))
        XCTAssertFalse(output.lostPackets)
        XCTAssertEqual(output.accessUnits.map(\.timestamp), [300])
    }

    func testNewSSRCStartsAFreshStream() {
        let depacketizer = H264Depacketizer()
        _ = depacketizer.feed(Self.packet(seq: 40_000, ts: 100, payload: Data([0x41, 1]), marker: true))
        // A new generation starts below the old sequence number.
        let output = depacketizer.feed(Self.packet(
            seq: 30_000, ts: 200, payload: Data([0x65, 2]), marker: true, ssrc: 0xBEEF))
        XCTAssertTrue(output.streamRestarted)
        XCTAssertFalse(output.lostPackets)
        XCTAssertEqual(output.accessUnits.map(\.timestamp), [200])
    }

    func testDescribesProfileAndChroma() {
        // High profile (100), level 5.1, sps_id 0 ("1"), chroma 1 ("010").
        XCTAssertEqual(
            H264StreamDecoder.describeProfile(sps: Data([0x67, 100, 0x00, 51, 0b1010_0000])),
            "profile=100 constraints=0x0 level=51 chroma=4:2:0")
        // High 4:4:4 Predictive (244), sps_id 0, chroma 3 ("00100").
        XCTAssertEqual(
            H264StreamDecoder.describeProfile(sps: Data([0x67, 244, 0x00, 51, 0b1001_0000])),
            "profile=244 constraints=0x0 level=51 chroma=4:4:4")
    }

    func testPictureEndsWhenTimestampMovesOnWithoutMarker() {
        let depacketizer = H264Depacketizer()
        _ = depacketizer.feed(Self.packet(seq: 1, ts: 100, payload: Data([0x41, 1])))
        let output = depacketizer.feed(Self.packet(seq: 2, ts: 200, payload: Data([0x41, 2]), marker: true))
        XCTAssertEqual(output.accessUnits.map(\.timestamp), [100, 200])
    }

    // MARK: - Helpers

    private static func packet(
        seq: UInt16, ts: UInt32, payload: Data, marker: Bool = false, ssrc: UInt32 = 1
    ) -> RTPDemuxer.RTPPacket {
        RTPDemuxer.RTPPacket(
            version: 2, payloadType: 123, sequenceNumber: seq, timestamp: ts,
            ssrc: ssrc, payload: payload, marker: marker)
    }

    private static func formatDescription(sps: Data, pps: Data) throws -> CMVideoFormatDescription {
        var format: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBuffer in
            pps.withUnsafeBytes { ppsBuffer in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: [
                        spsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                        ppsBuffer.bindMemory(to: UInt8.self).baseAddress!,
                    ],
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        }
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(format)
    }

    private static func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }
}
