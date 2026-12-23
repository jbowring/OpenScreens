import Foundation

/// The client's half of the conference data and the Client Info PDU: who the
/// client is, the desktop it wants, the channels it opens, and the account.
enum ClientData {

    /// Static virtual channels the client opens, in the order the server
    /// gives their ids back.
    struct Channel: Equatable {
        var name: String
        var options: UInt32

        static let clipboard = Channel(name: "cliprdr", options: 0xC0A0_0000)
        static let dynamic = Channel(name: "drdynvc", options: 0xC080_0000)
    }

    /// RNS_UD_CS_* early capability flags this client sets.
    static let earlyCapabilities: UInt16 =
        0x0001      // SUPPORT_ERRINFO_PDU
        | 0x0002    // WANT_32BPP_SESSION
        | 0x0020    // VALID_CONNECTION_TYPE
        | 0x0800    // SUPPORT_SKIP_CHANNELJOIN

    static func blocks(
        configuration: RDPConfiguration, selectedProtocol: X224.Protocols, channels: [Channel]
    ) -> [UInt8] {
        let size = RDPConfiguration.usableSize(
            width: configuration.desktopWidth, height: configuration.desktopHeight)
        var w = WireWriter(capacity: 512)

        // CS_CORE
        let coreStart = w.count
        w.u16le(0xC001)
        w.u16le(0)                       // length, below
        w.u32le(0x0008_0004)             // RDP 5.0 and later
        w.u16le(UInt16(size.width))
        w.u16le(UInt16(size.height))
        w.u16le(0xCA01)                  // RNS_UD_COLOR_8BPP, superseded below
        w.u16le(0xAA03)                  // RNS_UD_SAS_DEL
        w.u32le(configuration.keyboardLayout)
        w.u32le(2600)                    // client build
        w.fixedUTF16LE(String(configuration.clientName.prefix(15)), byteCount: 32)
        w.u32le(4)                       // IBM enhanced (101- or 102-key) keyboard
        w.u32le(0)
        w.u32le(12)                      // function keys
        w.zeros(64)                      // IME file name
        w.u16le(0xCA01)                  // postBeta2ColorDepth
        w.u16le(1)                       // client product id
        w.u32le(0)                       // serial number
        w.u16le(24)                      // high colour depth; 32 by the flag
        w.u16le(0x000F)                  // 24, 16, 15 and 32 bits per pixel
        w.u16le(earlyCapabilities)
        w.zeros(64)                      // client dig product id
        w.u8(0x06)                       // CONNECTION_TYPE_LAN
        w.u8(0)
        w.u32le(selectedProtocol.rawValue)
        // The size of the screen in millimetres, at 96 pixels to the inch.
        let scale = Double(configuration.desktopScaleFactor)
        let millimetres = { (pixels: Int) -> UInt32 in
            let inches: Double = Double(pixels) / 96
            let scaled: Double = inches * 25.4 * 100 / scale
            return UInt32(scaled)
        }
        w.u32le(millimetres(size.width))
        w.u32le(millimetres(size.height))
        w.u16le(0)                       // landscape
        w.u32le(UInt32(min(500, max(100, configuration.desktopScaleFactor))))
        w.u32le(UInt32(configuration.deviceScaleFactor))
        w.patchU16le(at: coreStart + 2, UInt16(w.count - coreStart))

        // CS_CLUSTER: redirection, version 4, which a broker may ask for.
        w.u16le(0xC004)
        w.u16le(12)
        w.u32le(0x0000_000D)
        w.u32le(0)

        // CS_SECURITY: TLS does the encrypting.
        w.u16le(0xC002)
        w.u16le(12)
        w.u32le(0)
        w.u32le(0)

        // CS_NET
        if !channels.isEmpty {
            w.u16le(0xC003)
            w.u16le(UInt16(8 + 12 * channels.count))
            w.u32le(UInt32(channels.count))
            for channel in channels {
                var name = Array(channel.name.utf8.prefix(7))
                name += [UInt8](repeating: 0, count: 8 - name.count)
                w.bytes(name)
                w.u32le(channel.options)
            }
        }
        return Array(w.data)
    }

    // MARK: Client Info

    struct InfoFlags: OptionSet {
        let rawValue: UInt32
        static let mouse = InfoFlags(rawValue: 0x0000_0001)
        static let disableCtrlAltDel = InfoFlags(rawValue: 0x0000_0002)
        static let autoLogon = InfoFlags(rawValue: 0x0000_0008)
        static let unicode = InfoFlags(rawValue: 0x0000_0010)
        static let maximizeShell = InfoFlags(rawValue: 0x0000_0020)
        static let logonNotify = InfoFlags(rawValue: 0x0000_0040)
        static let enableWindowsKey = InfoFlags(rawValue: 0x0000_0100)
        static let logonErrors = InfoFlags(rawValue: 0x0001_0000)
        static let mouseHasWheel = InfoFlags(rawValue: 0x0002_0000)
        static let noAudioPlayback = InfoFlags(rawValue: 0x0008_0000)
    }

    static func clientInfo(configuration: RDPConfiguration, autoLogon: Bool) -> [UInt8] {
        let account = configuration.account
        var flags: InfoFlags = [
            .mouse, .disableCtrlAltDel, .unicode, .maximizeShell, .logonNotify,
            .enableWindowsKey, .logonErrors, .mouseHasWheel, .noAudioPlayback,
        ]
        if autoLogon, !configuration.password.isEmpty { flags.insert(.autoLogon) }

        let domain = account.domain.utf16LEBytes
        let user = account.user.utf16LEBytes
        let password = autoLogon ? configuration.password.utf16LEBytes : []

        var w = WireWriter(capacity: 512)
        // The basic security header: SEC_INFO_PKT.
        w.u16le(0x0040)
        w.u16le(0)

        w.u32le(0)                          // code page
        w.u32le(flags.rawValue)
        w.u16le(UInt16(domain.count))
        w.u16le(UInt16(user.count))
        w.u16le(UInt16(password.count))
        w.u16le(0)                          // alternate shell
        w.u16le(0)                          // working directory
        w.bytes(domain); w.u16le(0)
        w.bytes(user); w.u16le(0)
        w.bytes(password); w.u16le(0)
        w.u16le(0)
        w.u16le(0)

        // TS_EXTENDED_INFO_PACKET
        let address = "0.0.0.0".utf16LEBytesWithNull
        w.u16le(0x0002)                     // AF_INET
        w.u16le(UInt16(address.count))
        w.bytes(address)
        let directory = "C:\\Windows\\System32\\mstscax.dll".utf16LEBytesWithNull
        w.u16le(UInt16(directory.count))
        w.bytes(directory)
        w.bytes(timeZone())
        w.u32le(0)                          // session id
        w.u32le(configuration.experience.performanceFlags)
        w.u16le(0)                          // no auto-reconnect cookie
        return Array(w.data)
    }

    /// TS_TIME_ZONE_INFORMATION for the time zone here, for a server that
    /// redirects time zones. It gives the offset in force now and no rules
    /// for daylight saving, which keeps the clock right until the next change.
    static func timeZone(_ zone: TimeZone = .current) -> [UInt8] {
        var w = WireWriter(capacity: 172)
        // Windows counts the bias in minutes west of UTC.
        w.i32le(Int32(-zone.secondsFromGMT(for: Date()) / 60))
        w.fixedUTF16LE(zone.identifier, byteCount: 64)
        w.zeros(16)                         // standard date: none
        w.i32le(0)                          // standard bias
        w.fixedUTF16LE(zone.identifier, byteCount: 64)
        w.zeros(16)                         // daylight date: none
        w.i32le(0)                          // daylight bias
        return Array(w.data)
    }
}
