import Foundation
import Testing
@testable import RDP

/// Whole sessions, against a server kept in memory.
@Suite("Sessions", .timeLimit(.minutes(1)))
struct SessionTests {

    @Test func aSessionStartsAndEnds() async throws {
        let session = try await TestSession.start(width: 800, height: 600)
        #expect(await session.client.desktopSize.map { [$0.width, $0.height] } == [800, 600])
        await session.client.disconnect()
        #expect(await comesTrue { await session.stream.outgoing.isClosed })
    }

    @Test func whatHasBeenReadIsNotKept() async throws {
        let session = try await TestSession.start()
        // Where the pointer is, which the client leaves alone, in updates
        // padded to 10 KB: 2 MB in all.
        let update = [0x10, 0, 0x20, 0] + [UInt8](repeating: 0, count: 10_000)
        for _ in 0..<200 { try await session.server.sendUpdates([(0x8, update)]) }
        #expect(await comesTrue { await session.client.statistics.bytesReceived > 2_000_000 })
        // `Data` counts from where it began, and what was before its start
        // is still in memory.
        #expect(await session.client.inbound.startIndex < 100_000)
    }

    // MARK: Connecting

    /// A computer that is asleep, or a tunnel whose password is asked for,
    /// takes a while to be dialled, and that is when people cancel.
    @Test func aConnectionCancelledWhileItIsDialledSendsNothing() async throws {
        let (clientEnd, serverEnd) = TestStream.pair()
        let gate = TestGate()
        let client = RDPClient(
            configuration: .test, dial: { await gate.pass(); return clientEnd }, trust: { _ in true })
        let connecting = Task { try await client.connect() }
        #expect(await comesTrue { await gate.hasBeenReached })
        await client.disconnect()
        await gate.open()
        #expect(await comesTrue(within: .seconds(2)) { await clientEnd.outgoing.isClosed })
        #expect(await clientEnd.outgoing.byteCount == 0)
        await serverEnd.close()     // lets go of a client that went on
        await #expect(throws: RDPError.connectionClosed) { try await connecting.value }
    }

    @Test func aConnectionCancelledBeforeItIsMadeIsNotDialled() async {
        let client = RDPClient(
            configuration: .test,
            dial: { throw RDPError.unsupported("this should not be dialled") }, trust: { _ in true })
        await client.disconnect()
        await #expect(throws: RDPError.connectionClosed) { try await client.connect() }
    }

    /// The certificate Windows makes for Remote Desktop is not for the key
    /// exchange that is offered first. The one it is for takes another
    /// connection, and is offered first from then on.
    @Test func aPCWithItsOwnCertificateIsConnectedToASecondTime() async throws {
        let refused = TestStream.pair(), first = TestStream.pair(), later = TestStream.pair()
        let configuration = RDPConfiguration(host: "windows-\(UUID())", username: "someone", password: "")
        let dialled = DialledInTurn([refused.client, first.client, later.client])

        let client = RDPClient(
            configuration: configuration, dial: { try await dialled.next() }, trust: { _ in true })
        let refusing = Task {
            let server = TestServer(refused.server)
            try await server.acceptConnectionRequest()
            try await server.startTLS(likeWindows: true)
            _ = try await server.next()
        }
        async let accepted: Void = TestServer(first.server).accept(likeWindows: true)
        try await client.connect()
        try await accepted
        #expect(await dialled.count == 2)
        #expect(await refused.client.outgoing.isClosed)
        await #expect(throws: (any Error).self) { try await refusing.value }
        await client.disconnect()

        let next = RDPClient(
            configuration: configuration, dial: { try await dialled.next() }, trust: { _ in true })
        async let acceptedAgain: Void = TestServer(later.server).accept(likeWindows: true)
        try await next.connect()
        try await acceptedAgain
        #expect(await dialled.count == 3)
        await next.disconnect()
    }

    private actor DialledInTurn {
        private var streams: [TestStream]
        private(set) var count = 0
        init(_ streams: [TestStream]) { self.streams = streams }
        func next() throws -> TestStream {
            guard !streams.isEmpty else { throw RDPError.connectionClosed }
            count += 1
            return streams.removeFirst()
        }
    }

    /// Whoever reads them would wait for good otherwise, and keep the client
    /// with it.
    @Test func eventsEndWhenConnectingFails() async throws {
        let client = RDPClient(
            configuration: .test, dial: { throw RDPError.connectionClosed }, trust: { _ in true })
        let events = TestEvents(of: client)
        await #expect(throws: RDPError.connectionClosed) { try await client.connect() }
        #expect(await comesTrue(within: .seconds(2)) { await events.haveEnded })
    }

    enum Step: CaseIterable { case security, tls, account, channels, session }

    /// The computer took the connection, or something on the way to it did,
    /// and then nothing comes.
    @Test(arguments: Step.allCases)
    func aServerThatStopsAnsweringIsGivenUpOn(at step: Step) async throws {
        let (clientEnd, serverEnd) = TestStream.pair()
        let client = RDPClient(
            configuration: RDPConfiguration(host: "openscreens-test", username: "someone", password: "secret"),
            dial: { clientEnd }, trust: { _ in true })
        await client.setPatience(.init(answer: .milliseconds(300), work: .milliseconds(300)))
        let events = TestEvents(of: client)
        let server = TestServer(serverEnd)
        let serving = Task {
            if step == .security { return }
            try await server.acceptConnectionRequest(selecting: step == .account ? .hybrid : .ssl)
            if step == .tls { return }
            try await server.startTLS()
            if step == .session { try await server.acceptAccount() }
            _ = try await server.next()
        }
        await #expect(throws: RDPError.timedOut) { try await client.connect() }
        #expect(await comesTrue { await clientEnd.outgoing.isClosed })
        if step == .session { #expect(await events.end() == .timedOut) }
        _ = await serving.result
    }

    /// Someone may have to look a certificate up, or to get to the keyboard
    /// first.
    @Test func theUserIsNotHurried() async throws {
        let (clientEnd, serverEnd) = TestStream.pair()
        let client = RDPClient(
            configuration: .test,
            dial: { try await Task.sleep(for: .milliseconds(600)); return clientEnd },
            trust: { _ in (try? await Task.sleep(for: .milliseconds(600))) != nil })
        await client.setPatience(.init(answer: .milliseconds(500), work: .milliseconds(500)))
        let server = TestServer(serverEnd)
        async let accepted: Void = server.accept()
        try await client.connect()
        try await accepted
        // Nor is a session that is up, when nothing happens in it.
        try await Task.sleep(for: .milliseconds(600))
        #expect(await !clientEnd.outgoing.isClosed)
        await client.disconnect()
    }

    /// Longer than its field in the protocol, so that it could not be sent.
    @Test func aPagePastedForThePasswordIsNotOne() async throws {
        let page = String(repeating: "All work and no play. ", count: 2000)
        for configuration in [
            RDPConfiguration(host: "openscreens-test", username: "someone", password: page),
            RDPConfiguration(host: "openscreens-test", username: page, password: "secret"),
        ] {
            let client = RDPClient(
                configuration: configuration,
                dial: { throw RDPError.unsupported("this should not be dialled") }, trust: { _ in true })
            await #expect(throws: RDPError.authenticationFailed(status: nil)) { try await client.connect() }
        }
    }

    // MARK: Ending

    /// The stream is the app's, and so is its error when the connection is
    /// reset rather than closed.
    @Test(arguments: [(5, .ended(reason: 5)), (0, .connectionClosed)] as [(UInt8, RDPError)])
    func aResetConnectionIsAClosedOne(errorInfo: UInt8, reason: RDPError) async throws {
        struct ConnectionReset: Error {}
        let session = try await TestSession.start()
        try await session.server.sendShareData(.setErrorInfo, [errorInfo, 0, 0, 0])
        await session.stream.incoming.close(with: ConnectionReset())
        #expect(await session.events.end() == reason)
    }

    /// Nothing is sent then, the goodbye included, until the connection is
    /// closed. Whoever closes the window waits for that.
    @Test func aServerThatHasStoppedReadingDoesNotKeepASessionOpen() async throws {
        let session = try await TestSession.start()
        await session.stream.outgoing.holdUp()
        let start = ContinuousClock.now
        await session.client.disconnect()
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(await comesTrue(within: .seconds(3)) { await session.stream.outgoing.isClosed })
        await session.stream.close()
    }

    /// Text is typed at a pace Windows can follow, which takes 30 seconds for
    /// a thousand characters.
    @Test func textBeingTypedDoesNotKeepASessionOpen() async throws {
        let session = try await TestSession.start()
        let typing = Task {
            try await session.client.send(String(repeating: "a", count: 300).unicodeScalars.flatMap {
                [.key(keysym: $0.value, down: true, macKeyCode: nil), .key(keysym: $0.value, down: false, macKeyCode: nil)]
            })
        }
        guard case .input = try await session.server.next() else {
            Issue.record("nothing was typed")
            return
        }
        let start = ContinuousClock.now
        await session.client.disconnect()
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(await comesTrue(within: .seconds(3)) { await session.stream.outgoing.isClosed })
        _ = await typing.result
    }

    // MARK: Sizes

    @Test func aDesktopTooLargeToKeepIsRefused() async throws {
        await #expect(throws: RDPError.malformed("a desktop of 40000 by 40000 pixels")) {
            _ = try await TestSession.start(width: 40_000, height: 40_000)
        }
    }

    @Test func severalScreensSideBySideAreNotTooLarge() {
        #expect(Framebuffer.canHold(width: 3 * 5120, height: 2880))
        #expect(Framebuffer.canHold(width: 8192, height: 8192))
        #expect(!Framebuffer.canHold(width: 65_535, height: 65_535))
    }

    /// A few bytes can stand for a bitmap of any size, and room is made for
    /// all of it before they are looked at. These end before their first
    /// pixel, which would end the session.
    @Test(arguments: [(32, [0x10]), (16, [0x60, 0, 0])] as [(Int, [UInt8])])
    func aBitmapLargerThanTheDesktopIsLeftOut(bitsPerPixel: Int, data: [UInt8]) async throws {
        let session = try await TestSession.start(width: 640, height: 480)
        try await session.server.sendBitmap(
            width: 640, height: 1024, bitsPerPixel: bitsPerPixel, compressed: true, data)
        try await session.server.sendBitmap(
            width: 8, height: 8, bitsPerPixel: 24, compressed: false, [UInt8](repeating: 0x55, count: 8 * 8 * 3))
        #expect(await session.events.include(within: .seconds(3)) { if case .picture = $0 { true } else { false } })
        let snapshot = try #require(await session.client.snapshot())
        #expect(Array(snapshot.bgra[0..<4]) == [0x55, 0x55, 0x55, 0xFF])
        await session.client.disconnect()
    }

    @Test func aWholeDesktopMayComeInParts() async throws {
        let session = try await TestSession.start(width: 640, height: 480)
        var command = WireWriter()
        command.u16le(1)                                        // set surface bits
        command.u16le(0); command.u16le(0); command.u16le(640); command.u16le(480)
        command.u8(32); command.zeros(3)
        command.u16le(640); command.u16le(480); command.u32le(640 * 480 * 4)
        command.bytes([UInt8](repeating: 0x77, count: 640 * 480 * 4))
        try await session.server.sendInParts(code: 0x4, Array(command.data))
        #expect(await session.events.include { if case .picture = $0 { true } else { false } })
        #expect(await session.client.snapshot()?.bgra.allSatisfy { $0 == 0x77 } == true)
        await session.client.disconnect()
    }

    // MARK: Pictures

    /// The next frame the client says it is done with.
    private func acknowledgedFrame(_ server: TestServer) async throws -> UInt8? {
        while true {
            guard case .shareData(SharePDU.DataType.frameAcknowledge.rawValue, let body) = try await server.next() else { continue }
            return body.first
        }
    }

    @Test func aWholeFrameMayComeInOneUpdate() async throws {
        let session = try await TestSession.start()
        let rect = RDPRect(x: 3, y: 5, width: 4, height: 2)
        let pixels = [UInt8](0..<32)
        try await session.server.sendUpdates([(0x4, TestServer.frameMarker(begins: true, 7)
            + TestServer.surfaceBits(rect, bgra: pixels) + TestServer.frameMarker(begins: false, 7))])
        #expect(await session.events.include { if case .picture = $0 { true } else { false } })
        let updates = await session.client.takeUpdates()
        #expect(updates.map(\.0) == [rect])
        #expect(updates.map(\.1) == [Data(pixels)])
        #expect(try await acknowledgedFrame(session.server) == 7)
        await session.client.disconnect()
    }

    @Test func aFrameMayEndWhereTheNextBegins() async throws {
        let session = try await TestSession.start()
        try await session.server.sendUpdates([(0x4, TestServer.frameMarker(begins: true, 1))])
        try await session.server.sendUpdates([(0x4, TestServer.surfaceBits(
            RDPRect(x: 0, y: 0, width: 1, height: 1), bgra: [1, 2, 3, 4]))])
        try await session.server.sendUpdates([(
            0x4, TestServer.frameMarker(begins: false, 1) + TestServer.frameMarker(begins: true, 2))])
        #expect(await session.events.include(within: .seconds(2)) { if case .picture = $0 { true } else { false } })
        #expect(await session.client.takeUpdates().count == 1)
        await session.client.disconnect()
    }

    /// The pointer before it stays. It is no reason to end a session.
    @Test func aPointerThatCannotBeReadIsLeftOut() async throws {
        let session = try await TestSession.start()
        try await session.server.sendPointer(cacheIndex: 1, bitsPerPixel: 7)
        try await session.server.sendPointer(cacheIndex: 2)
        #expect(await session.events.include(within: .seconds(2)) {
            if case .pointer(.shape(_, 2)) = $0 { true } else { false }
        })
        #expect(await session.events.all.filter { if case .pointer = $0 { true } else { false } }.count == 1)
        await session.client.disconnect()
    }

    // MARK: Input

    /// The next input the client sends, as the events of a fast-path PDU.
    private func input(_ server: TestServer) async throws -> [UInt8] {
        while true {
            if case .input(_, let events) = try await server.next() { return events }
        }
    }

    /// Takes the session to where the server has said that its desktop is
    /// being made again, and the client has heard.
    private func deactivate(_ session: TestSession) async throws {
        try await session.server.sendDeactivateAll()
        try await session.server.sendShareData(.playSound, [UInt8](repeating: 0, count: 8))
        #expect(await session.events.include { if case .bell = $0 { true } else { false } })
    }

    /// For a new size, a PC makes its desktop again. It then starts with no
    /// key down, and with the lock keys as it is told.
    @Test func afterAResizeThePCKnowsWhichKeysAreDown() async throws {
        let session = try await TestSession.start()
        try await session.client.send([
            .key(keysym: 0xFFE5, down: true, macKeyCode: nil),      // Caps Lock
            .key(keysym: 0xFFE1, down: true, macKeyCode: nil),      // Shift
            .key(keysym: 0xFF53, down: true, macKeyCode: nil),      // Right
            .pointer(buttonMask: 1, x: 10, y: 20),
        ], keysByPosition: true)
        #expect(try await input(session.server) == [
            0x66, 0x00, 0x2A, 0x02, 0x4D, 0x20, 0x00, 0x90, 10, 0, 20, 0,
        ])

        try await deactivate(session)
        // Let go of the button while the PC does not listen.
        try await session.client.send([.pointer(buttonMask: 0, x: 11, y: 20)], keysByPosition: true)
        try await session.server.activate(width: 800, height: 600)
        // The locks, the button up, and Shift down. Right again would be as
        // if it had been pressed twice.
        #expect(try await input(session.server) == [0x66, 0x20, 0x00, 0x10, 11, 0, 20, 0, 0x00, 0x2A])
        await session.client.disconnect()
    }

    /// An event of the wheel turns it by 255 at most, two notches and a bit,
    /// and a PDU counts its events in a byte.
    @Test func aLongScrollIsSentInParts() async throws {
        let session = try await TestSession.start()
        async let scrolling: Void = session.client.wheel(vertical: 300 * 255, horizontal: 0, x: 1, y: 2)
        var counts: [Int] = []
        while counts.reduce(0, +) < 300 {
            if case .input(let count, _) = try await session.server.next() { counts.append(count) }
        }
        #expect(counts == [255, 45])
        try await scrolling
        await session.client.disconnect()
    }

    /// The PC takes no input while it makes its desktop again.
    @Test func aTextTypedDuringAResizeWaits() async throws {
        let session = try await TestSession.start()
        let text = Array(UInt16(0x61)...0x6C)
        let typing = Task {
            try await session.client.sendInput(text.map { .unicode($0, released: false) })
            await session.client.disconnect()
        }
        var typed = try await input(session.server)
        try await deactivate(session)
        let sent = await session.stream.outgoing.byteCount
        try await Task.sleep(for: .milliseconds(100))
        #expect(await session.stream.outgoing.byteCount == sent)
        typed += try await session.server.activate(width: 800, height: 600)

        // The locks come first, then the rest of the text, up to the goodbye.
        var input: [UInt8] = []
        while case .input(_, let events) = try await session.server.next() { input += events }
        #expect(input.first == 0x62)
        #expect((typed + input.dropFirst()).starts(with: text.flatMap { [0x80, UInt8($0), 0] }))
        try await typing.value
    }

    @Test func aTextThatStillWaitsEndsWithTheSession() async throws {
        let session = try await TestSession.start()
        let typing = Task {
            try await session.client.sendInput((0..<200).map { _ in .unicode(0x61, released: false) })
        }
        _ = try await input(session.server)
        try await deactivate(session)
        try await Task.sleep(for: .milliseconds(50))
        await session.client.disconnect()
        await #expect(throws: RDPError.connectionClosed) { try await typing.value }
    }

    /// A text typed in goes at the pace Windows can follow, and other input
    /// waits until it is done.
    @Test func aResizeWhileATextIsTypedDoesNotStopThePicture() async throws {
        let session = try await TestSession.start()
        let typing = Task {
            try await session.client.sendInput((0..<200).map { _ in .unicode(0x61, released: false) })
        }
        _ = try await input(session.server)
        try await session.server.sendDeactivateAll()
        try await session.server.activate(width: 800, height: 600)
        try await session.server.sendBitmap(
            width: 8, height: 8, bitsPerPixel: 24, compressed: false, [UInt8](repeating: 0x55, count: 8 * 8 * 3))
        #expect(await session.events.include(within: .seconds(2)) { if case .picture = $0 { true } else { false } })
        await session.stream.close()
        _ = await typing.result
    }

    // MARK: The clipboard

    /// A session whose PC may ask for this text.
    private func session(offering text: String, chunkSize: UInt32 = 1600) async throws -> TestSession {
        let session = try await TestSession.start(chunkSize: chunkSize)
        try await session.client.setClipboard(text: text)
        try await session.server.sendMessage(on: TestServer.clipboardChannel, ClipboardChannel.pdu(.monitorReady))
        _ = try await clipboardChunks(from: session.server, messages: 2)    // what it can do, and what there is
        return session
    }

    private static let textRequest = ClipboardChannel.pdu(.formatDataRequest, [13, 0, 0, 0])

    /// What comes on the clipboard's channel, until so many messages have
    /// ended.
    private func clipboardChunks(
        from server: TestServer, messages: Int
    ) async throws -> [(isFirst: Bool, isLast: Bool, bytes: [UInt8])] {
        var chunks: [(isFirst: Bool, isLast: Bool, bytes: [UInt8])] = []
        while chunks.count(where: \.isLast) < messages {
            guard case .chunk(TestServer.clipboardChannel, _, let flags, let bytes) = try await server.next() else { continue }
            chunks.append((flags & 0x01 != 0, flags & 0x02 != 0, bytes))
        }
        return chunks
    }

    /// The protocol has it between 1,600 and 16,256 bytes.
    @Test(arguments: [(0, 1600), (1600, 1600), (4096, 4096), (0xFFFF_FFFF, 16_256)] as [(UInt32, Int)])
    func aTextIsSentInPartsOfTheRightSize(announced: UInt32, expected: Int) async throws {
        let text = String(repeating: "a long text, ş ğ ", count: 2_500)
        let session = try await session(offering: text, chunkSize: announced)
        try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest)
        let chunks = try await clipboardChunks(from: session.server, messages: 1)
        #expect(chunks.map(\.bytes.count).max() == expected)
        #expect(chunks.flatMap(\.bytes) == ClipboardChannel.pdu(.formatDataResponse, flags: 1, text.utf16LEBytesWithNull))
        await session.client.disconnect()
    }

    /// Someone copies something else while the PC is still being sent what
    /// they copied before.
    @Test func oneTextDoesNotComeInTheMiddleOfAnother() async throws {
        let session = try await session(offering: String(repeating: "x", count: 5_000))
        await session.stream.outgoing.holdUp()
        let sent = await session.client.statistics.bytesSent
        try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest)
        #expect(await comesTrue { await session.client.statistics.bytesSent > sent })
        let copying = Task { try await session.client.setClipboard(text: "something else") }
        try await Task.sleep(for: .milliseconds(50))
        await session.stream.outgoing.letThrough()
        let chunks = try await clipboardChunks(from: session.server, messages: 2)
        for (chunk, next) in zip(chunks, chunks.dropFirst()) { #expect(chunk.isLast == next.isFirst) }
        try await copying.value
        await session.client.disconnect()
    }

    @Test func picturesComeWhileATextIsSent() async throws {
        let session = try await session(offering: String(repeating: "x", count: 5_000))
        await session.stream.outgoing.holdUp()
        try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest)
        try await session.server.sendBitmap(
            width: 8, height: 8, bitsPerPixel: 24, compressed: false, [UInt8](repeating: 0x55, count: 8 * 8 * 3))
        #expect(await session.events.include(within: .seconds(2)) { if case .picture = $0 { true } else { false } })
        await session.stream.outgoing.letThrough()
        await session.client.disconnect()
    }

    @Test func keysAreSentBetweenThePartsOfAText() async throws {
        let session = try await session(offering: String(repeating: "x", count: 40_000))
        await session.stream.outgoing.holdUp()
        let sent = await session.client.statistics.bytesSent
        try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest)
        #expect(await comesTrue { await session.client.statistics.bytesSent > sent })
        let typing = Task { try await session.client.key(0x61, down: true) }
        try await Task.sleep(for: .milliseconds(50))
        await session.stream.outgoing.letThrough()
        var hasKeyCome = false
        while true {
            switch try await session.server.next() {
            case .input: hasKeyCome = true
            case .chunk(_, _, let flags, _) where flags & 0x02 != 0:
                #expect(hasKeyCome)
                try await typing.value
                await session.client.disconnect()
                return
            default: break
            }
        }
    }

    /// A new desktop is taken up with five messages.
    @Test func aTextDoesNotComeBetweenTheAnswersToANewDesktop() async throws {
        let session = try await session(offering: String(repeating: "x", count: 40_000))
        await session.stream.outgoing.holdUp()
        let sent = await session.client.statistics.bytesSent
        try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest)
        #expect(await comesTrue { await session.client.statistics.bytesSent > sent })
        try await session.server.sendDeactivateAll()
        try await session.server.sendDemandActive(width: 800, height: 600)
        try await Task.sleep(for: .milliseconds(50))
        await session.stream.outgoing.letThrough()

        var (order, bytes, isWhole) = ("", 0, false)
        while !isWhole {
            switch try await session.server.next() {
            case .chunk(_, _, let flags, let chunk):
                order += "t"
                bytes += chunk.count
                isWhole = flags & 0x02 != 0
            case .input: break
            default:
                order += "A"
                if order.count(where: { $0 == "A" }) == 5 {
                    try await session.server.sendShareData(.fontMap, [0, 0, 0, 0, 3, 0, 4, 0])
                }
            }
        }
        #expect(order.contains("tAAAAAt"), "\(order)")
        #expect(bytes == 8 + 80_002)
        await session.client.disconnect()
    }

    @Test func aServerThatAsksOverAndOverIsAnsweredOneByOne() async throws {
        let session = try await session(offering: String(repeating: "x", count: 200_000))
        await session.stream.outgoing.holdUp()
        for _ in 0..<12 { try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await session.client.queuedBytes < 2 << 20)     // of 4.8 MB
        await session.stream.outgoing.letThrough()
        let answers = try await clipboardChunks(from: session.server, messages: 12)
        #expect(answers.count(where: \.isFirst) == 12)
        let received: Int = answers.reduce(0) { $0 + $1.bytes.count }
        #expect(received == 12 * (8 + 400_002))
        await session.client.disconnect()
    }

    @Test func aSessionClosedWhileATextIsSentIsLetGoOf() async throws {
        let client = Weakly<RDPClient>()
        try await {
            let session = try await session(offering: String(repeating: "x", count: 200_000))
            client.value = session.client
            await session.stream.outgoing.holdUp()
            for _ in 0..<12 { try await session.server.sendMessage(on: TestServer.clipboardChannel, Self.textRequest) }
            #expect(await comesTrue { await session.client.queuedBytes > 1 << 20 })
            await session.client.disconnect()
        }()
        #expect(await comesTrue { client.value == nil })
    }

    // MARK: What is kept

    @Test func aPointerBeyondTheCacheIsNotKept() async throws {
        let session = try await TestSession.start()
        try await session.server.sendPointer(cacheIndex: 65_535)
        try await session.server.sendPointer(cacheIndex: 24)
        #expect(await session.events.include { if case .pointer(.shape(_, 24)) = $0 { true } else { false } })
        #expect(await session.events.all.filter { if case .pointer = $0 { true } else { false } }.count == 1)
        await session.client.disconnect()
    }

    @Test func aChannelNobodyAskedForIsNotListenedTo() async throws {
        let session = try await TestSession.start()
        try await session.server.sendChunk(on: 1006, total: 1 << 30, flags: 0x01, [1, 2, 3])
        try await session.server.sendShareData(.playSound, [UInt8](repeating: 0, count: 8))
        #expect(await session.events.include { if case .bell = $0 { true } else { false } })
        #expect(await session.client.channelMessages.unfinished.isEmpty)
        await session.client.disconnect()
    }

    @Test func aBitmapMayBePaddedBeyondTheDesktop() async throws {
        let session = try await TestSession.start(width: 650, height: 470)
        try await session.server.sendBitmap(
            width: 704, height: 8, bitsPerPixel: 24, compressed: false, [UInt8](repeating: 0x55, count: 704 * 8 * 3))
        #expect(await session.events.include { if case .picture = $0 { true } else { false } })
        let snapshot = try #require(await session.client.snapshot())
        #expect(Array(snapshot.bgra[(650 * 4 - 4)..<(650 * 4)]) == [0x55, 0x55, 0x55, 0xFF])
        await session.client.disconnect()
    }
}
