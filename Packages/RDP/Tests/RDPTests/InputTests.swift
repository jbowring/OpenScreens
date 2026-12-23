import Foundation
import Testing
@testable import RDP

@Suite("Keyboard")
struct KeyboardTests {

    @Test func charactersGoAsUnicodeWhateverTheLayout() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0x0100_015F, down: true) == [.unicode(0x015F, released: false)])   // ş
        #expect(keyboard.key(0x0100_015F, down: false) == [.unicode(0x015F, released: true)])
        #expect(keyboard.key(0x40, down: true) == [.unicode(0x40, released: false)])            // @
    }

    @Test func charactersBeyondTheBasicPlaneGoAsSurrogatePairs() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0x0101_F600, down: true) == [
            .unicode(0xD83D, released: false), .unicode(0xDE00, released: false),
        ])
        #expect(keyboard.key(0x0101_F600, down: false) == [
            .unicode(0xD83D, released: true), .unicode(0xDE00, released: true),
        ])
    }

    @Test func keysThatTypeNothingGoAsScanCodes() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0xFF0D, down: true) == [.scancode(0x1C, extended: false, released: false)])  // Return
        #expect(keyboard.key(0xFF52, down: true) == [.scancode(0x48, extended: true, released: false)])   // Up
        #expect(keyboard.key(0xFFEB, down: true) == [.scancode(0x5B, extended: true, released: false)])   // Super_L
        #expect(keyboard.key(0x20, down: true) == [.scancode(0x39, extended: false, released: false)])    // space
    }

    @Test func aShortcutIsTheKeyNotTheCharacter() {
        var keyboard = RDPKeyboard()
        _ = keyboard.key(0xFFE3, down: true)  // Control_L
        // c by its US place when nothing else is known, by its own when it is.
        #expect(keyboard.key(0x63, down: true) == [.scancode(0x2E, extended: false, released: false)])
        #expect(keyboard.key(0x63, down: false) == [.scancode(0x2E, extended: false, released: true)])
        // On an AZERTY keyboard 'a' is where a US keyboard has 'q'.
        #expect(keyboard.key(0x61, down: true, macKeyCode: 0x0C) == [.scancode(0x10, extended: false, released: false)])
        _ = keyboard.key(0xFFE3, down: false)
        #expect(keyboard.key(0x64, down: true) == [.unicode(0x64, released: false)])
    }

    @Test func byPositionEveryKeyWithAPlaceIsThatKey() {
        var keyboard = RDPKeyboard(byPosition: true)
        // 'ı' typed on a Turkish keyboard, at the place of the US 'i'.
        #expect(keyboard.key(0x0100_0131, down: true, macKeyCode: 0x22) == [.scancode(0x17, extended: false, released: false)])
    }

    @Test func aKeyIsReleasedAsItWasPressed() {
        var keyboard = RDPKeyboard()
        _ = keyboard.key(0xFFE3, down: true)
        _ = keyboard.key(0x76, down: true)   // v, as a scan code under Control
        _ = keyboard.key(0xFFE3, down: false)
        // Control is up again, but v went down as a key and comes up as one.
        #expect(keyboard.key(0x76, down: false) == [.scancode(0x2F, extended: false, released: true)])
    }

    @Test func capitalsGoWithoutShift() {
        // Five Shifts with only characters between them make Windows offer
        // Sticky Keys; a character sent as Unicode needs no Shift.
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0xFFE1, down: true).isEmpty)
        #expect(keyboard.key(0x41, down: true) == [.unicode(0x41, released: false)])
        #expect(keyboard.key(0x41, down: false) == [.unicode(0x41, released: true)])
        #expect(keyboard.key(0xFFE1, down: false).isEmpty)
    }

    @Test func aKeyThatGoesByScanCodeGetsTheShiftHeldBack() {
        var keyboard = RDPKeyboard()
        _ = keyboard.key(0xFFE1, down: true)
        _ = keyboard.key(0x21, down: true)   // !, as Unicode
        // Shift and an arrow select.
        #expect(keyboard.key(0xFF51, down: true) == [
            .scancode(0x2A, extended: false, released: false), .scancode(0x4B, extended: true, released: false),
        ])
        #expect(keyboard.key(0xFF51, down: false) == [.scancode(0x4B, extended: true, released: true)])
        #expect(keyboard.key(0xFFE1, down: false) == [.scancode(0x2A, extended: false, released: true)])
    }

    @Test func aShortcutWithShiftHasTheShift() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0xFFE3, down: true) == [.scancode(0x1D, extended: false, released: false)])
        #expect(keyboard.key(0xFFE1, down: true).isEmpty)
        #expect(keyboard.key(0x53, down: true) == [
            .scancode(0x2A, extended: false, released: false), .scancode(0x1F, extended: false, released: false),
        ])
    }

    @Test func byPositionShiftIsAKeyLikeAnyOther() {
        var keyboard = RDPKeyboard(byPosition: true)
        #expect(keyboard.key(0xFFE1, down: true) == [.scancode(0x2A, extended: false, released: false)])
    }

    @Test func aHeldBackShiftGoesBeforeAClickOrTheWheel() {
        var keyboard = RDPKeyboard()
        _ = keyboard.key(0xFFE1, down: true)
        #expect(keyboard.sendHeldBackModifiers() == [.scancode(0x2A, extended: false, released: false)])
        #expect(keyboard.sendHeldBackModifiers().isEmpty)
        #expect(keyboard.key(0xFFE1, down: false) == [.scancode(0x2A, extended: false, released: true)])
    }

    @Test func releaseAllLetsGoOfEverything() {
        var keyboard = RDPKeyboard()
        _ = keyboard.key(0xFFE3, down: true)
        _ = keyboard.key(0x41, down: true)
        let released = keyboard.releaseAll()
        #expect(released.count == 2)
        #expect(released.allSatisfy { if case .scancode(_, _, true) = $0 { true } else if case .unicode(_, true) = $0 { true } else { false } })
        #expect(keyboard.releaseAll().isEmpty)
    }

    @Test func pauseIsTheExtendedOneSequence() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0xFF13, down: true) == [
            .scancodeExtended1(0x1D, released: false), .scancode(0x45, extended: false, released: false),
        ])
    }

    @Test func capsLockIsALockStateAndNumLockStaysOn() {
        var keyboard = RDPKeyboard()
        #expect(keyboard.key(0xFFE5, down: true) == [.synchronize(toggles: 0x06)])
        #expect(keyboard.key(0xFFE5, down: false) == [.synchronize(toggles: 0x02)])
    }

    @Test func everyMacKeyMapsToADifferentPlace() {
        // Two Mac keys landing on the same PC key would make one of them
        // impossible to tell apart by position.
        var seen: [Scancode: UInt16] = [:]
        for (code, scancode) in Scancode.macKeyCodes {
            #expect(seen[scancode] == nil, "Mac key \(code) and \(seen[scancode] ?? 0) both map to \(scancode)")
            seen[scancode] = code
        }
    }
}

@Suite("Mouse")
struct MouseTests {

    @Test func buttonsGoDownAndUpWhereThePointerIs() {
        var mouse = RDPMouse()
        #expect(mouse.pointer(buttonMask: 0, x: 10, y: 20) == [.mouse(flags: PointerFlags.move, x: 10, y: 20)])
        #expect(mouse.pointer(buttonMask: 1, x: 10, y: 20) == [.mouse(flags: PointerFlags.button1 | PointerFlags.down, x: 10, y: 20)])
        #expect(mouse.pointer(buttonMask: 1 | 4, x: 11, y: 20) == [.mouse(flags: PointerFlags.button2 | PointerFlags.down, x: 11, y: 20)])
        #expect(mouse.pointer(buttonMask: 0, x: 11, y: 20) == [
            .mouse(flags: PointerFlags.button1, x: 11, y: 20),
            .mouse(flags: PointerFlags.button2, x: 11, y: 20),
        ])
    }

    @Test func theMiddleButtonIsButtonThree() {
        var mouse = RDPMouse()
        #expect(mouse.pointer(buttonMask: 2, x: 0, y: 0) == [.mouse(flags: PointerFlags.button3 | PointerFlags.down, x: 0, y: 0)])
    }

    @Test func wheelTurnsAreNineBitTwosComplement() {
        let mouse = RDPMouse()
        let up: UInt16 = 0x0200 | 120
        let down: UInt16 = 0x0200 | 0x0188
        let left: UInt16 = 0x0400 | 0x0100 | 0xE2
        #expect(mouse.wheel(vertical: 120, horizontal: 0, x: 1, y: 2) == [.mouse(flags: up, x: 1, y: 2)])
        #expect(mouse.wheel(vertical: -120, horizontal: 0, x: 1, y: 2) == [.mouse(flags: down, x: 1, y: 2)])
        // More than one event can carry is sent as several.
        #expect(mouse.wheel(vertical: 600, horizontal: 0, x: 0, y: 0).count == 3)
        #expect(mouse.wheel(vertical: 0, horizontal: -30, x: 0, y: 0) == [.mouse(flags: left, x: 0, y: 0)])
    }
}

@Suite("Input PDUs")
struct InputPDUTests {

    @Test func aFastPathPDUCountsItsEventsInTheHeader() {
        let pdu = InputPDU.fastPath([.scancode(0x1E, extended: false, released: false), .unicode(0x015F, released: true)])
        // Two events in the header, seven bytes in all; the scan code, then
        // the release of 'ş'.
        #expect(Array(pdu) == [0x08, 0x07, 0x00, 0x1E, 0x81, 0x5F, 0x01])
    }

    @Test func moreThanFifteenEventsAreCountedAfterTheLength() {
        let events = Array(repeating: RDPInputEvent.scancode(0x1E, extended: false, released: false), count: 16)
        let pdu = Array(InputPDU.fastPath(events))
        #expect(pdu[0] == 0x00)
        #expect(pdu[1] == UInt8(3 + 32))
        #expect(pdu[2] == 16)
        #expect(pdu.count == 35)
    }

    @Test func aLongPDUHasATwoByteLength() {
        let events = Array(repeating: RDPInputEvent.mouse(flags: PointerFlags.move, x: 1, y: 2), count: 40)
        let pdu = Array(InputPDU.fastPath(events))
        let length = Int(pdu[1] & 0x7F) << 8 | Int(pdu[2])
        #expect(pdu[1] & 0x80 != 0)
        #expect(length == pdu.count)
    }

    @Test func slowPathEventsAreSixBytesAfterTheirTime() {
        let body = InputPDU.slowPathBody([.scancode(0x1C, extended: true, released: true)])
        #expect(body == [1, 0, 0, 0, 0, 0, 0, 0, 0x04, 0x00, 0x00, 0x81, 0x1C, 0x00, 0x00, 0x00])
    }
}
