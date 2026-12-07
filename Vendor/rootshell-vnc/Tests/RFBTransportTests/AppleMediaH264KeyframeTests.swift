import XCTest
@testable import RFBTransport

/// These tests check the PLI and IDR detection used to start the Mac's H.264 stream.
final class AppleMediaH264KeyframeTests: XCTestCase {
    func testPictureLossIndicationMatchesRFC4585() {
        let packet = appleMediaPictureLossIndicationPacket(
            senderSSRC: 0x0102_0304, mediaSSRC: 0xa0b0_c0d0)
        XCTAssertEqual([UInt8](packet), [
            0x81, 0xce, 0x00, 0x02,
            0x01, 0x02, 0x03, 0x04,
            0xa0, 0xb0, 0xc0, 0xd0,
        ])
    }

    func testDetectsIDRStarts() {
        let header: [UInt8] = [0x80, 0x7b, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1]
        let single: [UInt8] = [0x65, 0x88]
        let fuStart: [UInt8] = [0x7c, 0x85, 0x88]
        let fuMiddle: [UInt8] = [0x7c, 0x05, 0x88]
        let stap: [UInt8] = [0x78, 0x00, 0x02, 0x67, 0x42, 0x00, 0x02, 0x65, 0x88]
        let pSlice: [UInt8] = [0x41, 0x9a]
        let description: [UInt8] = [0x92, 0xe6, 0xc0, 0xa3]
        XCTAssertTrue(appleMediaH264PacketStartsIDR(Data(header + single)))
        XCTAssertTrue(appleMediaH264PacketStartsIDR(Data(header + fuStart)))
        XCTAssertFalse(appleMediaH264PacketStartsIDR(Data(header + fuMiddle)))
        XCTAssertTrue(appleMediaH264PacketStartsIDR(Data(header + stap)))
        XCTAssertFalse(appleMediaH264PacketStartsIDR(Data(header + pSlice)))
        XCTAssertFalse(appleMediaH264PacketStartsIDR(Data(header + description)))
    }

}
