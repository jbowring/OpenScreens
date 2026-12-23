import Foundation
import RDP
import RFBProtocol
import RFBTransport

/// What an RDP session asks for beyond the address and the account.
public struct RDPSessionOptions: Sendable, Equatable {
    /// What this device calls itself in the list of sessions on the server.
    public var clientName: String
    /// The Windows keyboard layout to start in, as a KLID.
    public var keyboardLayout: UInt32
    /// How much Windows scales what it draws, in percent, until a desktop
    /// size is asked for with a scale of its own.
    public var scalePercent: Int
    /// Keys go by their place on the keyboard, and the computer's own layout
    /// decides what they type.
    public var keysByPosition: Bool
    public var clipboard: Bool
    /// How much of Windows' look the session keeps.
    public var look: WindowsLook

    public init(
        clientName: String, keyboardLayout: UInt32, scalePercent: Int = 100,
        keysByPosition: Bool = false, clipboard: Bool = true,
        look: WindowsLook = WindowsLook()
    ) {
        self.clientName = clientName
        self.keyboardLayout = keyboardLayout
        self.scalePercent = scalePercent
        self.keysByPosition = keysByPosition
        self.clipboard = clipboard
        self.look = look
    }
}

/// Runs an RDP session under the engine's session, which shows it, sends it
/// input and reconnects it exactly as it does a VNC one.
///
/// The RDP client keeps the desktop; what changed in it goes up as raw
/// framebuffer rectangles, one update at a time, the next when the engine
/// has applied the last — so a slow screen never queues pictures, it gets
/// the latest one. Pointer shapes go up as the cached alpha cursors a Mac
/// sends, so Windows' shadows and soft edges stay as they are.
public final class RDPSessionDriver: ForeignSessionDriver, @unchecked Sendable {

    public static func factory(options: RDPSessionOptions) -> ForeignSessionFactory {
        { context in RDPSessionDriver(context: context, options: options) }
    }

    private let context: ForeignSessionContext
    private let options: RDPSessionOptions
    private let lock = NSLock()

    // Guarded by `lock`.
    private var client: RDPClient?
    private var emit: (@Sendable (SessionEvent) -> Void)?
    private var wantedSize: (width: Int, height: Int)?
    /// The scale last asked for with a desktop size, if one has been.
    private var wantedScale: Int?
    private var hasDesktop = false
    private var outstandingUpdates = 0
    private var pictureWaiting = false
    private var sentPointers: [UInt32: [UInt8]] = [:]
    private var stopped = false
    private var ended = false
    private var startedAt: Date?
    private var lastStatistics: RDPStatistics?
    private var rateSample: (at: Date, bytes: Int)?
    private var recentBitrate: (kbps: Double, interval: TimeInterval)?
    private var wheelRemainder = (vertical: 0, horizontal: 0)

    private var pump: Task<Void, Never>?

    init(context: ForeignSessionContext, options: RDPSessionOptions) {
        self.context = context
        self.options = options
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Starting

    public func start(emit: @escaping @Sendable (SessionEvent) -> Void) async throws {
        let (size, scale) = locked { (wantedSize, wantedScale) }
        let desktop = size ?? (width: 1600, height: 1000)
        let percent = scale ?? options.scalePercent
        var configuration = RDPConfiguration(
            host: context.host,
            username: context.username ?? "",
            password: context.password,
            clientName: options.clientName,
            desktopWidth: desktop.width,
            desktopHeight: desktop.height,
            desktopScaleFactor: percent,
            deviceScaleFactor: RDPConfiguration.deviceScaleFactor(forPercent: percent),
            keyboardLayout: options.keyboardLayout)
        configuration.clipboard = options.clipboard
        configuration.experience = RDPExperience(
            wallpaper: options.look.wallpaper,
            windowContentsWhileDragging: options.look.windowContentsWhileDragging,
            animations: options.look.animations,
            visualStyles: options.look.visualStyles,
            fontSmoothing: options.look.fontSmoothing)

        let context = self.context
        let client = RDPClient(
            configuration: configuration,
            dial: { RFBConnectionStream(try await context.openConnection()) },
            trust: { certificate in await Self.trust(certificate, context: context) })
        let wasStopped = locked { () -> Bool in
            guard !stopped else {
                ended = true
                return true
            }
            self.client = client
            self.emit = emit
            self.startedAt = Date()
            return false
        }
        guard !wasStopped else {
            // Stopped before it began: `stop` had nobody to tell yet.
            emit(.stateChanged(.disconnected))
            emit(.disconnected)
            throw VNCProtocolError.connectionClosed
        }
        #if DEBUG
        // What the client does, step by step, on standard error.
        if ProcessInfo.processInfo.environment["OPENSCREENS_RDP_LOG"] == "1" {
            await client.setLog { line in
                FileHandle.standardError.write(Data("[rdp] \(line)\n".utf8))
            }
        }
        #endif
        emit(.stateChanged(.connecting))
        pump = Task { [weak self] in
            for await event in client.events {
                guard let self else { return }
                await self.handle(event, from: client)
            }
        }
        do {
            try await client.connect()
        } catch {
            pump?.cancel()
            locked { self.ended = true }
            throw Self.engineError(error)
        }
    }

    /// A certificate goes to the user unless the system trusts it, which an
    /// RDP certificate signed by the organisation's own authority can be.
    private static func trust(_ certificate: RDPServerCertificate, context: ForeignSessionContext) async -> Bool {
        if SystemTrust.trusts(chain: certificate.chain, host: context.host) { return true }
        guard let handler = context.certificateValidationHandler else { return false }
        let answer = await handler(VNCCertificateValidationRequest(
            host: context.host, port: context.port, certificateChainDER: certificate.chain))
        return answer != .reject
    }

    // MARK: Events

    private func handle(_ event: RDPEvent, from client: RDPClient) async {
        guard let emit = locked({ self.emit }) else { return }
        switch event {
        case .phase(let phase):
            switch phase {
            case .negotiating, .securing: emit(.stateChanged(.waitingForSecurityTypes))
            case .authenticating: emit(.stateChanged(.authenticating(.unknown(0))))
            case .startingSession: emit(.stateChanged(.waitingForServerInit))
            }

        case .desktop(let width, let height):
            let first = locked {
                defer { hasDesktop = true }
                return !hasDesktop
            }
            if first {
                let name = await client.serverName ?? context.host
                emit(.stateChanged(.operational))
                emit(.serverInit(ServerInit(
                    framebufferWidth: UInt16(clamping: width),
                    framebufferHeight: UInt16(clamping: height),
                    pixelFormat: context.pixelFormat,
                    name: name)))
            } else {
                // A new size: the framebuffer is made again, and the server
                // sends the whole picture after it.
                send(emit, [(FramebufferRect(
                    x: 0, y: 0, width: UInt16(clamping: width), height: UInt16(clamping: height),
                    encoding: .desktopSize), Data())])
            }

        case .picture:
            let ready = locked {
                guard outstandingUpdates == 0 else {
                    pictureWaiting = true
                    return false
                }
                return true
            }
            if ready { await sendPicture(from: client, emit: emit) }

        case .pointer(let update):
            if let rect = cursorRect(update) { send(emit, [rect]) }

        case .clipboardText(let text):
            emit(.clipboardContent(.text(text)))

        case .bell:
            emit(.bell)

        case .ended(let error):
            let wasStopped = locked {
                defer { ended = true }
                return stopped
            }
            if case .ended(let reason)? = error, !wasStopped, RDPMessages.isDeliberateEnd(reason) {
                emit(.sessionEnded(reason: RDPMessages.describe(.ended(reason: reason))))
            } else if let error, !wasStopped {
                emit(.error(Self.protocolError(error)))
            }
            emit(.stateChanged(.disconnected))
            emit(.disconnected)
        }
    }

    private func send(_ emit: @Sendable (SessionEvent) -> Void, _ rects: [(FramebufferRect, Data)]) {
        locked { outstandingUpdates += 1 }
        emit(.framebufferUpdate(rects))
    }

    private func sendPicture(from client: RDPClient, emit: @escaping @Sendable (SessionEvent) -> Void) async {
        let updates = await client.takeUpdates()
        let statistics = await client.statistics
        locked { noteStatistics(statistics) }
        guard !updates.isEmpty else { return }
        let rects = updates.map { rect, pixels in
            (FramebufferRect(
                x: UInt16(clamping: rect.x), y: UInt16(clamping: rect.y),
                width: UInt16(clamping: rect.width), height: UInt16(clamping: rect.height),
                encoding: .raw),
             Self.convert(pixels, to: context.pixelFormat))
        }
        send(emit, rects)
    }

    public func updateApplied() async throws {
        let (waiting, client, emit) = locked { () -> (Bool, RDPClient?, (@Sendable (SessionEvent) -> Void)?) in
            outstandingUpdates = max(0, outstandingUpdates - 1)
            guard outstandingUpdates == 0, pictureWaiting else { return (false, nil, nil) }
            pictureWaiting = false
            return (true, self.client, self.emit)
        }
        if waiting, let client, let emit {
            await sendPicture(from: client, emit: emit)
        }
    }

    // MARK: Pointer

    /// Apple's CursorImageAlpha record (pseudo-encoding 1104): a cache id,
    /// then zlib holding BGRA and a separate alpha plane. An empty record
    /// recalls an id sent before.
    private func cursorRect(_ update: RDPPointerUpdate) -> (FramebufferRect, Data)? {
        let pointer: RDPPointer
        let identifier: UInt32
        switch update {
        case .hidden:
            return (FramebufferRect(x: 0, y: 0, width: 0, height: 0, encoding: .cursor), Data())
        case .systemDefault:
            pointer = Self.arrow
            identifier = 0xFFFF_FFFE
        case .shape(let shape, let index):
            pointer = shape
            identifier = UInt32(truncatingIfNeeded: index)
        case .cached:
            return nil
        }
        guard pointer.width > 0, pointer.height > 0 else {
            return (FramebufferRect(x: 0, y: 0, width: 0, height: 0, encoding: .cursor), Data())
        }
        let alreadySent = locked {
            defer { sentPointers[identifier] = pointer.bgra }
            return sentPointers[identifier] == pointer.bgra
        }
        var payload = Data()
        payload.append(contentsOf: Self.bigEndian(identifier))
        if alreadySent {
            payload.append(contentsOf: Self.bigEndian(0))
        } else {
            let count = pointer.width * pointer.height
            var raw = [UInt8](repeating: 0, count: count * 5)
            for i in 0..<count {
                raw[i * 4] = pointer.bgra[i * 4]
                raw[i * 4 + 1] = pointer.bgra[i * 4 + 1]
                raw[i * 4 + 2] = pointer.bgra[i * 4 + 2]
                raw[i * 4 + 3] = 0xFF
                raw[count * 4 + i] = pointer.bgra[i * 4 + 3]
            }
            let compressed = Self.zlibStored(raw)
            payload.append(contentsOf: Self.bigEndian(UInt32(compressed.count)))
            payload.append(contentsOf: compressed)
        }
        return (FramebufferRect(
            x: UInt16(clamping: pointer.hotspotX), y: UInt16(clamping: pointer.hotspotY),
            width: UInt16(clamping: pointer.width), height: UInt16(clamping: pointer.height),
            encoding: .unknown(1104)), payload)
    }

    /// The pointer Windows means by "the default one": its arrow, drawn here.
    static let arrow: RDPPointer = {
        // Rows of the classic arrow: o outline, w fill.
        let rows = [
            "o", "oo", "owo", "owwo", "owwwo", "owwwwo", "owwwwwo", "owwwwwwo",
            "owwwwwwwo", "owwwwwwwwo", "owwwwwwwwwo", "owwwwwwoooo", "owwwowwo",
            "owwo owwo", "owo  owwo", "oo    owwo", "o     owwo", "       owwo", "        oo",
        ]
        let width = 12, height = rows.count
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        for (y, row) in rows.enumerated() {
            for (x, mark) in row.enumerated() where mark != " " {
                let value: UInt8 = mark == "w" ? 0xFF : 0x00
                let o = (y * width + x) * 4
                bgra[o] = value; bgra[o + 1] = value; bgra[o + 2] = value; bgra[o + 3] = 0xFF
            }
        }
        return RDPPointer(width: width, height: height, hotspotX: 0, hotspotY: 0, bgra: bgra)
    }()

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// A zlib stream of stored blocks: pointers are small, and a decoder
    /// that inflates takes it as it is.
    static func zlibStored(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x78, 0x01]
        var offset = 0
        repeat {
            let count = min(65535, data.count - offset)
            out.append(offset + count == data.count ? 1 : 0)
            out += [UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8((~count >> 8) & 0xFF)]
            out += data[offset..<offset + count]
            offset += count
        } while offset < data.count
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        out += bigEndian(b << 16 | a)
        return out
    }

    /// BGRA, as the RDP client keeps it, in the pixel format the engine
    /// asked for. That is BGRA itself unless something changes it.
    static func convert(_ pixels: Data, to format: PixelFormat) -> Data {
        if format.bitsPerPixel == 32, !format.bigEndian,
           format.redShift == 16, format.greenShift == 8, format.blueShift == 0 {
            return pixels
        }
        let bytesPerPixel = Int(format.bitsPerPixel) / 8
        var out = Data(count: pixels.count / 4 * bytesPerPixel)
        out.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                for i in 0..<(pixels.count / 4) {
                    let b = UInt32(source[i * 4] as UInt8)
                    let g = UInt32(source[i * 4 + 1] as UInt8)
                    let r = UInt32(source[i * 4 + 2] as UInt8)
                    let red: UInt32 = (r * UInt32(format.redMax) / 255) << UInt32(format.redShift)
                    let green: UInt32 = (g * UInt32(format.greenMax) / 255) << UInt32(format.greenShift)
                    let blue: UInt32 = (b * UInt32(format.blueMax) / 255) << UInt32(format.blueShift)
                    let value = red | green | blue
                    for byte in 0..<bytesPerPixel {
                        let shift = format.bigEndian ? (bytesPerPixel - 1 - byte) * 8 : byte * 8
                        destination[i * bytesPerPixel + byte] = UInt8(truncatingIfNeeded: value >> UInt32(shift))
                    }
                }
            }
        }
        return out
    }

    // MARK: Input

    public func send(_ events: [ClientInputEvent]) async throws {
        guard let client = locked({ self.client }) else { return }
        let inputs: [RDPClient.Input] = events.map { event in
            switch event {
            case let .key(down, key):
                .key(keysym: key, down: down, macKeyCode: nil)
            case let .physicalKey(down, key, keyCode):
                .key(keysym: key, down: down, macKeyCode: keyCode)
            case let .pointer(mask, x, y):
                .pointer(buttonMask: mask, x: Int(x), y: Int(y))
            }
        }
        try await client.send(inputs, keysByPosition: options.keysByPosition)
    }

    public func scroll(_ event: AppleScrollEvent) async throws {
        guard let client = locked({ self.client }) else { return }
        // A notch is 120. Lines come whole from a wheel; a trackpad's
        // fixed-point lines carry the fractions, which are kept for the
        // next event so slow scrolling still moves.
        let (vertical, horizontal) = locked { () -> (Int, Int) in
            func amount(lines: Int16, fixed: Int32, remainder: inout Int) -> Int {
                guard fixed != 0 else { return Int(lines) * 120 }
                let scaled = Int(fixed) * 120 + remainder
                let whole = scaled / 65536
                remainder = scaled - whole * 65536
                return whole
            }
            let v = amount(lines: event.deltaY, fixed: event.fixedDeltaY, remainder: &wheelRemainder.vertical)
            let h = amount(lines: event.deltaX, fixed: event.fixedDeltaX, remainder: &wheelRemainder.horizontal)
            return (v, h)
        }
        guard vertical != 0 || horizontal != 0 else { return }
        try await client.send([.wheel(vertical: vertical, horizontal: horizontal, x: Int(event.x), y: Int(event.y))])
    }

    public func sendClipboard(_ content: ClipboardContent) async throws {
        guard let client = locked({ self.client }), let text = content.plainText else { return }
        try await client.setClipboard(text: text)
    }

    public func requestDesktopSize(width: UInt16, height: UInt16, scalePercent: Int?) async throws {
        let (client, percent) = locked { () -> (RDPClient?, Int) in
            wantedSize = (Int(width), Int(height))
            if let scalePercent { wantedScale = scalePercent }
            return (hasDesktop ? self.client : nil, wantedScale ?? options.scalePercent)
        }
        try await client?.requestDesktopSize(
            width: Int(width), height: Int(height), scalePercent: percent)
    }

    // MARK: State

    public var handshake: TransportHandshakeInfo? {
        .foreign(contentEncryption: .tlsX509)
    }

    public var statistics: TransportStatistics? {
        locked {
            guard let lastStatistics else { return nil }
            return .foreign(
                bytesReceived: UInt64(lastStatistics.bytesReceived),
                updates: UInt64(lastStatistics.updatesTaken),
                rectangles: UInt64(lastStatistics.rectanglesTaken),
                bytesSent: UInt64(lastStatistics.bytesSent),
                recentBitrateKbps: recentBitrate?.kbps,
                recentInterval: recentBitrate?.interval,
                connectionUptime: startedAt.map { Date().timeIntervalSince($0) })
        }
    }

    /// Called with the lock held.
    private func noteStatistics(_ statistics: RDPStatistics) {
        lastStatistics = statistics
        let now = Date()
        if let sample = rateSample {
            let interval = now.timeIntervalSince(sample.at)
            if interval >= 1 {
                recentBitrate = (Double(statistics.bytesReceived - sample.bytes) * 8 / 1000 / interval, interval)
                rateSample = (now, statistics.bytesReceived)
            }
        } else {
            rateSample = (now, statistics.bytesReceived)
        }
    }

    public func stop() async {
        let (client, emit, alreadyEnded) = locked { () -> (RDPClient?, (@Sendable (SessionEvent) -> Void)?, Bool) in
            stopped = true
            return (self.client, self.emit, ended)
        }
        if let client {
            await client.disconnect()
            // The client's `.ended` event reports the end through the pump.
        } else if !alreadyEnded, let emit {
            locked { ended = true }
            emit(.stateChanged(.disconnected))
            emit(.disconnected)
        }
    }

    // MARK: Errors

    /// What a failed connection attempt throws: the engine's own error
    /// where it has one, which is how the session knows to ask for a
    /// password again.
    static func engineError(_ error: any Error) -> any Error {
        guard let error = error as? RDPError else { return error }
        return protocolError(error)
    }

    static func protocolError(_ error: RDPError) -> VNCProtocolError {
        switch error {
        case .authenticationFailed(let status):
            return .authenticationFailed(RDPMessages.signInFailure(status: status))
        case .accessDenied:
            return .authenticationFailed(RDPMessages.accessDenied)
        case .certificateRejected:
            return .authenticationFailed("TLS handshake failed: \(RDPMessages.certificateRejected)")
        case .connectionClosed:
            return .connectionClosed
        case .timedOut:
            return .timeout
        default:
            return .protocolViolation(RDPMessages.describe(error))
        }
    }
}

/// An engine byte stream as the RDP client reads and writes it.
struct RFBConnectionStream: RDPByteStream {
    let connection: any RFBConnection

    init(_ connection: any RFBConnection) { self.connection = connection }

    func read(upTo maxCount: Int) async throws -> Data {
        do {
            return try await connection.read(upTo: maxCount)
        } catch VNCProtocolError.connectionClosed {
            throw RDPError.connectionClosed
        }
    }

    func send(_ data: Data) async throws {
        do {
            try await connection.send(data)
        } catch VNCProtocolError.connectionClosed {
            throw RDPError.connectionClosed
        }
    }

    func close() async { await connection.close() }
}
