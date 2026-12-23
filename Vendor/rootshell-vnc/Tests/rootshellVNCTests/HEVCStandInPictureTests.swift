import CoreMedia
import CoreVideo
import VideoToolbox
import XCTest
@testable import RFBRendering
@testable import rootshellVNC

/// A Mac never sends a lost packet again and never answers a request for a
/// key frame, so a picture lost on Wi-Fi is gone, and so is every picture
/// after it to a hardware decoder, which fails the first picture made from a
/// lost one and makes nothing more. These tests are of what stands in for
/// such a picture: reading which pictures a picture is made from, and
/// making the picture before it again.
final class HEVCStandInPictureTests: XCTestCase {

    // MARK: - A Mac's stream, as it is sent

    /// The parameter sets of a Mac's High Performance stream of a 3440 by
    /// 1440 desktop, and the start of its first six pictures, recorded from
    /// macOS 27.2.1.
    private static let macVideoParameters = Data(hexString: "40010c01ffff040800000300be0800000300009908c090")
    private static let macSequenceParameters = Data(hexString:
        "420101040800000300be08000003000099900035c400b42c40477229085cfe27e17f437ea1ff5411faa94dc303404020")
    private static let macPictureParameters = Data(hexString: "4401c072f05b24")
    private static let macPictures = [
        "2801af1160b460140120118108100a210eaa6b854453f5b6b2c71f093d8dd88e84b03e83082401e8",
        "0201d0018620eb05a487666edc79e85644333222222222222222222222222280f988950000030004",
        "0201d00297441960b4a7398c642a689d96520c631946210842108421084210842108421085f94756",
        "0201d003a7441560b4e203870c19bb296fa5b44e9478b1228505060c302080820204081020408102",
        "0201d004b7441160b4e203870c1a0c7c183a6a851d799244068d1a285050c1820608081020408102",
        "0201d005c7443582d3970e1c3066ccaf75cf9694b6274b120e5878e142c3060610203060c1830408",
    ].map(Data.init(hexString:))

    func testAMacsParameterSetsAreReadAsTheyAre() throws {
        let sequence = try HEVCSequenceParameters(nalUnit: Self.macSequenceParameters)
        XCTAssertEqual(sequence.profile, 4, "the range extensions profile")
        XCTAssertEqual(sequence.chromaFormat, 3, "4:4:4")
        XCTAssertEqual(sequence.width, 3440)
        XCTAssertEqual(sequence.height, 1440)
        XCTAssertEqual(sequence.log2MaximumOrderLSB, 11)
        XCTAssertEqual(sequence.maximumDecodedPictures, 8)
        XCTAssertEqual(sequence.log2MinimumCodingBlock, 3)
        XCTAssertEqual(sequence.log2CodingTreeBlock, 5)
        XCTAssertTrue(sequence.sampleAdaptiveOffset)
        XCTAssertTrue(sequence.temporalMotionVectorPrediction)
        XCTAssertFalse(sequence.longTermReferencesPresent)
        XCTAssertEqual(sequence.shortTermSets.count, 7)
        // Set n keeps the n + 1 pictures before, and is made from two.
        XCTAssertEqual(sequence.shortTermSets[3].negative.map(\.delta), [-1, -2, -3, -4])
        XCTAssertEqual(sequence.shortTermSets[3].negative.map(\.used), [true, true, false, false])

        let picture = try HEVCPictureParameters(nalUnit: Self.macPictureParameters)
        XCTAssertEqual(picture.id, 0)
        XCTAssertTrue(picture.entropyCodingSync, "rows are decoded in parallel")
        XCTAssertTrue(picture.deblockingOverride)
        XCTAssertFalse(picture.tiles)
        XCTAssertFalse(picture.weightedPrediction)
        XCTAssertFalse(picture.cabacInitPresent)
        XCTAssertEqual(picture.defaultActiveReferences, 1)
        XCTAssertEqual(picture.initialQP, 26)
        XCTAssertNotNil(HEVCStandInPictureWriter(sequence: sequence, picture: picture))
    }

    func testEachPictureOfAMacsStreamIsMadeFromThePicturesBeforeIt() throws {
        var tracker = macTracker()
        var orders: [Int] = []
        for slice in Self.macPictures {
            let picture = try XCTUnwrap(tracker.examine(firstSlice: slice))
            XCTAssertEqual(picture.verdict, .decodable)
            tracker.noteGiven(picture)
            orders.append(picture.order)
        }
        XCTAssertEqual(orders, [0, 1, 2, 3, 4, 5])
        var again = macTracker()
        let made = try Self.macPictures.map { slice -> [Int] in
            let picture = try XCTUnwrap(again.examine(firstSlice: slice))
            again.noteGiven(picture)
            return picture.references
        }
        XCTAssertEqual(made, [[], [0], [1, 0], [2, 1], [3, 2], [4, 3]])
    }

    func testAPictureMadeFromOneThatNeverCameHasAStandInMadeForIt() throws {
        var tracker = macTracker()
        for slice in Self.macPictures[0...2] {
            tracker.noteGiven(try XCTUnwrap(tracker.examine(firstSlice: slice)))
        }
        // Picture 3 was lost on the way.
        let fourth = try XCTUnwrap(tracker.examine(firstSlice: Self.macPictures[4]))
        XCTAssertEqual(fourth.order, 4)
        XCTAssertEqual(fourth.verdict, .missingReference)
        let plan = try XCTUnwrap(tracker.standIns(before: fourth))
        XCTAssertEqual(plan, [HEVCReferenceTracker.StandIn(order: 3, keeping: [2, 1, 0])])

        let writer = try XCTUnwrap(HEVCStandInPictureWriter(
            sequence: try HEVCSequenceParameters(nalUnit: Self.macSequenceParameters),
            picture: try HEVCPictureParameters(nalUnit: Self.macPictureParameters)))
        let standIn = try XCTUnwrap(writer.makePicture(order: 3, keeping: [2, 1, 0]))
        XCTAssertLessThan(standIn.count, 400, "a skipped picture of 3440 by 1440 is small")
        // It reads back as what it was made to be.
        let read = try HEVCSliceReferences(
            nalUnit: standIn,
            sequenceParameters: tracker.sequenceParameters,
            pictureParameters: tracker.pictureParameters)
        XCTAssertEqual(read.orderLSB, 3)
        XCTAssertEqual(read.shortTerm.negative.map(\.delta), [-1, -2, -3])
        XCTAssertEqual(read.shortTerm.negative.map(\.used), [true, false, false])

        tracker.noteStandIn(plan[0])
        tracker.noteGiven(fourth)
        let fifth = try XCTUnwrap(tracker.examine(firstSlice: Self.macPictures[5]))
        XCTAssertEqual(fifth.verdict, .decodable)
    }

    func testPicturesAfterAnUnreadOneAreNotJudged() throws {
        var tracker = macTracker()
        tracker.noteGiven(try XCTUnwrap(tracker.examine(firstSlice: Self.macPictures[0])))
        // A slice that cannot be read: nothing after it is judged until a
        // random access point, and the decoder decides, as it always did.
        XCTAssertNil(tracker.examine(firstSlice: Data([0x02, 0x01, 0x00])))
        let next = try XCTUnwrap(tracker.examine(firstSlice: Self.macPictures[2]))
        XCTAssertEqual(next.verdict, .unknown)
        XCTAssertNil(tracker.standIns(before: next))
    }

    func testTooManyPicturesMissingAreNotStoodIn() throws {
        var tracker = macTracker()
        for slice in Self.macPictures[0...1] {
            tracker.noteGiven(try XCTUnwrap(tracker.examine(firstSlice: slice)))
        }
        // A picture far ahead: an outage, not a loss.
        let far = HEVCReferenceTracker.Picture(
            order: 1 + HEVCReferenceTracker.maximumStandIns + 2,
            pictureParameterSetID: 0, isIntraRandomAccessPoint: false,
            verdict: .missingReference, references: [242], kept: [242])
        XCTAssertNil(tracker.standIns(before: far))
    }

    func testAStreamWithTilesGetsNoWriter() throws {
        var parameters = HEVCBitWriter()
        parameters.ue(0)            // pps_pic_parameter_set_id
        parameters.ue(0)            // pps_seq_parameter_set_id
        parameters.bits(0, count: 2 + 3 + 2)
        parameters.ue(0); parameters.ue(0)
        parameters.se(0)
        parameters.bits(0, count: 3)  // constrained intra, transform skip, cu_qp_delta
        parameters.se(0); parameters.se(0)
        parameters.bits(0, count: 4)  // chroma offsets present, weighted, bipred, bypass
        parameters.flag(true)         // tiles_enabled_flag
        parameters.flag(false)        // entropy_coding_sync_enabled_flag
        parameters.ue(1); parameters.ue(0)
        parameters.flag(true)         // uniform_spacing_flag
        parameters.flag(true)         // loop_filter_across_tiles_enabled_flag
        parameters.bits(0, count: 2)  // across slices, deblocking control
        parameters.bits(0, count: 2)  // scaling lists, lists modification
        parameters.ue(0)
        parameters.bits(0, count: 2)
        parameters.alignWithOne()
        let picture = try HEVCPictureParameters(nalUnit: Data([0x44, 0x01] + parameters.bytes))
        XCTAssertTrue(picture.tiles)
        let sequence = try HEVCSequenceParameters(nalUnit: Self.macSequenceParameters)
        XCTAssertNil(HEVCStandInPictureWriter(sequence: sequence, picture: picture))
    }

    /// The hardware encoder of a Mac can weigh its predictions, and the one of
    /// an M5 Max with macOS 27.3 says that it does in every stream. A stand-in
    /// for such a stream has to say that it does not itself. There was none,
    /// so the first picture lost was the last one shown.
    func testAStreamThatWeighsItsPredictionsGetsAStandInThatDoesNot() throws {
        var parameters = HEVCBitWriter()
        parameters.ue(0)              // pps_pic_parameter_set_id
        parameters.ue(0)              // pps_seq_parameter_set_id
        parameters.bits(0, count: 7)  // dependent slices to cabac_init
        parameters.ue(0); parameters.ue(0)  // default active references
        parameters.se(0)              // init_qp_minus26
        parameters.bits(0, count: 3)  // intra prediction, transform skip, QP delta
        parameters.se(0); parameters.se(0)
        parameters.flag(false)        // slice chroma QP offsets
        parameters.flag(true)         // weighted_pred_flag
        parameters.flag(false)        // weighted_bipred_flag
        parameters.bits(0, count: 3)  // transquant bypass, tiles, entropy coding sync
        parameters.bits(0, count: 2)  // across slices, deblocking control
        parameters.bits(0, count: 2)  // scaling lists, lists modification
        parameters.ue(0)              // log2_parallel_merge_level_minus2
        parameters.bits(0, count: 2)  // slice header extension, extensions
        parameters.alignWithOne()
        let picture = try HEVCPictureParameters(nalUnit: Data([0x44, 0x01] + parameters.bytes))
        XCTAssertTrue(picture.weightedPrediction)
        let sequence = try HEVCSequenceParameters(nalUnit: Self.macSequenceParameters)
        let writer = try XCTUnwrap(HEVCStandInPictureWriter(sequence: sequence, picture: picture))

        let standIn = try XCTUnwrap(writer.makePicture(order: 3, keeping: [2]))

        // The slice header (7.3.6.1), field by field.
        var header = HEVCBitReader(nalUnit: standIn)
        XCTAssertTrue(try header.flag(), "first_slice_segment_in_pic_flag")
        XCTAssertEqual(try header.ue(), 0, "slice_pic_parameter_set_id")
        XCTAssertEqual(try header.ue(), 1, "slice_type: P")
        XCTAssertEqual(try header.bits(sequence.log2MaximumOrderLSB), 3, "slice_pic_order_cnt_lsb")
        XCTAssertEqual(try header.bits(2), 0, "a reference picture set written out")
        XCTAssertEqual(try header.ue(), 1, "num_negative_pics")
        XCTAssertEqual(try header.ue(), 0, "num_positive_pics")
        XCTAssertEqual(try header.ue(), 0, "delta_poc_s0_minus1")
        XCTAssertTrue(try header.flag(), "used_by_curr_pic_s0_flag")
        XCTAssertFalse(try header.flag(), "slice_temporal_mvp_enabled_flag")
        XCTAssertEqual(try header.bits(2), 0, "no sample adaptive offset")
        XCTAssertFalse(try header.flag(), "num_ref_idx_active_override_flag")
        XCTAssertEqual(try header.ue(), 0, "luma_log2_weight_denom")
        XCTAssertEqual(try header.se(), 0, "delta_chroma_log2_weight_denom")
        XCTAssertFalse(try header.flag(), "luma_weight_l0_flag")
        XCTAssertFalse(try header.flag(), "chroma_weight_l0_flag")
        XCTAssertEqual(try header.ue(), 4, "five_minus_max_num_merge_cand")
        XCTAssertEqual(try header.se(), 0, "slice_qp_delta")
        XCTAssertTrue(try header.flag(), "alignment_bit_equal_to_one")
    }

    // MARK: - A stand-in, decoded

    /// The whole of it, through VideoToolbox: a stream of five pictures with
    /// the fourth lost, the stand-in in its place, decoded. Without the
    /// stand-in the decoder fails the fifth.
    func testAStandInIsDecodedAsThePictureBeforeItAgain() throws {
        let stream = try encodedStream(pictures: 5, width: 192, height: 128)
        var tracker = HEVCReferenceTracker()
        for set in stream.parameterSets {
            switch (set[0] >> 1) & 0x3f {
            case 33: tracker.noteSequenceParameters(set)
            case 34: tracker.notePictureParameters(set)
            default: break
            }
        }
        var given: [[Data]] = []
        var standInIndex: Int?
        for (index, units) in stream.pictures.enumerated() {
            guard index != 3 else { continue }  // lost
            let picture = try XCTUnwrap(tracker.examine(firstSlice: units[0]))
            if picture.verdict == .missingReference {
                let plan = try XCTUnwrap(tracker.standIns(before: picture))
                let parameters = try XCTUnwrap(tracker.pictureParameters[picture.pictureParameterSetID])
                let writer = try XCTUnwrap(HEVCStandInPictureWriter(
                    sequence: try XCTUnwrap(tracker.sequenceParameters[parameters.sequenceID]),
                    picture: parameters))
                for item in plan {
                    standInIndex = given.count
                    given.append([try XCTUnwrap(writer.makePicture(order: item.order, keeping: item.keeping))])
                    tracker.noteStandIn(item)
                }
            } else {
                XCTAssertEqual(picture.verdict, .decodable)
            }
            tracker.noteGiven(picture)
            given.append(units)
        }
        let standIn = try XCTUnwrap(standInIndex, "the fifth picture is made from the lost fourth")

        let decoded = try decode(given, parameterSets: stream.parameterSets)
        XCTAssertEqual(decoded.count, 5)
        XCTAssertTrue(decoded.allSatisfy { $0.status == noErr }, "statuses \(decoded.map(\.status))")
        let copy = try XCTUnwrap(decoded[standIn].picture)
        let before = try XCTUnwrap(decoded[standIn - 1].picture)
        XCTAssertTrue(samePixels(copy, before), "the stand-in is the picture before it again")

        #if !targetEnvironment(simulator)
        // Without it, the decoder has nothing to make the fifth from. The
        // simulator's, which is a program, makes something up.
        var withoutStandIn = given
        withoutStandIn.remove(at: standIn)
        let broken = try decode(withoutStandIn, parameterSets: stream.parameterSets)
        XCTAssertFalse(broken.allSatisfy { $0.status == noErr && $0.picture != nil })
        #endif
    }

    /// A stream negotiated again comes with a new decoder, and a new decoder
    /// has no pictures. When the key frame of the new stream was lost, the
    /// pictures after it were taken to follow the last of the old one, and
    /// stand-ins for those in between were given to a decoder that had
    /// nothing to make them from.
    func testAStreamNegotiatedAgainIsNotJudgedByThePicturesBefore() throws {
        let stream = try encodedStream(pictures: 6, width: 320, height: 192)
        let manager = VideoStreamManager()
        manager.startStream(
            streamID: 1, width: 320, height: 192,
            usesDecodingOrderNumbers: false, numberOfTiles: 1) { _, _ in }
        defer { manager.stopStream() }
        var sequence: UInt16 = 0
        func send(_ units: [Data], endsThePicture: Bool) {
            for (index, unit) in units.enumerated() {
                let isLast = endsThePicture && index == units.count - 1
                let markerAndType: UInt8 = (isLast ? 0x80 : 0) | 100
                let header: [UInt8] = [
                    0x80, markerAndType,
                    UInt8(sequence >> 8), UInt8(sequence & 0xff),
                    0, 0, 0, 1,
                    0, 0, 0, 7,
                ]
                var packet = Data(header)
                packet.append(unit)
                sequence += 1
                manager.feedRTPData(packet)
            }
        }

        send(stream.parameterSets, endsThePicture: false)
        send(stream.pictures[0], endsThePicture: true)
        send(stream.pictures[1], endsThePicture: true)
        manager.prepareForStreamReconfiguration(mediaGeneration: 2)
        send(stream.parameterSets, endsThePicture: false)
        send(stream.pictures[5], endsThePicture: true)

        XCTAssertEqual(manager.lossStatsSnapshot.picturesStoodIn, 0)
        XCTAssertEqual(manager.lossStatsSnapshot.picturesWithheld, 0)
    }

    // MARK: - When nothing can stand in

    /// Pictures stand in for four seconds of lost ones at the most. After a
    /// longer outage each picture that comes is made from one that is not
    /// there, a Mac sends no other key frame, and the last picture shown
    /// stayed on the screen until the session ended. Such a stream is noticed
    /// and asked for again, and the new one is shown.
    func testAStreamWhosePicturesCannotBeMadeIsAskedForAgain() throws {
        let lost = HEVCReferenceTracker.maximumStandIns + 60
        let stream = try encodedStream(pictures: 10 + lost + 30, width: 192, height: 128)
        let receiver = StreamReceiver(width: 192, height: 128)
        defer { receiver.manager.stopStream() }
        var watch = VideoStreamWatch(coversTheStart: false)
        var now: UInt64 = 1_000_000_000

        receiver.send(stream.parameterSets, endsThePicture: false)
        stream.pictures[..<10].forEach { receiver.send($0) }
        receiver.waitForPictures(10)
        XCTAssertEqual(receiver.shown, 10)
        XCTAssertEqual(watch.observe(receiver, at: now), .none)

        receiver.lose(stream.pictures[10..<(10 + lost)])
        // The 30 that come after, over three seconds.
        var askedAfter: UInt64?
        for units in stream.pictures[(10 + lost)...] {
            receiver.send(units)
            now += 100_000_000
            if watch.observe(receiver, at: now) == .askForNewStream {
                askedAfter = askedAfter ?? now
            }
        }
        receiver.settle()
        XCTAssertEqual(receiver.manager.decodeProgress.arrivedPictureCount, 40)
        XCTAssertEqual(receiver.shown, 10, "nothing that came after the outage can be shown")
        let asked = try XCTUnwrap(askedAfter, "the stream is asked for again")
        XCTAssertEqual(Double(asked - 1_000_000_000) / 1e9, 2.1, accuracy: 0.11)

        // The new stream starts with a key frame.
        receiver.manager.prepareForStreamReconfiguration(mediaGeneration: 2)
        receiver.send(stream.parameterSets, endsThePicture: false)
        stream.pictures[..<10].forEach { receiver.send($0) }
        receiver.waitForPictures(20)
        XCTAssertEqual(receiver.shown, 20)
    }

    /// A decoder can fail to be made: an iPhone keeps its decoder from an app
    /// that is not in front. The one before was given up by then, and without
    /// it there was taken to be nothing to rebuild, however often it was
    /// asked for.
    func testADecoderThatCouldNotBeMadeIsMadeLater() throws {
        let stream = try encodedStream(pictures: 2, width: 192, height: 128)
        let receiver = StreamReceiver(width: 192, height: 128)
        defer { receiver.manager.stopStream() }
        receiver.send(stream.parameterSets, endsThePicture: false)
        receiver.manager.simulateDecoderFailureForTesting(status: -12903, ssrc: 7)
        // No decoder can be made from this.
        receiver.send([Data([0x42, 0x01, 0xff])], endsThePicture: false)
        XCTAssertFalse(receiver.manager.recoverDecoderInSession())

        receiver.send(stream.parameterSets, endsThePicture: false)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(receiver.manager.recoverDecoderInSession())
        XCTAssertFalse(receiver.manager.hasLatchedDecoderFailure)
        receiver.send(stream.pictures[0])
        receiver.waitForPictures(1)
        XCTAssertEqual(receiver.shown, 1)
    }

    /// The decoder made after a failure can fail as well, with the very next
    /// picture. The manager turns down another so soon, a failure is reported
    /// once, and the second of two displays, which was rebuilt only when one
    /// was, showed nothing from then on.
    func testADecoderThatFailsAgainAtOnceIsMadeAgainInTheEnd() async throws {
        let stream = try encodedStream(pictures: 1, width: 192, height: 128)
        let receiver = StreamReceiver(width: 192, height: 128)
        defer { receiver.manager.stopStream() }
        receiver.send(stream.parameterSets, endsThePicture: false)
        let queue = DispatchQueue(label: "media")

        receiver.manager.simulateDecoderFailureForTesting(status: -12903, ssrc: 7)
        let first = await VideoStreamRecovery.rebuildFailedDecoder(
            of: receiver.manager, on: queue, pause: .milliseconds(60))
        XCTAssertTrue(first)
        receiver.manager.simulateDecoderFailureForTesting(status: -12903, ssrc: 7)
        XCTAssertFalse(receiver.manager.recoverDecoderInSession(), "it is too soon for another")
        let second = await VideoStreamRecovery.rebuildFailedDecoder(
            of: receiver.manager, on: queue, pause: .milliseconds(60))
        XCTAssertTrue(second)
        XCTAssertFalse(receiver.manager.hasLatchedDecoderFailure)
    }

    // MARK: - Helpers

    private func macTracker() -> HEVCReferenceTracker {
        var tracker = HEVCReferenceTracker()
        tracker.noteSequenceParameters(Self.macSequenceParameters)
        tracker.notePictureParameters(Self.macPictureParameters)
        return tracker
    }

    private struct EncodedStream {
        var parameterSets: [Data] = []
        var pictures: [[Data]] = []
    }

    /// Pictures of a square moving over a grey field, encoded with no key
    /// frame after the first, each picture made from the ones before it.
    private func encodedStream(pictures count: Int, width: Int, height: Int) throws -> EncodedStream {
        var made: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr,
              let session = made else {
            throw XCTSkip("There is no HEVC encoder here to make a stream with")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1000 as CFNumber)

        var stream = EncodedStream()
        for index in 0..<count {
            let source = try movingSquare(index: index, width: width, height: height)
            let sample = Collected<CMSampleBuffer>()
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: source,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60),
                duration: CMTime(value: 1, timescale: 60),
                frameProperties: nil, infoFlagsOut: nil
            ) { status, _, buffer in
                if status == noErr, let buffer { sample.set(buffer) }
            }
            guard status == noErr else { throw XCTSkip("The HEVC encoder here would not take a picture") }
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            let buffer = try XCTUnwrap(sample.value)
            if stream.parameterSets.isEmpty {
                let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(buffer))
                var setCount = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &setCount,
                    nalUnitHeaderLengthOut: nil)
                for setIndex in 0..<setCount {
                    var pointer: UnsafePointer<UInt8>?
                    var size = 0
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        description, parameterSetIndex: setIndex, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil)
                    stream.parameterSets.append(Data(bytes: try XCTUnwrap(pointer), count: size))
                }
            }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            XCTAssertEqual(CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                dataPointerOut: &pointer), kCMBlockBufferNoErr)
            let bytes = Data(bytes: try XCTUnwrap(pointer), count: length)
            var units: [Data] = []
            var offset = 0
            while offset + 4 <= bytes.count {
                let size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
                offset += 4
                units.append(Data(bytes[offset..<offset + size]))
                offset += size
            }
            // Only the picture's slices: an encoder can put SEI in too.
            stream.pictures.append(units.filter { (($0[0] >> 1) & 0x3f) <= 31 })
        }
        let first = try XCTUnwrap(stream.pictures.first?.first)
        guard (19...20).contains((first[0] >> 1) & 0x3f),
              stream.pictures.dropFirst().allSatisfy({ (($0[0][0] >> 1) & 0x3f) <= 1 }) else {
            throw XCTSkip("The encoder here did not make a key frame and then a chain of pictures")
        }
        return stream
    }

    private func movingSquare(index: Int, width: Int, height: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let inSquare = (x - index * 12) >= 20 && (x - index * 12) < 68 && y >= 30 && y < 90
                let pixel = base + y * rowBytes + x * 4
                pixel[0] = inSquare ? 40 : 128
                pixel[1] = inSquare ? 90 : 128
                pixel[2] = inSquare ? 230 : 128
                pixel[3] = 255
            }
        }
        return buffer
    }

    private struct DecodedPicture {
        var status: OSStatus
        var picture: CVPixelBuffer?
    }

    private func decode(_ pictures: [[Data]], parameterSets: [Data]) throws -> [DecodedPicture] {
        var description: CMFormatDescription?
        let pointers = parameterSets.map { set -> UnsafePointer<UInt8> in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: copy, count: set.count)
            return UnsafePointer(copy)
        }
        defer { pointers.forEach { UnsafeMutablePointer(mutating: $0).deallocate() } }
        XCTAssertEqual(CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: parameterSets.count,
            parameterSetPointers: pointers, parameterSetSizes: parameterSets.map(\.count),
            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description), noErr)
        let format = try XCTUnwrap(description)
        var made: VTDecompressionSession?
        XCTAssertEqual(VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: nil,
            outputCallback: nil, decompressionSessionOut: &made), noErr)
        let session = try XCTUnwrap(made)
        defer { VTDecompressionSessionInvalidate(session) }

        var results: [DecodedPicture] = []
        for units in pictures {
            var sample = Data()
            for unit in units {
                withUnsafeBytes(of: UInt32(unit.count).bigEndian) { sample.append(contentsOf: $0) }
                sample.append(unit)
            }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: sample.count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: sample.count, flags: 0, blockBufferOut: &block)
            let dataBlock = try XCTUnwrap(block)
            _ = sample.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: dataBlock,
                    offsetIntoDestination: 0, dataLength: sample.count)
            }
            var buffer: CMSampleBuffer?
            var size = sample.count
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: dataBlock, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
            let result = DecodedPictureBox()
            let status = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: try XCTUnwrap(buffer), flags: [], infoFlagsOut: nil
            ) { status, _, image, _, _ in
                result.set(status: status, picture: image)
            }
            results.append(DecodedPicture(
                status: status != noErr ? status : result.status,
                picture: result.picture))
        }
        return results
    }

    private func samePixels(_ first: CVPixelBuffer, _ second: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(first) == CVPixelBufferGetPixelFormatType(second),
              CVPixelBufferGetWidth(first) == CVPixelBufferGetWidth(second),
              CVPixelBufferGetHeight(first) == CVPixelBufferGetHeight(second) else { return false }
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
        }
        let planes = max(1, CVPixelBufferGetPlaneCount(first))
        for plane in 0..<planes {
            let isPlanar = CVPixelBufferIsPlanar(first)
            let height = isPlanar ? CVPixelBufferGetHeightOfPlane(first, plane) : CVPixelBufferGetHeight(first)
            let firstRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(first, plane) : CVPixelBufferGetBytesPerRow(first)
            let secondRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(second, plane) : CVPixelBufferGetBytesPerRow(second)
            guard let a = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(first, plane) : CVPixelBufferGetBaseAddress(first),
                  let b = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(second, plane) : CVPixelBufferGetBaseAddress(second)
            else { return false }
            guard let used = Self.bytesInARow(of: first, plane: plane), used <= min(firstRow, secondRow)
            else { return false }
            for y in 0..<height where memcmp(a + y * firstRow, b + y * secondRow, used) != 0 {
                return false
            }
        }
        return true
    }

    /// How much of a row is picture. A decoder that is a program leaves room
    /// after it, half the row and more, and what is in there can be anything.
    private static func bytesInARow(of picture: CVPixelBuffer, plane: Int) -> Int? {
        guard let format = CVPixelFormatDescriptionCreateWithPixelFormatType(
            kCFAllocatorDefault, CVPixelBufferGetPixelFormatType(picture)) as? [String: Any]
        else { return nil }
        let planes = format[kCVPixelFormatPlanes as String] as? [[String: Any]]
        guard let bits = (planes?[plane] ?? format)[kCVPixelFormatBitsPerBlock as String] as? Int
        else { return nil }
        let width = planes == nil
            ? CVPixelBufferGetWidth(picture) : CVPixelBufferGetWidthOfPlane(picture, plane)
        return width * bits / 8
    }
}

/// Takes a stream of one source as it comes over the network, and counts what
/// is shown of it.
private final class StreamReceiver: @unchecked Sendable {
    let manager = VideoStreamManager()
    private let lock = NSLock()
    private var shownCount = 0
    private var sequence: UInt16 = 0

    init(width: Int, height: Int) {
        manager.startStream(
            streamID: 1, width: width, height: height,
            usesDecodingOrderNumbers: false, numberOfTiles: 1
        ) { [weak self] _, _ in
            guard let self else { return }
            lock.withLock { self.shownCount += 1 }
        }
    }

    var shown: Int { lock.withLock { shownCount } }

    func send(_ units: [Data], endsThePicture: Bool = true) {
        for (index, unit) in units.enumerated() {
            let isLast = endsThePicture && index == units.count - 1
            let markerAndType: UInt8 = (isLast ? 0x80 : 0) | 100
            let header: [UInt8] = [
                0x80, markerAndType,
                UInt8(sequence >> 8), UInt8(sequence & 0xff),
                0, 0, 0, 1,
                0, 0, 0, 7,
            ]
            var packet = Data(header)
            packet.append(unit)
            sequence &+= 1
            manager.feedRTPData(packet)
        }
    }

    func lose(_ pictures: ArraySlice<[Data]>) {
        sequence &+= UInt16(pictures.reduce(0) { $0 + $1.count })
    }

    func waitForPictures(_ count: Int) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while shown < count, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    }

    /// Long enough for a picture that is going to be shown to have been.
    func settle() { Thread.sleep(forTimeInterval: 0.2) }
}

private extension VideoStreamWatch {
    mutating func observe(_ receiver: StreamReceiver, at now: UInt64) -> Action {
        let progress = receiver.manager.decodeProgress
        return observe(
            arrived: progress.arrivedPictureCount, submitted: progress.submittedFrameCount,
            shown: UInt64(receiver.shown), nowNanos: now)
    }
}

private final class DecodedPictureBox: @unchecked Sendable {
    private(set) var status: OSStatus = noErr
    private(set) var picture: CVPixelBuffer?
    func set(status: OSStatus, picture: CVPixelBuffer?) {
        self.status = status
        self.picture = picture
    }
}

private final class Collected<Value>: @unchecked Sendable {
    private(set) var value: Value?
    func set(_ value: Value) { self.value = value }
}

private extension Data {
    init(hexString hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
