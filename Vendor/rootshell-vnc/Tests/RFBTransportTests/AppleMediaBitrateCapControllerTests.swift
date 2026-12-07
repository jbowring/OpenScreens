import XCTest
@testable import RFBTransport

final class AppleMediaBitrateCapControllerTests: XCTestCase {
    /// This helper feeds one call every 50 ms from `start` for `seconds`, and
    /// returns every decision with its time.
    private func run(
        _ controller: inout AppleMediaBitrateCapController,
        from start: Double,
        seconds: Double,
        lostPerCall: Int,
        receivedKbps: Double
    ) -> [(time: Double, cap: Double?)] {
        var decisions: [(Double, Double?)] = []
        var now = start
        while now < start + seconds {
            if let decision = controller.update(now: now, lostPackets: lostPerCall, receivedKbps: receivedKbps) {
                decisions.append((now, decision))
            }
            now += 0.05
        }
        return decisions
    }

    func testCleanPathNeverCaps() {
        var controller = AppleMediaBitrateCapController()
        XCTAssertTrue(run(&controller, from: 0, seconds: 120, lostPerCall: 0, receivedKbps: 30_000).isEmpty)
        XCTAssertNil(controller.capBps)
    }

    func testSustainedLossCapsBelowTheMeasuredRate() throws {
        var controller = AppleMediaBitrateCapController()
        // About 1 packet lost every 50 ms, while 22 Mbit/s gets through.
        let decisions = run(&controller, from: 0, seconds: 3, lostPerCall: 1, receivedKbps: 22_000)
        XCTAssertEqual(decisions.count, 1)
        let cap = try XCTUnwrap(decisions.first?.cap)
        XCTAssertEqual(cap, 22_000_000 * 0.75, accuracy: 1)
    }

    func testOneLostPacketEverySecondCaps() throws {
        var controller = AppleMediaBitrateCapController()
        var decision: Double??
        var now = 0.0
        // One packet is lost every second, while 18 Mbit/s gets through.
        while now < 10, decision == nil {
            let lost = Int((now * 20).rounded()) % 20 == 0 ? 1 : 0
            decision = controller.update(now: now, lostPackets: lost, receivedKbps: 18_000)
            now += 0.05
        }
        XCTAssertEqual(try XCTUnwrap(try XCTUnwrap(decision)), 18_000_000 * 0.75, accuracy: 1)
    }

    func testStrayLossDoesNotCap() {
        var controller = AppleMediaBitrateCapController()
        var decisions = 0
        var now = 0.0
        // Three packets lost in one window every two seconds.
        while now < 60 {
            let lost = Int(now * 20) % 40 == 0 ? 3 : 0
            if controller.update(now: now, lostPackets: lost, receivedKbps: 20_000) != nil { decisions += 1 }
            now += 0.05
        }
        XCTAssertEqual(decisions, 0)
    }

    func testLossAfterACapLowersItFurther() throws {
        var controller = AppleMediaBitrateCapController()
        _ = run(&controller, from: 0, seconds: 3, lostPerCall: 1, receivedKbps: 22_000)
        let first = try XCTUnwrap(controller.capBps)
        // Loss inside the settle time is ignored, then counts again.
        let decisions = run(&controller, from: 3, seconds: 10, lostPerCall: 1, receivedKbps: 16_000)
        XCTAssertEqual(decisions.count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(decisions.first?.time), 3 + AppleMediaBitrateCapController.settleSeconds)
        XCTAssertLessThanOrEqual(try XCTUnwrap(controller.capBps), first * 0.85 + 1)
    }

    func testCleanTimeRaisesTheCapAndAFailedRaiseWaitsLonger() throws {
        var controller = AppleMediaBitrateCapController()
        _ = run(&controller, from: 0, seconds: 3, lostPerCall: 1, receivedKbps: 20_000)
        let lowered = try XCTUnwrap(controller.capBps)

        // The first raise comes 30 s after the cap, at about 33 s.
        var raises = run(&controller, from: 3, seconds: 34, lostPerCall: 0, receivedKbps: 10_000)
        XCTAssertEqual(raises.count, 1)
        XCTAssertEqual(try XCTUnwrap(raises.first?.cap), lowered * 1.25, accuracy: 1)
        let raiseTime = raises[0].time

        // The raise meets congestion once the settle time is over, so the cap
        // drops again within 20 s of the raise.
        // The loss stops inside the settle time after the lower.
        let lowers = run(&controller, from: 37, seconds: 8, lostPerCall: 1, receivedKbps: 18_000)
        XCTAssertEqual(lowers.count, 1)
        let lowerTime = try XCTUnwrap(lowers.first?.time)
        XCTAssertLessThan(lowerTime - raiseTime, AppleMediaBitrateCapController.failedRaiseSeconds)

        // The next raise waits 60 s from the lower, instead of 30 s.
        raises = run(&controller, from: 45, seconds: lowerTime + 59 - 45, lostPerCall: 0, receivedKbps: 10_000)
        XCTAssertTrue(raises.isEmpty, "the second raise waits twice as long: \(raises)")
        raises = run(&controller, from: lowerTime + 59, seconds: 3, lostPerCall: 0, receivedKbps: 10_000)
        XCTAssertEqual(raises.count, 1)
    }

    func testRaisingPastTheTopRemovesTheCap() {
        var controller = AppleMediaBitrateCapController()
        _ = run(&controller, from: 0, seconds: 3, lostPerCall: 1, receivedKbps: 60_000)
        XCTAssertEqual(controller.capBps ?? 0, 45_000_000, accuracy: 1)
        // 45 -> 56.25 Mbit/s, then past 60 Mbit/s, which removes the cap.
        let decisions = run(&controller, from: 3, seconds: 70, lostPerCall: 0, receivedKbps: 10_000)
        XCTAssertEqual(decisions.count, 2)
        XCTAssertEqual(decisions.first?.cap ?? 0, 56_250_000, accuracy: 1)
        XCTAssertNil(controller.capBps)
    }

    func testLossJustAfterAGenerationStartsIsIgnored() {
        var controller = AppleMediaBitrateCapController()
        controller.noteMediaGeneration(now: 0)
        XCTAssertTrue(run(&controller, from: 0, seconds: 9.9, lostPerCall: 1, receivedKbps: 22_000).isEmpty)
        XCTAssertEqual(run(&controller, from: 10, seconds: 3, lostPerCall: 1, receivedKbps: 22_000).count, 1)
    }
}
