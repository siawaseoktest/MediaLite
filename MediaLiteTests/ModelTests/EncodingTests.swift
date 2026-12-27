import XCTest
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
@testable import MediaLite

final class EncodingTests: XCTestCase {
    func testResolution() {
        let portrait = CGSize(width: 2160, height: 3840)
        XCTAssertEqual(ResolutionLimit.fullHD.size(for: portrait, video: true), CGSize(width: 1080, height: 1920))
        let small = CGSize(width: 321, height: 241)
        XCTAssertEqual(ResolutionLimit.hd.size(for: small), small)
        XCTAssertEqual(ResolutionLimit.hd.size(for: small, video: true), CGSize(width: 320, height: 240))
    }
}

extension EncodingTests {
    func testFileTypes() throws {
        XCTAssertEqual(try MediaFileImporter.type(for: "JPG", photo: true), .jpeg)
        XCTAssertEqual(try MediaFileImporter.type(for: "mov", photo: false), .quickTimeMovie)
        XCTAssertEqual(try MediaFileImporter.type(for: "mp4", photo: false), .mpeg4Movie)
        let webm = try MediaFileImporter.type(for: "webm", photo: false)
        XCTAssertEqual(webm, try XCTUnwrap(UTType("org.webmproject.webm")))
        XCTAssertTrue(webm.conforms(to: .movie))
        let mkv = try MediaFileImporter.type(for: "MKV", photo: false)
        XCTAssertEqual(mkv, try XCTUnwrap(UTType("org.matroska.mkv")))
        XCTAssertTrue(mkv.conforms(to: .movie))
        for suffix in ["txt", "png"] {
            XCTAssertThrowsError(try MediaFileImporter.type(for: suffix, photo: false)) { error in
                XCTAssertEqual(error as? MediaFileImporter.Failure, .unsupported)
            }
        }
    }
}

extension EncodingTests {
    func testTargetBudgetAndSearch() {
        var settings = EncodingSettings()
        settings.targetBytes = 1_000_000
        XCTAssertEqual(settings.videoBudget(seconds: 10, audio: 128_000), 608_000)
        XCTAssertEqual(settings.videoBudget(seconds: 10, audio: 0), 736_000)
        var attempts: [CGFloat] = []
        QualitySearch.run { quality in
            attempts.append(quality)
            return quality <= 0.7
        }
        XCTAssertEqual(attempts.count, 6)
        XCTAssertEqual(attempts.last ?? 0, 0.7, accuracy: 0.016)
    }

    func testTargetPhoto() async throws {
        let source = try SyntheticAssetGenerator.createJPEG(width: 1200, height: 900)
        let output = TempFileManager.shared.createTempFileURL(extension: "jpg")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        var settings = EncodingSettings()
        settings.targetBytes = 20_000
        let result = try await PhotoCompressorService(settings: settings).compressPhoto(
            at: source, strength: .medium, destinationURL: output
        )
        XCTAssertGreaterThan(result.compressedSize, 0)
        XCTAssertLessThanOrEqual(result.compressedSize, 20_000)
    }
}

extension EncodingTests {
    func testVideoRates() {
        let size = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(CompressionStrength.medium.videoRate(size: size, fps: 30, hevc: false), 7_464_960)
        XCTAssertEqual(CompressionStrength.medium.videoRate(size: size, fps: 30, hevc: true), 4_478_976)
    }

    func testVideoLimits() async throws {
        let source = try await SyntheticAssetGenerator.createVideo(
            durationSeconds: 1, fps: 30, resolution: CGSize(width: 960, height: 540), hasAudio: false, isHDR: false
        )
        let output = TempFileManager.shared.createTempFileURL(extension: "mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        var settings = EncodingSettings()
        settings.codec = .h264
        settings.fpsLimit = 24
        settings.resolution = .compact
        let process = VideoProcessorService(settings: settings).processVideo(
            at: source, mode: .reduceSize, strength: .medium, destinationURL: output
        )
        _ = try await process.task.value
        let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        let rate = try await track.load(.nominalFrameRate)
        XCTAssertEqual(size, CGSize(width: 640, height: 360))
        XCTAssertEqual(rate, 24, accuracy: 1)
    }
}

extension EncodingTests {
    func testRemoveMetadataAfterRotation() async throws {
        let source = try SyntheticAssetGenerator.createHEIC(width: 320, height: 240, orientation: .right)
        let output = TempFileManager.shared.createTempFileURL(extension: "jpg")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        var settings = EncodingSettings()
        settings.photoFormat = .jpeg
        settings.keepMetadata = false
        let result = try await PhotoCompressorService(settings: settings).compressPhoto(
            at: source, strength: .medium, destinationURL: output
        )
        XCTAssertEqual(result.format, .jpeg)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 240)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 320)
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
    }
}

extension EncodingTests {
    func testImportUsesImageContentAndProtectsActiveCopies() async throws {
        let files = TempFileManager(tempSubdirectoryName: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: files.baseDirectory) }
        let source = files.baseDirectory.appendingPathComponent("旅行_京都.png")
        try SyntheticAssetGenerator.createJPEG(destinationURL: source)
        let item = try await MediaFileImporter.load(source, photo: true, files: files)
        let local = try XCTUnwrap(item.url)
        XCTAssertNotEqual(source, local)
        XCTAssertEqual(try Data(contentsOf: local), try Data(contentsOf: source))
        XCTAssertEqual(item.format, .jpeg)
        XCTAssertEqual(item.suggestedFileName, source.lastPathComponent)
        let out = files.reserve(extension: "jpg", originalName: item.suggestedFileName)
        let other = files.reserve(extension: "jpg", originalName: item.suggestedFileName)
        XCTAssertEqual(out.lastPathComponent, "旅行_京都_compressed.jpg")
        XCTAssertNotEqual(other, out)
        try Data([1]).write(to: out)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: local.path)
        try files.purgeOrphanedTempFiles(olderThan: 1)
        try files.purgeAllTempFiles()
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertThrowsError(try MediaFileImporter.validatePhoto(.png, imageCount: 2))
        XCTAssertThrowsError(try MediaFileImporter.validatePhoto(.tiff, imageCount: 1))
    }

    func testQualityFloorsAndEarlyExit() {
        for (strength, floor) in [(CompressionStrength.low, 0.8), (.medium, 0.6), (.high, 0.4)] {
            XCTAssertEqual(strength.minimumQuality, CGFloat(floor))
            var attempts: [CGFloat] = []
            QualitySearch.run(minimum: strength.minimumQuality, closeEnough: { true }) {
                attempts.append($0)
                return true
            }
            XCTAssertEqual(attempts.count, 1)
            XCTAssertTrue(attempts.allSatisfy { $0 >= strength.minimumQuality })
        }
    }

    func testAdaptiveAudioAndImpossibleTargets() throws {
        var settings = EncodingSettings()
        XCTAssertEqual(EncodingSettings.minimumVideoBytes(seconds: 600, hasAudio: true), 6_521_740)
        settings.targetBytes = 5_000_000
        XCTAssertThrowsError(try settings.audioBudget(seconds: 600, hasAudio: true, preferred: 192_000))
        XCTAssertEqual(try settings.audioBudget(seconds: 600, hasAudio: false, preferred: 192_000), 0)
        settings.targetBytes = 7_000_000
        XCTAssertEqual(try settings.audioBudget(seconds: 600, hasAudio: true, preferred: 192_000), 64_000)
        settings.targetBytes = 10_000_000
        XCTAssertEqual(try settings.audioBudget(seconds: 600, hasAudio: true, preferred: 192_000), 96_000)
    }

    func testRateMatrixAndNormalizedRotations() {
        for width in [1280, 1920, 3840] {
            let size = CGSize(width: width, height: width * 9 / 16)
            for hevc in [false, true] {
                for strength in CompressionStrength.allCases {
                    let base = strength.videoRate(size: size, fps: 30, hevc: hevc)
                    XCTAssertEqual(strength.videoRate(size: size, fps: 60, hevc: hevc), base * 2, accuracy: 1)
                }
            }
            let scaled = ResolutionLimit.compact.size(for: size, video: true)
            for turns in 1...3 {
                var rotation = CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2)
                rotation.tx = size.height
                rotation.ty = size.width
                let transform = VideoMetadata.normalized(rotation, for: scaled)
                let bounds = CGRect(origin: .zero, size: scaled).applying(transform)
                XCTAssertEqual(bounds.minX, 0, accuracy: 0.001)
                XCTAssertEqual(bounds.minY, 0, accuracy: 0.001)
                XCTAssertEqual(bounds.width, turns == 2 ? 640 : 360, accuracy: 0.001)
                XCTAssertEqual(bounds.height, turns == 2 ? 360 : 640, accuracy: 0.001)
            }
        }
    }

    func testExifCaptureDatePolicy() async throws {
        let source = try SyntheticAssetGenerator.createJPEG(hasExif: true)
        defer { try? FileManager.default.removeItem(at: source) }
        for keep in [true, false] {
            let destination = TempFileManager.shared.createTempFileURL(extension: "jpg")
            defer { try? FileManager.default.removeItem(at: destination) }
            var settings = EncodingSettings()
            settings.photoFormat = .jpeg
            settings.keepMetadata = keep
            _ = try await PhotoCompressorService(settings: settings).compressPhoto(
                at: source, strength: .low, destinationURL: destination)
            let image = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, keep ? "2026:01:01 12:00:00" : nil)
        }
    }
}

extension EncodingTests {
    func testHDRPolicyAndCompatibilityOutput() async throws {
        let source = try await SyntheticAssetGenerator.createVideo(
            durationSeconds: 0.5, fps: 30, resolution: CGSize(width: 640, height: 480),
            hasAudio: true, isHDR: true)
        defer { try? FileManager.default.removeItem(at: source) }
        for mode in VideoProcessingMode.allCases {
            let output = TempFileManager.shared.createTempFileURL(extension: "mp4")
            defer { try? FileManager.default.removeItem(at: output) }
            var settings = EncodingSettings()
            settings.toneMapHDR = mode != .reduceSize
            let service = VideoProcessorService(settings: settings)
            let process = service.processVideo(at: source, mode: mode, strength: .medium, destinationURL: output)
            let result = try await process.task.value
            XCTAssertGreaterThan(result.processedSize, 0)
            let metadata = try await service.inspectVideo(at: output)
            XCTAssertEqual(metadata.isHDR, mode == .reduceSize)
            XCTAssertEqual(metadata.codec, mode == .reduceSize ? "HEVC" : "H.264")
            XCTAssertTrue(metadata.hasAudio)
            let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)
            let description = try XCTUnwrap(descriptions.first)
            let properties = try XCTUnwrap(CMFormatDescriptionGetExtensions(description) as? [CFString: Any])
            let transfer = properties[kCVImageBufferTransferFunctionKey] as? String
            XCTAssertEqual(transfer, mode == .reduceSize
                ? kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
                : kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        }
    }

    func testPortraitResizeWritesNormalizedTransform() async throws {
        let source = try await SyntheticAssetGenerator.createVideo(
            durationSeconds: 0.5, fps: 30, resolution: CGSize(width: 960, height: 540),
            hasAudio: false, isHDR: false,
            transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 540, ty: 0))
        let output = TempFileManager.shared.createTempFileURL(extension: "mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: output)
        }
        var settings = EncodingSettings()
        settings.resolution = .compact
        let service = VideoProcessorService(settings: settings)
        let process = service.processVideo(at: source, mode: .compressAndConvert, strength: .low, destinationURL: output)
        let result = try await process.task.value
        XCTAssertEqual(result.displaySize, CGSize(width: 360, height: 640))
        let metadata = try await service.inspectVideo(at: output)
        XCTAssertEqual(metadata.preferredTransform.tx, 360, accuracy: 0.01)
        XCTAssertEqual(metadata.preferredTransform.ty, 0, accuracy: 0.01)
    }

    @MainActor
    func testTargetSizeCommitKeepsExistingBytesUntilValidEdit() {
        XCTAssertEqual(TargetSizeControl.committed(nil, current: 3_450_000), 3_450_000)
        XCTAssertEqual(TargetSizeControl.committed("", current: 3_450_000), 3_450_000)
        XCTAssertEqual(TargetSizeControl.committed("0", current: 3_450_000), 1_000)
        XCTAssertEqual(TargetSizeControl.committed("120000", current: 3_450_000), 100_000_000_000)
        XCTAssertNil(TargetSizeControl.committed("123", current: nil))
    }
}
