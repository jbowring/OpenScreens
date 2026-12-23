import CoreGraphics
import Metal
import QuartzCore
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import IOSurface
import VideoToolbox
import XCTest
@testable import RFBRendering
@testable import rootshellVNC

/// A High Performance stream of one tile is the whole picture, and it is
/// shown as the decoder made it: nothing is drawn again on the way.
@MainActor
final class DecodedPicturePresentationTests: XCTestCase {

    /// Reads a half-precision number. Swift has no `Float16` on Intel Macs.
    private static func float(fromHalf bits: UInt16) -> Float {
        let sign: Float = bits & 0x8000 == 0 ? 1 : -1
        let exponent = Int(bits >> 10 & 0x1f)
        let fraction = Float(bits & 0x3ff) / 1024
        switch exponent {
        case 0: return sign * Float(sign: .plus, exponent: -14, significand: fraction)
        case 0x1f: return fraction == 0 ? sign * .infinity : .nan
        default: return sign * Float(sign: .plus, exponent: exponent - 15, significand: 1 + fraction)
        }
    }

    // MARK: - What is shown

    func testAWholePictureAsTheDecoderMadeItIsShownAsItIs() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: [CVPixelBuffer] = []
        renderer.onFrameCommitted = { buffer, _ in committed.append(buffer) }

        let picture = try decodedPicture(width: 64, height: 48, colour: Self.orange)
        renderer.setBands([7: picture])

        XCTAssertEqual(committed.count, 1)
        XCTAssertTrue(
            committed.first === picture,
            "The picture handed on has to be the decoder's own, not a copy drawn from it")
        XCTAssertEqual(renderer.directCommitCount, 1)
        XCTAssertEqual(renderer.frameCommitCount, 1)
    }

    func testPQFramesKeepPrecisionAcrossDirectAndStitchedPresentation() async throws {
        let picture = try emptyDecodedPicture(width: 64, height: 48,
            format: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, saysDisplayP3: true)
        // Neutral PQ patches at 18, 100, 200 and 1000 nits, plus a thin
        // 105-nit highlight against desktop white. Each 10-bit
        // component is stored in the high bits of its 16-bit word.
        do {
            XCTAssertEqual(CVPixelBufferLockBaseAddress(picture, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(picture, []) }
            for plane in 0..<2 {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(picture, plane))
                let bytes = CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
                    * CVPixelBufferGetHeightOfPlane(picture, plane)
                base.initializeMemory(as: UInt16.self, repeating: (plane == 0 ? 769 : 512) << 6, count: bytes / 2)
                if plane == 0 {
                    for y in 0..<48 {
                        let row = base.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(picture, 0))
                        for (index, code) in [UInt16(356), 520, 592].enumerated() {
                            row.advanced(by: index * 16 * 2)
                                .initializeMemory(as: UInt16.self, repeating: code << 6, count: 16)
                        }
                        row.storeBytes(of: UInt16(525 << 6), toByteOffset: 28 * 2, as: UInt16.self)
                    }
                }
            }
        }
        XCTAssertFalse(HEVCDecoder.canPresentDirectly(picture))
        CVBufferSetAttachment(picture, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        let renderer = VideoBandLayerRenderer()
        var output: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in output = buffer }
        renderer.setScreenSize(width: 64, height: 48)
        renderer.setBands([7: picture])
        XCTAssertTrue(output === picture)
        XCTAssertTrue(renderer.receivingHDR)
        let directPreview = try XCTUnwrap(renderer.hdrPreviewImage())
        let directShot = try XCTUnwrap(renderer.hdrScreenshotImage())
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try XCTUnwrap(renderer.containerLayer.sublayers?.compactMap { $0 as? CAMetalLayer }.first)
            XCTAssertTrue(renderer.presentingHDR)
            XCTAssertFalse(metal.isHidden)
            XCTAssertEqual(metal.pixelFormat, .rgba16Float)
            XCTAssertEqual(metal.colorspace?.name, CGColorSpace.extendedLinearDisplayP3)
            #if !os(visionOS)
            XCTAssertTrue(metal.wantsExtendedDynamicRangeContent)
            // What is in the drawable is for the display as it is. The
            // system maps it once more when it is let to, and white with it.
            XCTAssertNil(metal.edrMetadata)
            XCTAssertEqual(metal.toneMapMode, .never)
            #endif
        }
        renderer.setScreenSize(width: 64, height: 96)
        renderer.setBands([7: picture, 8: picture])
        let stitched = try XCTUnwrap(output)
        let stitchedPreview = try XCTUnwrap(renderer.hdrPreviewImage())
        let stitchedShot = try XCTUnwrap(renderer.hdrScreenshotImage())
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let context = CIContext(options: [.workingColorSpace: space])
        for preview in [directPreview, stitchedPreview, directShot, stitchedShot] {
            for (x, level) in [(8, Float(0.18)), (24, Float(1)), (40, Float(2)), (56, Float(10))] {
                var pixel = SIMD4<Float>()
                context.render(preview, toBitmap: &pixel, rowBytes: 16,
                               bounds: CGRect(x: x, y: 24, width: 1, height: 1),
                               format: .RGBAf, colorSpace: space)
                XCTAssertEqual(pixel.x, level, accuracy: level * 0.025)
            }
        }
        let converter = SDRVideoRenderer()
        for (frame, side) in [(picture, 64), (picture, 48), (picture, 32), (stitched, 72), (stitched, 48)] {
            let result = await converter.map(frame, maximumDimension: side)
            let pip = try XCTUnwrap(result)
            XCTAssertFalse(SDRVideoRenderer.needsMapping(pip))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(pip), kCVPixelFormatType_32BGRA)
            XCTAssertEqual(CVBufferCopyAttachment(pip, kCVImageBufferTransferFunctionKey, nil) as? String,
                           kCVImageBufferTransferFunction_sRGB as String)
            XCTAssertEqual(max(CVPixelBufferGetWidth(pip), CVPixelBufferGetHeight(pip)), side)
            let image = CIImage(cvPixelBuffer: pip)
            for (fraction, level) in [(0.125, Float(0.18)), (0.375, Float(1)), (0.875, Float(1))] {
                var pixel = SIMD4<Float>()
                context.render(image, toBitmap: &pixel, rowBytes: 16,
                    bounds: CGRect(x: fraction * image.extent.width, y: 12, width: 1, height: 1),
                    format: .RGBAf, colorSpace: space)
                XCTAssertEqual(pixel.x, level, accuracy: 0.015, "PiP patch at \(fraction) of \(image.extent)")
            }
        }
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(stitched), kCVPixelFormatType_64RGBAHalf)
        XCTAssertEqual(CVBufferCopyAttachment(stitched, kCVImageBufferTransferFunctionKey, nil) as? String,
                       kCVImageBufferTransferFunction_Linear as String)
        if let presenter = HDRVideoPresenter(), let device = presenter.layer.device {
            let queue = try XCTUnwrap(device.makeCommandQueue())
            for frame in [picture, stitched] {
                let height = CVPixelBufferGetHeight(frame)
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float, width: 64, height: height, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
                let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
                func check(headroom: Float?, expected: [Float]) throws {
                    let command = try XCTUnwrap(queue.makeCommandBuffer())
                    presenter.encode(frame, to: texture, on: command, headroom: headroom)
                    command.commit()
                    command.waitUntilCompleted()
                    XCTAssertEqual(command.status, .completed)
                    for row in stride(from: 24, to: height, by: 48) {
                        for (x, level) in zip([8, 27, 28, 29, 40, 56], expected) {
                            var pixel = SIMD4<UInt16>()
                            texture.getBytes(&pixel, bytesPerRow: 8,
                                from: MTLRegionMake2D(x, row, 1, 1), mipmapLevel: 0)
                            for channel in 0..<3 {
                                let value = Self.float(fromHalf: pixel[channel])
                                XCTAssertEqual(value, level, accuracy: level * 0.025)
                            }
                        }
                    }
                }
                try check(headroom: nil, expected: [0.18, 1, 1.05, 1, 2, 10])
                if device.supportsDynamicLibraries {
                    try check(headroom: 1, expected: [0.18, 1, 1, 1, 1, 1])
                    try check(headroom: 1.5, expected: [0.18, 1, 1.046, 1, 1.346, 1.5])
                    try check(headroom: 3.1, expected: [0.18, 1, 1.049, 1, 1.733, 3.1])
                }
            }
        }
        let sdr = try decodedPicture(width: 64, height: 48, colour: Self.orange)
        renderer.setBands([7: sdr, 8: sdr])
        XCTAssertFalse(renderer.receivingHDR)
        XCTAssertNil(renderer.hdrPreviewImage())
        XCTAssertNil(renderer.hdrScreenshotImage())
        let unchanged = await converter.map(sdr, maximumDimension: 48)
        XCTAssertTrue(unchanged === sdr)
        XCTAssertFalse(renderer.presentingHDR)
        XCTAssertFalse(renderer.containerLayer.sublayers?.contains { $0 is CAMetalLayer } ?? false)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(try XCTUnwrap(output)), kCVPixelFormatType_32BGRA)
    }

    private func pqPicture(width: Int, height: Int) throws -> CVPixelBuffer {
        let picture = try emptyDecodedPicture(
            width: width, height: height,
            format: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, saysDisplayP3: true)
        CVBufferSetAttachment(picture, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        return picture
    }

    /// A picture that came while the GPU was still at three others was left
    /// out. Where the desktop went still with it, an older one stayed up.
    func testAnHDRPictureThatFindsTheGPUBusyIsDrawnAfterwards() async throws {
        let presenter = try XCTUnwrap(HDRVideoPresenter())
        var drawn: [CVPixelBuffer] = []
        presenter.onDraw = { drawn.append($0) }
        // One at a time.
        XCTAssertEqual(presenter.inFlight.wait(timeout: .now()), .success)
        XCTAssertEqual(presenter.inFlight.wait(timeout: .now()), .success)
        defer { for _ in 0..<2 { presenter.inFlight.signal() } }
        let pictures = try (0..<3).map { _ in try pqPicture(width: 3840, height: 2160) }
        for picture in pictures {
            XCTAssertTrue(presenter.render(picture, at: nil, headroom: 2))
        }
        XCTAssertEqual(drawn.count, 1)

        let deadline = ContinuousClock.now + .seconds(5)
        while drawn.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(drawn.count, 2, "the one in between is out of date")
        XCTAssertTrue(drawn.last === pictures.last)
        XCTAssertFalse(presenter.dropWaiting())
    }

    /// Nothing may be drawn while the host has suspended it, and what was
    /// waiting to be is drawn afterwards.
    func testAnHDRPictureThatWaitsIsNotDrawnWhileNothingMayBe() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil)
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 3840, height: 2160)
        renderer.setBands([7: try pqPicture(width: 3840, height: 2160)])
        let presenter = try XCTUnwrap(renderer.hdrPresenter)
        for _ in 0..<3 { XCTAssertEqual(presenter.inFlight.wait(timeout: .now() + 5), .success) }
        presenter.inFlight.signal()
        defer { for _ in 0..<2 { presenter.inFlight.signal() } }
        var drawn: [CVPixelBuffer] = []
        presenter.onDraw = { drawn.append($0) }

        let pictures = try (0..<2).map { _ in try pqPicture(width: 3840, height: 2160) }
        for picture in pictures { renderer.setBands([7: picture]) }
        renderer.setPresentationSuspended(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(drawn.count, 1)

        renderer.setPresentationSuspended(false)
        XCTAssertEqual(drawn.count, 2)
        XCTAssertTrue(drawn.last === pictures.last)
    }

    /// iOS turns away what is drawn with the GPU in the background, where a
    /// Picture in Picture window goes on showing the session.
    func testAnHDRPictureIsLeftToTheLayerInTheBackgroundAndDrawnInFront() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil)
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        renderer.setBands([7: try pqPicture(width: 64, height: 48)])
        XCTAssertTrue(renderer.presentingHDR)
        var drawn: [CVPixelBuffer] = []
        try XCTUnwrap(renderer.hdrPresenter).onDraw = { drawn.append($0) }

        renderer.isAppInBackground = true
        var shown: CVPixelBuffer?
        renderer.onPicturePresented = { shown = $0 }
        let picture = try pqPicture(width: 64, height: 48)
        renderer.setBands([7: picture])
        XCTAssertTrue(shown === picture)
        XCTAssertFalse(renderer.presentingHDR)
        XCTAssertTrue(drawn.isEmpty)

        // The desktop has been still since.
        renderer.isAppInBackground = false
        XCTAssertTrue(renderer.presentingHDR)
        XCTAssertEqual(drawn.count, 1)
        XCTAssertTrue(drawn.first === picture)
    }

    func testEveryPixelFormatTheDecoderHasForEightBitsIsShownAsItIs() throws {
        for format in HEVCDecoder.directlyShownPixelFormats.sorted() {
            let renderer = VideoBandLayerRenderer()
            renderer.setScreenSize(width: 64, height: 48)
            var committed: CVPixelBuffer?
            renderer.onFrameCommitted = { buffer, _ in committed = buffer }

            let picture = try decodedPicture(
                width: 64, height: 48, colour: Self.orange, format: format)
            renderer.setBands([7: picture])

            XCTAssertTrue(committed === picture, "format \(format)")
        }
    }

    // MARK: - A layer that cannot show the decoder's pictures

    /// The layer showed the decoder's pictures wherever they were tried. On
    /// a device where it does not, it fails with every one it is given, and
    /// the pictures are then drawn again as BGRA first, as they always were
    /// before: the cost of that is the old cost, and the screen is not black.
    func testALayerThatKeepsFailingIsGivenThePicturesDrawnAgain() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        renderer.layerHasFailed = { true }
        var committed: [CVPixelBuffer] = []
        renderer.onFrameCommitted = { buffer, _ in committed.append(buffer) }

        for _ in 0..<5 {
            renderer.setBands([7: try decodedPicture(width: 64, height: 48, colour: Self.orange)])
        }

        // The first was put on a layer that had failed before it came, and
        // the three after it are what the layer failed with.
        XCTAssertEqual(renderer.directCommitCount, 3)
        XCTAssertFalse(renderer.showsDecodedPicturesAsTheyAre)
        let last = try XCTUnwrap(committed.last)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(last), kCVPixelFormatType_32BGRA)
        try assertColour(of: last, atX: 32, y: 24, is: Self.orange)
    }

    /// A layer fails once when the app comes back from being put away. It is
    /// emptied and goes on, and that is no reason to draw every picture
    /// again for the rest of the session.
    func testALayerThatFailedOnceIsStillGivenThePicturesAsTheyAre() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var failures = [false, true, false, false, true, false, false, false]
        renderer.layerHasFailed = { failures.isEmpty ? false : failures.removeFirst() }
        var committed: [CVPixelBuffer] = []
        renderer.onFrameCommitted = { buffer, _ in committed.append(buffer) }

        var pictures: [CVPixelBuffer] = []
        for _ in 0..<8 {
            let picture = try decodedPicture(width: 64, height: 48, colour: Self.orange)
            pictures.append(picture)
            renderer.setBands([7: picture])
        }

        XCTAssertTrue(renderer.showsDecodedPicturesAsTheyAre)
        XCTAssertEqual(renderer.directCommitCount, 8)
        XCTAssertTrue(committed.last === pictures.last)
    }

    func testFailuresFarApartAreNotTakenForALayerThatCannotShowThePictures() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        renderer.layerHasFailed = { true }
        var now: UInt64 = 1_000_000_000
        renderer.uptimeNanoseconds = { now }

        for _ in 0..<12 {
            renderer.setBands([7: try decodedPicture(width: 64, height: 48, colour: Self.orange)])
            now += 6_000_000_000
        }

        XCTAssertTrue(renderer.showsDecodedPicturesAsTheyAre)
        XCTAssertEqual(renderer.directCommitCount, 12)
    }

    func testALayerThatFailsWithStitchedPicturesIsNotCounted() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        renderer.layerHasFailed = { true }

        // A padded picture is clipped by the stitching, so what is on the
        // layer when it fails is not the decoder's own.
        for _ in 0..<5 {
            renderer.setBands([7: try decodedPicture(width: 64, height: 56, colour: Self.orange)])
        }

        XCTAssertTrue(renderer.showsDecodedPicturesAsTheyAre)
    }

    func testAPictureWithPaddingBelowTheDesktopIsStillClippedToIt() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in committed = buffer }

        let padded = try decodedPicture(width: 64, height: 56, colour: Self.orange)
        renderer.setBands([7: padded])

        let frame = try XCTUnwrap(committed)
        XCTAssertFalse(frame === padded)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 48)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(renderer.directCommitCount, 0)
        try assertColour(of: frame, atX: 32, y: 24, is: Self.orange)
    }

    func testSeveralBandsAreStillStitchedIntoOnePicture() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in committed = buffer }

        renderer.setBands([
            10: try decodedPicture(width: 64, height: 24, colour: Self.orange),
            11: try decodedPicture(width: 64, height: 24, colour: Self.teal),
        ])

        let frame = try XCTUnwrap(committed)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 48)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(renderer.directCommitCount, 0)
        try assertColour(of: frame, atX: 32, y: 12, is: Self.orange)
        try assertColour(of: frame, atX: 32, y: 36, is: Self.teal)
    }

    func testAStitchedPictureSaysItsColoursAreDisplayP3() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in committed = buffer }

        renderer.setBands([
            10: try decodedPicture(width: 64, height: 24, colour: Self.orange),
            11: try decodedPicture(width: 64, height: 24, colour: Self.teal),
        ])

        let frame = try XCTUnwrap(committed)
        let primaries = try XCTUnwrap(
            CVBufferCopyAttachment(frame, kCVImageBufferColorPrimariesKey, nil))
        let transfer = try XCTUnwrap(
            CVBufferCopyAttachment(frame, kCVImageBufferTransferFunctionKey, nil))
        XCTAssertTrue(CFEqual(primaries, kCVImageBufferColorPrimaries_P3_D65), "\(primaries)")
        XCTAssertTrue(CFEqual(transfer, kCVImageBufferTransferFunction_sRGB), "\(transfer)")
        XCTAssertNil(
            CVBufferCopyAttachment(frame, kCVImageBufferCGColorSpaceKey, nil),
            "Said twice, a display layer acts on it twice")
    }

    /// The red of Display P3 is a colour sRGB has no numbers for. A Mac
    /// sends its screen as Display P3, and stitching must not bring what it
    /// sent down to sRGB.
    func testAStitchedPictureKeepsAColourThatSRGBCannotHold() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in committed = buffer }
        let fullRed = Colour(red: 1, green: 0, blue: 0)

        renderer.setBands([
            10: try decodedPicture(
                width: 64, height: 24, colour: fullRed, saysDisplayP3: true),
            11: try decodedPicture(
                width: 64, height: 24, colour: Self.orange, saysDisplayP3: true),
        ])

        let frame = try XCTUnwrap(committed)
        try assertColour(of: frame, atX: 32, y: 12, is: fullRed, asDisplayP3: true)
        try assertColour(of: frame, atX: 32, y: 36, is: Self.orange, asDisplayP3: true)
    }

    /// A picture of ten bits a sample is drawn again as BGRA by the decoder,
    /// and what was drawn again goes the way it always went.
    func testAPictureThatWasDrawnAgainAsBGRAIsStitchedAsItAlwaysWas() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: CVPixelBuffer?
        renderer.onFrameCommitted = { buffer, _ in committed = buffer }

        let drawnAgain = try packedPicture(width: 64, height: 48, colour: Self.orange)
        renderer.setBands([7: drawnAgain])

        let frame = try XCTUnwrap(committed)
        XCTAssertFalse(frame === drawnAgain)
        XCTAssertEqual(renderer.directCommitCount, 0)
    }

    func testTheNextPictureIsShownAsItIsToo() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: [CVPixelBuffer] = []
        renderer.onFrameCommitted = { buffer, _ in committed.append(buffer) }

        let first = try decodedPicture(width: 64, height: 48, colour: Self.orange)
        let second = try decodedPicture(width: 64, height: 48, colour: Self.teal)
        renderer.setBands([7: first])
        renderer.setBands([7: second])

        XCTAssertEqual(committed.count, 2)
        XCTAssertTrue(committed.last === second)
        XCTAssertEqual(renderer.directCommitCount, 2)
    }

    func testAPictureThatCameWhileNothingMightBeShownIsShownAsItIsAfterwards() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        var committed: [CVPixelBuffer] = []
        renderer.onFrameCommitted = { buffer, _ in committed.append(buffer) }

        renderer.setPresentationSuspended(true)
        let picture = try decodedPicture(width: 64, height: 48, colour: Self.orange)
        renderer.setBands([7: picture])
        XCTAssertTrue(committed.isEmpty)

        renderer.setPresentationSuspended(false)

        XCTAssertEqual(committed.count, 1)
        XCTAssertTrue(committed.first === picture)
    }

    // MARK: - What is made of the picture shown

    func testASnapshotOfADecodedPictureHasItsColours() throws {
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: 64, height: 48)
        renderer.setBands([7: try decodedPicture(width: 64, height: 48, colour: Self.orange)])

        let snapshot = try XCTUnwrap(renderer.snapshotImage())

        XCTAssertEqual(snapshot.width, 64)
        XCTAssertEqual(snapshot.height, 48)
        try assertColour(of: snapshot, atX: 32, y: 24, is: Self.orange)
    }

    func testBrightnessIsRaisedOnADecodedPictureAsOnOneDrawnAgain() throws {
        guard VNCBrightnessCapability.isEDRPresentationAvailable else {
            throw XCTSkip("Brightness is not raised on this system")
        }
        let decoded = VNCBrightnessPresenter(contentsGravity: .resize)
        decoded.setSource(
            try decodedPicture(width: 64, height: 48, colour: Self.orange), gain: 2)
        let drawnAgain = VNCBrightnessPresenter(contentsGravity: .resize)
        drawnAgain.setSource(
            try packedPicture(width: 64, height: 48, colour: Self.orange), gain: 2)

        XCTAssertEqual(decoded.presentedPixelFormat, kCVPixelFormatType_64RGBAHalf)
        let fromDecoded = try raisedColour(of: decoded)
        let fromDrawnAgain = try raisedColour(of: drawnAgain)
        for (one, other) in zip(fromDecoded, fromDrawnAgain) {
            XCTAssertEqual(one, other, accuracy: 0.03, "\(fromDecoded) against \(fromDrawnAgain)")
        }
        XCTAssertGreaterThan(
            fromDecoded[0], 0.65,
            "The red of the picture is 0.58 of full in linear light, and has to have been raised")
    }

    func testTheLoginScreenIsReadFromADecodedPicture() throws {
        let image = try loginScreenImage(width: 1280, height: 800)
        let fromImage = try AppleLoginScreenDetector.recognize(cgImage: image)
        guard fromImage.isLoginScreen else {
            throw XCTSkip("Text is not recognized here at all: \(fromImage.evidence)")
        }

        let picture = try decodedPicture(from: image)
        let fromPicture = try AppleLoginScreenDetector.recognize(pixelBuffer: picture)

        XCTAssertTrue(fromPicture.isLoginScreen, fromPicture.evidence)
    }

    // MARK: - What the decoder hands over

    func testTheDecoderHandsOverItsOwnPictureWhenAsked() throws {
        let stream = try encodedPicture(width: 256, height: 128)

        let format = try decodedFormat(of: stream, deliversDecodedPictures: true)

        XCTAssertTrue(
            HEVCDecoder.directlyShownPixelFormats.contains(format),
            "format \(format)")
    }

    func testTheDecoderDrawsItsPictureAgainAsBGRAOtherwise() throws {
        let stream = try encodedPicture(width: 256, height: 128)

        let format = try decodedFormat(of: stream, deliversDecodedPictures: false)

        XCTAssertEqual(format, kCVPixelFormatType_32BGRA)
    }

    func testAStreamOfOneTileComesOutAsTheDecodersOwnPictures() throws {
        let stream = try encodedPicture(width: 256, height: 128)

        let picture = try pictureOut(of: stream, sentAsTiles: 1)

        XCTAssertTrue(
            HEVCDecoder.directlyShownPixelFormats.contains(
                CVPixelBufferGetPixelFormatType(picture)))
    }

    /// The bands of a stream of several tiles are stitched into one
    /// picture, and the stitching draws each from the decoder's format
    /// itself. Drawn into BGRA first, every band was drawn twice.
    func testAStreamOfSeveralTilesComesOutAsTheDecodersOwnPicturesToo() throws {
        let stream = try encodedPicture(width: 256, height: 128)

        let band = try pictureOut(of: stream, sentAsTiles: 4)

        XCTAssertTrue(
            HEVCDecoder.directlyShownPixelFormats.contains(
                CVPixelBufferGetPixelFormatType(band)))
    }

    /// A Mac's stream says its numbers are Display P3's. The picture the
    /// decoder draws from one has to show the colours that were sent, read
    /// as that picture says its own colours are.
    func testAPictureTheDecoderDrewAgainShowsTheColoursThatWereSent() throws {
        let stream = try encodedPicture(width: 256, height: 128, saysDisplayP3: true)
        let asDecoded = try decodedPicture(of: stream, deliversDecodedPictures: true)
        let primaries = CVBufferCopyAttachment(asDecoded, kCVImageBufferColorPrimariesKey, nil)
        guard let primaries, CFEqual(primaries, kCVImageBufferColorPrimaries_P3_D65) else {
            throw XCTSkip("The encoder here would not say its stream is Display P3")
        }

        let drawnAgain = try decodedPicture(of: stream, deliversDecodedPictures: false)

        XCTAssertEqual(CVPixelBufferGetPixelFormatType(drawnAgain), kCVPixelFormatType_32BGRA)
        try assertColour(of: drawnAgain, atX: 128, y: 64, is: Self.orange, asDisplayP3: true)
    }

    // MARK: - Pictures

    private struct Colour {
        let red: Double
        let green: Double
        let blue: Double
    }

    private static let orange = Colour(red: 200.0 / 255, green: 100.0 / 255, blue: 50.0 / 255)
    private static let teal = Colour(red: 40.0 / 255, green: 180.0 / 255, blue: 150.0 / 255)

    /// A picture in one of the decoder's own formats, all of one colour,
    /// that says of itself whose its numbers are: sRGB's, or Display P3's
    /// as a Mac's stream says.
    private func decodedPicture(
        width: Int,
        height: Int,
        colour: Colour,
        format: OSType = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
        saysDisplayP3: Bool = false
    ) throws -> CVPixelBuffer {
        let buffer = try emptyDecodedPicture(
            width: width, height: height, format: format, saysDisplayP3: saysDisplayP3)
        let fullRange = format == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let sample = Self.sample(of: colour, fullRange: fullRange)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            .assumingMemoryBound(to: UInt8.self)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 0) {
            for x in 0..<CVPixelBufferGetWidthOfPlane(buffer, 0) {
                luma[y * lumaRow + x] = sample.y
            }
        }
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
            .assumingMemoryBound(to: UInt8.self)
        let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
            for x in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
                chroma[y * chromaRow + x * 2] = sample.cb
                chroma[y * chromaRow + x * 2 + 1] = sample.cr
            }
        }
        return buffer
    }

    /// A full-range 4:4:4 picture with the pixels of an image.
    private func decodedPicture(from image: CGImage) throws -> CVPixelBuffer {
        let width = image.width
        let height = image.height
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)

        let buffer = try emptyDecodedPicture(
            width: width, height: height,
            format: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            .assumingMemoryBound(to: UInt8.self)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
            .assumingMemoryBound(to: UInt8.self)
        let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = pixels + (y * width + x) * 4
                let sample = Self.sample(
                    of: Colour(
                        red: Double(pixel[2]) / 255,
                        green: Double(pixel[1]) / 255,
                        blue: Double(pixel[0]) / 255),
                    fullRange: true)
                luma[y * lumaRow + x] = sample.y
                chroma[y * chromaRow + x * 2] = sample.cb
                chroma[y * chromaRow + x * 2 + 1] = sample.cr
            }
        }
        return buffer
    }

    private func emptyDecodedPicture(
        width: Int,
        height: Int,
        format: OSType,
        saysDisplayP3: Bool = false
    ) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, format,
                attributes as CFDictionary, &made),
            kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        Self.say(saysDisplayP3: saysDisplayP3, of: buffer)
        return buffer
    }

    /// What a decoder says of a picture's colours.
    private static func say(saysDisplayP3: Bool, of buffer: CVPixelBuffer) {
        CVBufferSetAttachment(
            buffer, kCVImageBufferColorPrimariesKey,
            saysDisplayP3
                ? kCVImageBufferColorPrimaries_P3_D65
                : kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate)
        CVBufferSetAttachment(
            buffer, kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(
            buffer, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    /// One colour as the three samples of a BT.709 picture.
    private static func sample(
        of colour: Colour,
        fullRange: Bool
    ) -> (y: UInt8, cb: UInt8, cr: UInt8) {
        let luma = 0.2126 * colour.red + 0.7152 * colour.green + 0.0722 * colour.blue
        let blueDifference = (colour.blue - luma) / 1.8556
        let redDifference = (colour.red - luma) / 1.5748
        func byte(_ value: Double) -> UInt8 { UInt8(min(255, max(0, value.rounded()))) }
        if fullRange {
            return (
                byte(luma * 255),
                byte(blueDifference * 255 + 128),
                byte(redDifference * 255 + 128))
        }
        return (
            byte(luma * 219 + 16),
            byte(blueDifference * 224 + 128),
            byte(redDifference * 224 + 128))
    }

    /// A BGRA picture, all of one colour: what the decoder hands over when
    /// it has drawn its picture again.
    private func packedPicture(
        width: Int,
        height: Int,
        colour: Colour
    ) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &made),
            kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            .assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                base[y * row + x * 4] = UInt8((colour.blue * 255).rounded())
                base[y * row + x * 4 + 1] = UInt8((colour.green * 255).rounded())
                base[y * row + x * 4 + 2] = UInt8((colour.red * 255).rounded())
                base[y * row + x * 4 + 3] = 255
            }
        }
        return buffer
    }

    /// A dark screen with the words of a lock screen where macOS puts them.
    private func loginScreenImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue))
        context.setFillColor(CGColor(red: 0.08, green: 0.1, blue: 0.16, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 44, nil)
        let text = NSAttributedString(
            string: "Enter Password",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                    CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            ])
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        context.textPosition = CGPoint(
            x: (CGFloat(width) - bounds.width) / 2,
            y: CGFloat(height) * 0.2)
        CTLineDraw(line, context)
        return try XCTUnwrap(context.makeImage())
    }

    // MARK: - Reading colours

    /// Checks a colour of a picture, read as the picture says its colours
    /// are and written as sRGB's numbers, or as Display P3's.
    private func assertColour(
        of buffer: CVPixelBuffer,
        atX x: Int,
        y: Int,
        is colour: Colour,
        asDisplayP3: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var made: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &made)
        try assertColour(
            of: try XCTUnwrap(made, file: file, line: line),
            atX: x, y: y, is: colour, asDisplayP3: asDisplayP3, file: file, line: line)
    }

    private func assertColour(
        of image: CGImage,
        atX x: Int,
        y: Int,
        is colour: Colour,
        asDisplayP3: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: try XCTUnwrap(CGColorSpace(
                name: asDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let pixel = pixels + (y * image.width + x) * 4
        assertAlike(
            (Double(pixel[2]) / 255, Double(pixel[1]) / 255, Double(pixel[0]) / 255),
            colour, file: file, line: line)
    }

    /// Alike to within what eight bits and one drawing lose.
    private func assertAlike(
        _ found: (Double, Double, Double),
        _ colour: Colour,
        file: StaticString,
        line: UInt
    ) {
        let message = "found \(found), wanted \(colour)"
        XCTAssertEqual(found.0, colour.red, accuracy: 0.02, message, file: file, line: line)
        XCTAssertEqual(found.1, colour.green, accuracy: 0.02, message, file: file, line: line)
        XCTAssertEqual(found.2, colour.blue, accuracy: 0.02, message, file: file, line: line)
    }

    /// The colour in the middle of what a presenter shows with its
    /// brightness raised, in the linear space it is shown in.
    private func raisedColour(of presenter: VNCBrightnessPresenter) throws -> [Float] {
        let contents = try XCTUnwrap(presenter.layer.contents)
        let surface = try XCTUnwrap(contents as? IOSurface)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let image = CIImage(ioSurface: unsafeBitCast(surface, to: IOSurfaceRef.self))
        var pixel = [Float](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: space, .workingFormat: CIFormat.RGBAf]).render(
            image,
            toBitmap: &pixel,
            rowBytes: 16,
            bounds: CGRect(x: 32, y: 24, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: space)
        return Array(pixel[0..<3])
    }

    // MARK: - A stream to decode

    private struct EncodedPicture {
        var videoParameters: Data?
        var sequenceParameters: Data?
        var pictureParameters: Data?
        var units: [Data] = []
    }

    private final class Collected<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        func set(_ value: Value) {
            lock.lock()
            stored = value
            lock.unlock()
        }
        var value: Value? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    /// One picture as a High Performance stream carries it: the three
    /// parameter sets and the units of the picture itself.
    private func encodedPicture(
        width: Int,
        height: Int,
        saysDisplayP3: Bool = false
    ) throws -> EncodedPicture {
        var made: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &made) == noErr,
              let session = made else {
            throw XCTSkip("There is no HEVC encoder here to make a stream with")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_AllowFrameReordering,
            value: kCFBooleanFalse)
        // Eight bits, as a Mac sends without HDR. Left to itself the encoder
        // of a simulator makes ten of them.
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_ProfileLevel,
            value: kVTProfileLevel_HEVC_Main_AutoLevel)

        let source = try packedPicture(width: width, height: height, colour: Self.orange)
        if saysDisplayP3 {
            Self.say(saysDisplayP3: true, of: source)
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_ColorPrimaries,
                value: kCVImageBufferColorPrimaries_P3_D65)
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_TransferFunction,
                value: kCVImageBufferTransferFunction_sRGB)
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_YCbCrMatrix,
                value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        let encoded = Collected<CMSampleBuffer>()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: source,
            presentationTimeStamp: CMTime(value: 0, timescale: 600),
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { status, _, sample in
            if status == noErr, let sample { encoded.set(sample) }
        }
        guard status == noErr else {
            throw XCTSkip("The HEVC encoder here would not take a picture: \(status)")
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard let sample = encoded.value,
              let description = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            throw XCTSkip("The HEVC encoder here made nothing of the picture")
        }

        var picture = EncodedPicture()
        var count = 0
        var lengthSize: Int32 = 0
        XCTAssertEqual(
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                description, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &lengthSize),
            noErr)
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            XCTAssertEqual(
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil),
                noErr)
            let set = Data(bytes: try XCTUnwrap(pointer), count: size)
            switch (set[0] >> 1) & 0x3f {
            case 32: picture.videoParameters = set
            case 33: picture.sequenceParameters = set
            case 34: picture.pictureParameters = set
            default: break
            }
        }

        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        let length = bytes.count
        XCTAssertEqual(
            bytes.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: length,
                    destination: raw.baseAddress!)
            },
            noErr)
        var offset = 0
        while offset + Int(lengthSize) <= bytes.count {
            var size = 0
            for index in 0..<Int(lengthSize) {
                size = size << 8 | Int(bytes[offset + index])
            }
            offset += Int(lengthSize)
            guard size > 0, offset + size <= bytes.count else { break }
            picture.units.append(bytes.subdata(in: offset..<offset + size))
            offset += size
        }
        XCTAssertFalse(picture.units.isEmpty)
        return picture
    }

    /// The picture that comes out of a video stream fed one encoded
    /// picture, a packet for each of its units as a stream of one source
    /// carries them.
    private func pictureOut(
        of stream: EncodedPicture,
        sentAsTiles tiles: Int
    ) throws -> CVPixelBuffer {
        let handedOver = Collected<HandedOver>()
        let arrived = expectation(description: "a picture comes out of the stream")
        arrived.assertForOverFulfill = false
        let manager = VideoStreamManager()
        manager.startStream(
            streamID: 1,
            width: 256,
            height: 128,
            usesDecodingOrderNumbers: false,
            numberOfTiles: tiles
        ) { buffer, _ in
            handedOver.set(HandedOver(picture: buffer))
            arrived.fulfill()
        }
        defer { manager.stopStream() }

        var sequence: UInt16 = 0
        func send(_ unit: Data, endsThePicture: Bool) {
            // Version 2, payload type 100, one timestamp, one source.
            var packet = Data([
                0x80, UInt8((endsThePicture ? 0x80 : 0) | 100),
                UInt8(sequence >> 8), UInt8(sequence & 0xff),
                0, 0, 0, 1,
                0, 0, 0, 7,
            ])
            packet.append(unit)
            sequence += 1
            manager.feedRTPData(packet)
        }
        for set in [stream.videoParameters, stream.sequenceParameters, stream.pictureParameters] {
            send(try XCTUnwrap(set), endsThePicture: false)
        }
        for (index, unit) in stream.units.enumerated() {
            send(unit, endsThePicture: index == stream.units.count - 1)
        }

        wait(for: [arrived], timeout: 10)
        return try XCTUnwrap(handedOver.value, "Nothing came out of the stream").picture
    }

    /// The pixel format of the picture a decoder hands over for a stream.
    private func decodedFormat(
        of stream: EncodedPicture,
        deliversDecodedPictures: Bool
    ) throws -> OSType {
        CVPixelBufferGetPixelFormatType(try decodedPicture(
            of: stream, deliversDecodedPictures: deliversDecodedPictures))
    }

    private struct HandedOver: @unchecked Sendable {
        let picture: CVPixelBuffer
    }

    /// The picture a decoder hands over for a stream.
    private func decodedPicture(
        of stream: EncodedPicture,
        deliversDecodedPictures: Bool
    ) throws -> CVPixelBuffer {
        let handedOver = Collected<HandedOver>()
        let arrived = expectation(description: "a picture is handed over")
        let decoder = HEVCDecoder(
            frameCallback: { buffer, _, _ in
                handedOver.set(HandedOver(picture: buffer))
                arrived.fulfill()
            },
            failureCallback: { _, _, _ in arrived.fulfill() },
            deliversDecodedPictures: deliversDecodedPictures)
        try decoder.updateFormatDescription(
            sps: try XCTUnwrap(stream.sequenceParameters),
            pps: try XCTUnwrap(stream.pictureParameters),
            vps: stream.videoParameters)
        try decoder.decode(
            nalUnits: stream.units,
            presentationTime: CMTime(value: 0, timescale: 600))
        wait(for: [arrived], timeout: 10)
        return try XCTUnwrap(handedOver.value, "The decoder handed nothing over").picture
    }
}
