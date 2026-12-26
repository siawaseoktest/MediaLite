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
        for suffix in ["webm", "MKV", "txt", "png"] {
            XCTAssertThrowsError(try MediaFileImporter.type(for: suffix, photo: false))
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
