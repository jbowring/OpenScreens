import CoreGraphics
import ImageIO
import RFBProtocol
import UniformTypeIdentifiers
import XCTest
@testable import RFBRendering
@testable import RFBTransport

/// Rectangles in the encodings that VNC servers other than a Mac use, put
/// together here the way the protocol describes them.
final class PortableEncodingTests: XCTestCase {
    /// Red, green and blue, each from none to the most the format has.
    private typealias Colour = (red: Int, green: Int, blue: Int)
    private static let formats: [(String, PixelFormat)] = [("32 bits", .bgra8888), ("16 bits", .rgb555)]

    // MARK: What a server does

    /// A pixel as Tight sends it.
    private func tightPixel(_ colour: Colour, _ format: PixelFormat) -> [UInt8] {
        format.bytesPerPixel == 4
            ? [UInt8(colour.red), UInt8(colour.green), UInt8(colour.blue)]
            : framebufferPixel(colour, format)
    }

    /// A pixel as ZRLE sends it.
    private func zrlePixel(_ colour: Colour, _ format: PixelFormat) -> [UInt8] {
        Array(framebufferPixel(colour, format).prefix(3))
    }

    private func framebufferPixel(_ colour: Colour, _ format: PixelFormat) -> [UInt8] {
        guard format.bytesPerPixel == 2 else {
            return [UInt8(colour.blue), UInt8(colour.green), UInt8(colour.red), 0xff]
        }
        let value = colour.red << 10 | colour.green << 5 | colour.blue
        return [UInt8(value & 0xff), UInt8(value >> 8)]
    }

    /// `count` in one, two or three bytes, as Tight writes lengths.
    private func compactLength(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        if count < 0x4000 { return [UInt8(count & 0x7f) | 0x80, UInt8(count >> 7)] }
        return [UInt8(count & 0x7f) | 0x80, UInt8(count >> 7 & 0x7f) | 0x80, UInt8(count >> 14)]
    }

    private enum Filter: CaseIterable { case copy, twoColours, palette, gradient }

    /// The rectangle through one of Tight's filters, in a stream begun for it.
    private func tight(
        _ filter: Filter, width: Int, height: Int, format: PixelFormat, _ picture: (Int, Int) -> Colour
    ) throws -> Data {
        var message: [UInt8]
        var body: [UInt8] = []
        switch filter {
        case .copy:
            message = [0x01]
            for y in 0..<height {
                for x in 0..<width { body += tightPixel(picture(x, y), format) }
            }
        case .twoColours, .palette:
            var palette: [[UInt8]] = []
            func index(_ colour: Colour) -> Int {
                let pixel = tightPixel(colour, format)
                if let known = palette.firstIndex(of: pixel) { return known }
                palette.append(pixel)
                return palette.count - 1
            }
            for y in 0..<height {
                let indices = (0..<width).map { index(picture($0, y)) }
                guard filter == .twoColours else { body += indices.map(UInt8.init); continue }
                for start in stride(from: 0, to: width, by: 8) {
                    body.append((0..<8).reduce(UInt8(0)) { byte, bit in
                        start + bit < width && indices[start + bit] == 1 ? byte | 0x80 >> UInt8(bit) : byte
                    })
                }
            }
            XCTAssertEqual(palette.count == 2, filter == .twoColours)
            message = [0x52, 1, UInt8(palette.count - 1)] + palette.joined()
        case .gradient:
            message = [0x64, 2]
            let most = Int(format.redMax)
            for y in 0..<height {
                for x in 0..<width {
                    func difference(_ part: (Colour) -> Int) -> Int {
                        let left = x > 0 ? part(picture(x - 1, y)) : 0
                        let above = y > 0 ? part(picture(x, y - 1)) : 0
                        let between = x > 0 && y > 0 ? part(picture(x - 1, y - 1)) : 0
                        return (part(picture(x, y)) - min(max(left + above - between, 0), most)) & most
                    }
                    body += tightPixel(
                        (difference(\.red), difference(\.green), difference(\.blue)), format)
                }
            }
        }
        guard body.count >= 12 else { return Data(message + body) }
        let packed = try ClipboardCompression.deflate(
            Data(body), finishStream: false, outputLimit: .max)
        return Data(message + compactLength(packed.count)) + packed
    }

    /// Colours that go up and down, as those of a photograph do.
    private func smooth(_ format: PixelFormat) -> (Int, Int) -> Colour {
        let most = Int(format.redMax)
        func wave(_ value: Int) -> Int {
            let place = value % (2 * most)
            return place <= most ? place : 2 * most - place
        }
        return { x, y in (wave(x * 5 + y * 3), wave(x * 7 + 40 + y), wave(x * y + 3)) }
    }

    private func check(
        _ encoding: Encoding, _ payload: Data, _ format: PixelFormat,
        at place: (x: Int, y: Int) = (3, 2), width: Int, height: Int,
        on screen: (width: Int, height: Int) = (150, 90),
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ picture: (Int, Int) -> Colour
    ) {
        let framebuffer = Framebuffer(width: screen.width, height: screen.height, pixelFormat: format)
        let result = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: format).applyBatch([(
            FramebufferRect(
                x: UInt16(place.x), y: UInt16(place.y), width: UInt16(width), height: UInt16(height),
                encoding: encoding), payload)], snapshot: false)
        XCTAssertEqual(result.issues, [], what, file: file, line: line)
        var expected: [UInt8] = []
        for y in 0..<screen.height {
            for x in 0..<screen.width {
                let column = x - place.x, row = y - place.y
                expected += (0..<width).contains(column) && (0..<height).contains(row)
                    ? framebufferPixel(picture(column, row), format)
                    : [UInt8](repeating: 0, count: format.bytesPerPixel)
            }
        }
        let drawn = [UInt8](framebuffer.getPixels(x: 0, y: 0, width: screen.width, height: screen.height))
        guard drawn != expected else { return }
        let first = zip(drawn, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? 0
        let pixel = first / format.bytesPerPixel
        XCTFail("\(what): wrong at \(pixel % screen.width),\(pixel / screen.width)", file: file, line: line)
    }

    // MARK: Tight

    func testTightIsDrawnAsItWasSent() throws {
        for (name, format) in Self.formats {
            let smooth = smooth(format)
            for filter in Filter.allCases {
                let picture: (Int, Int) -> Colour = switch filter {
                case .copy, .gradient: smooth
                case .twoColours: { x, y in (x * 3 + y) % 5 < 2 ? (31, 2, 9) : (0, 20, 30) }
                case .palette: { x, y in ((x + y) % 25, 7, y % 6) }
                }
                for (width, height) in [(1, 1), (3, 1), (37, 11), (130, 70)] where filter != .twoColours || width > 3 {
                    check(
                        .tight, try tight(filter, width: width, height: height, format: format, picture),
                        format, width: width, height: height, "\(filter) of \(width)x\(height), \(name)", picture)
                }
            }
        }
    }

    /// As when the desktop has just become smaller. What lies beyond the edge
    /// is left out, and what does not is where it belongs.
    func testTightBeyondTheEdgeIsLeftOut() throws {
        for (name, format) in Self.formats {
            let smooth = smooth(format)
            for filter in [Filter.copy, .gradient] {
                check(
                    .tight, try tight(filter, width: 40, height: 30, format: format, smooth), format,
                    at: (30, 25), width: 40, height: 30, on: (50, 40), "\(filter), \(name)", smooth)
            }
        }
    }

    /// Indices past the end of a palette stand for its last colour.
    func testTightPaletteWithTooFewColours() throws {
        let format = PixelFormat.bgra8888
        let packed = try ClipboardCompression.deflate(
            Data((0..<16).map { UInt8($0 * 17) }), finishStream: false, outputLimit: .max)
        let payload = Data([0x52, 1, 2, 1, 1, 1, 2, 2, 2, 3, 3, 3] + compactLength(packed.count)) + packed
        check(.tight, payload, format, width: 16, height: 1, "three colours") { x, _ in
            x == 0 ? (1, 1, 1) : (3, 3, 3)
        }
    }

    // MARK: Photographs

    private func jpeg(width: Int, height: Int, _ picture: (Int, Int) -> Colour) throws -> Data {
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let colour = picture(x, y)
                pixels += [UInt8(colour.red), UInt8(colour.green), UInt8(colour.blue), 255]
            }
        }
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Each quarter of the picture has a colour of its own, so that there is
    /// only one right way up.
    func testAPhotographIsTheRightWayUp() throws {
        func quarter(_ x: Int, _ y: Int) -> Colour {
            switch (x < 32, y < 16) {
            case (true, true): (200, 40, 40)
            case (false, true): (40, 200, 40)
            case (true, false): (40, 40, 200)
            case (false, false): (216, 216, 216)
            }
        }
        let picture = try jpeg(width: 64, height: 32, quarter)
        let payload = Data([0x90] + compactLength(picture.count)) + picture
        for (name, format) in Self.formats {
            let framebuffer = Framebuffer(width: 80, height: 40, pixelFormat: format)
            let result = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: format).applyBatch([(
                FramebufferRect(x: 8, y: 4, width: 64, height: 32, encoding: .tight), payload)], snapshot: false)
            XCTAssertEqual(result.issues, [], name)
            for (x, y) in [(10, 6), (56, 6), (10, 26), (56, 26)] {
                let drawn = [UInt8](framebuffer.getPixels(x: 8 + x, y: 4 + y, width: 1, height: 1))
                let value = drawn.count == 2 ? Int(drawn[0]) | Int(drawn[1]) << 8 : 0
                let colour: Colour = drawn.count == 2
                    ? ((value >> 10 & 31) * 255 / 31, (value >> 5 & 31) * 255 / 31, (value & 31) * 255 / 31)
                    : (Int(drawn[2]), Int(drawn[1]), Int(drawn[0]))
                let sent = quarter(x, y)
                let tolerance = format.bytesPerPixel == 2 ? 6 : 3
                XCTAssertEqual(colour.red, sent.red, accuracy: tolerance, "red at \(x),\(y), \(name)")
                XCTAssertEqual(colour.green, sent.green, accuracy: tolerance, "green at \(x),\(y), \(name)")
                XCTAssertEqual(colour.blue, sent.blue, accuracy: tolerance, "blue at \(x),\(y), \(name)")
            }
        }
    }

    /// A few hundred bytes can say that they are a picture of any size, and
    /// it would be drawn at that size first.
    func testAPhotographThatIsNotTheSizeOfItsRectangleIsRefused() throws {
        var picture = [UInt8](try jpeg(width: 16, height: 16) { _, _ in (90, 90, 90) })
        let frame = try XCTUnwrap(picture.indices.first { picture[$0] == 0xff && [0xc0, 0xc2].contains(picture[$0 + 1]) })
        // 1,600 by 1,600.
        picture.replaceSubrange(frame + 5..<frame + 9, with: [0x06, 0x40, 0x06, 0x40])
        let framebuffer = Framebuffer(width: 32, height: 32, pixelFormat: .bgra8888)
        let result = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: .bgra8888).applyBatch([(
            FramebufferRect(x: 0, y: 0, width: 16, height: 16, encoding: .tight),
            Data([0x90] + compactLength(picture.count) + picture))], snapshot: false)
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertTrue(result.issues.first?.contains("1600x1600") == true, "\(result.issues)")
    }

    // MARK: ZRLE

    private enum Tile: CaseIterable { case raw, solid, twoColours, fourColours, sixteenColours, runs, paletteRuns }

    /// One tile of ZRLE, before it is packed.
    private func zrleTile(
        _ tile: Tile, width: Int, height: Int, format: PixelFormat, _ picture: (Int, Int) -> Colour
    ) -> [UInt8] {
        let pixels = (0..<height).flatMap { y in (0..<width).map { zrlePixel(picture($0, y), format) } }
        var palette: [[UInt8]] = []
        for pixel in pixels where !palette.contains(pixel) { palette.append(pixel) }
        let indices = pixels.map { palette.firstIndex(of: $0)! }
        func length(_ count: Int) -> [UInt8] {
            [UInt8](repeating: 255, count: (count - 1) / 255) + [UInt8((count - 1) % 255)]
        }
        /// Each value and how often it comes in a row.
        func runs(_ values: [Int]) -> [(Int, Int)] {
            values.reduce(into: []) { runs, value in
                if runs.last?.0 == value { runs[runs.count - 1].1 += 1 } else { runs.append((value, 1)) }
            }
        }
        let paletteBytes: [UInt8] = Array(palette.joined())
        switch tile {
        case .raw: return [0] + Array(pixels.joined())
        case .solid: return [1] + pixels[0]
        case .twoColours, .fourColours, .sixteenColours:
            let bits = tile == .twoColours ? 1 : tile == .fourColours ? 2 : 4
            var packed: [UInt8] = []
            for y in 0..<height {
                for start in stride(from: 0, to: width, by: 8 / bits) {
                    var byte: UInt8 = 0
                    for place in 0..<(8 / bits) where start + place < width {
                        let index = UInt8(indices[y * width + start + place])
                        byte |= index << UInt8(8 - bits * (place + 1))
                    }
                    packed.append(byte)
                }
            }
            return [UInt8(palette.count)] + paletteBytes + packed
        case .runs:
            let body: [UInt8] = runs(indices).flatMap { index, count -> [UInt8] in
                palette[index] + length(count)
            }
            return [128] + body
        case .paletteRuns:
            let body: [UInt8] = runs(indices).flatMap { index, count -> [UInt8] in
                count == 1 ? [UInt8(index)] : [UInt8(index) | 0x80] + length(count)
            }
            return [UInt8(128 + palette.count)] + paletteBytes + body
        }
    }

    func testZRLEIsDrawnAsItWasSent() throws {
        for (name, format) in Self.formats {
            let smooth = smooth(format)
            for tile in Tile.allCases {
                let picture: (Int, Int) -> Colour = switch tile {
                case .raw, .runs: smooth
                case .solid: { _, _ in (9, 21, 30) }
                case .twoColours: { x, y in (x * 3 + y) % 5 < 2 ? (31, 2, 9) : (0, 20, 30) }
                case .fourColours: { x, y in ((x + y / 3) % 4, 11, 12) }
                case .sixteenColours: { x, y in ((x + y) % 11, 11, 12) }
                case .paletteRuns: { x, y in (y % 9 < 6 ? y / 9 % 20 : (x / 2) % 20, 3, 30) }
                }
                // More than two tiles across and one down, the last of them cut off.
                let width = 130, height = 70
                var body: [UInt8] = []
                for top in stride(from: 0, to: height, by: 64) {
                    for left in stride(from: 0, to: width, by: 64) {
                        body += zrleTile(
                            tile, width: min(64, width - left), height: min(64, height - top), format: format
                        ) { picture(left + $0, top + $1) }
                    }
                }
                let packed = try ClipboardCompression.deflate(
                    Data(body), finishStream: false, outputLimit: .max)
                let count = packed.count
                let payload = Data([UInt8(count >> 24), UInt8(count >> 16 & 0xff), UInt8(count >> 8 & 0xff), UInt8(count & 0xff)]) + packed
                check(.zrle, payload, format, width: width, height: height, "\(tile), \(name)", picture)
            }
        }
    }
}
