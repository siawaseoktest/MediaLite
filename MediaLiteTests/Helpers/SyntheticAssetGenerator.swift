//
//  SyntheticAssetGenerator.swift
//  MediaLiteTests
//
//  Production-grade synthetic media asset generator for unit and end-to-end tests.
//  Dynamically synthesizes valid images, videos, audio streams, and corrupted test files
//  using Apple native frameworks (CoreGraphics, ImageIO, AVFoundation, AudioToolbox).
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox
#if canImport(VideoToolbox)
import VideoToolbox
#endif

// MARK: - Synthetic Asset Errors

public enum SyntheticAssetError: LocalizedError, Sendable {
    case contextCreationFailed
    case imageCreationFailed
    case destinationCreationFailed
    case finalizationFailed
    case writerInitializationFailed(Error)
    case writerConfigurationFailed(String)
    case writerFailed(String)
    case invalidParameters(String)
    case fileSystemError(String)

    public var errorDescription: String? {
        switch self {
        case .contextCreationFailed:
            return "Failed to create CGContext for synthetic asset."
        case .imageCreationFailed:
            return "Failed to create CGImage from context."
        case .destinationCreationFailed:
            return "Failed to create CGImageDestination for output URL."
        case .finalizationFailed:
            return "Failed to finalize CGImageDestination."
        case .writerInitializationFailed(let error):
            return "AVAssetWriter failed to initialize: \(error.localizedDescription)"
        case .writerConfigurationFailed(let reason):
            return "AVAssetWriter input configuration failed: \(reason)"
        case .writerFailed(let reason):
            return "AVAssetWriter failed during export: \(reason)"
        case .invalidParameters(let reason):
            return "Invalid parameters for asset generation: \(reason)"
        case .fileSystemError(let reason):
            return "File system operation failed: \(reason)"
        }
    }
}

// MARK: - SyntheticAssetGenerator

public enum SyntheticAssetGenerator {

    // MARK: - 1. JPEG Image Generation

    /// Synthesizes a valid JPEG image file with configurable dimensions, fill color, and optional EXIF/TIFF metadata.
    ///
    /// - Parameters:
    ///   - width: Image width in pixels.
    ///   - height: Image height in pixels.
    ///   - color: Background fill color.
    ///   - hasExif: If true, attaches standard EXIF and TIFF metadata tags.
    ///   - destinationURL: Optional custom file URL. If nil, creates a UUID-named file in the temporary directory.
    /// - Returns: File URL of the generated JPEG asset.
    @discardableResult
    public static func createJPEG(
        width: Int = 200,
        height: Int = 200,
        color: CGColor = CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1.0),
        hasExif: Bool = true,
        destinationURL: URL? = nil
    ) throws -> URL {
        let validWidth = max(1, width)
        let validHeight = max(1, height)

        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_\(UUID().uuidString)")
            .appendingPathExtension("jpg")

        try prepareDestination(at: targetURL)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        guard let context = CGContext(
            data: nil,
            width: validWidth,
            height: validHeight,
            bitsPerComponent: 8,
            bytesPerRow: validWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        // Base color fill
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: validWidth, height: validHeight))

        if validWidth > 4 && validHeight > 4 {
            // High-contrast diagonal lines and grid to produce realistic frequency content for lossy compression
            context.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
            context.setLineWidth(max(1.0, CGFloat(min(validWidth, validHeight)) * 0.05))
            context.strokeLineSegments(between: [
                CGPoint(x: 0, y: 0),
                CGPoint(x: validWidth, y: validHeight),
                CGPoint(x: 0, y: validHeight),
                CGPoint(x: validWidth, y: 0)
            ])
            // Subtle geometric texture for natural photo entropy
            let step = max(8, min(validWidth, validHeight) / 8)
            for x in stride(from: 0, to: validWidth, by: step) {
                context.setFillColor(CGColor(srgbRed: 0.8, green: 0.2, blue: 0.5, alpha: 0.4))
                context.fill(CGRect(x: x, y: 0, width: max(1, step / 2), height: validHeight))
            }
        }

        guard let image = context.makeImage() else {
            throw SyntheticAssetError.imageCreationFailed
        }

        guard let destination = CGImageDestinationCreateWithURL(
            targetURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw SyntheticAssetError.destinationCreationFailed
        }

        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95
        ]

        if hasExif {
            let exifDict: [CFString: Any] = [
                kCGImagePropertyExifColorSpace: 1,
                kCGImagePropertyExifPixelXDimension: validWidth,
                kCGImagePropertyExifPixelYDimension: validHeight,
                kCGImagePropertyExifDateTimeOriginal: "2026:01:01 12:00:00",
                kCGImagePropertyExifUserComment: "Synthetic MediaLite Asset"
            ]
            let tiffDict: [CFString: Any] = [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone 15 Pro",
                kCGImagePropertyTIFFSoftware: "MediaLite Synthetic Generator",
                kCGImagePropertyTIFFDateTime: "2026:01:01 12:00:00",
                kCGImagePropertyTIFFOrientation: 1
            ]
            properties[kCGImagePropertyExifDictionary] = exifDict
            properties[kCGImagePropertyTIFFDictionary] = tiffDict
        }

        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw SyntheticAssetError.finalizationFailed
        }

        return targetURL
    }

    // MARK: - 2. PNG Image Generation

    /// Synthesizes a valid PNG image file with optional alpha channel transparency.
    ///
    /// - Parameters:
    ///   - width: Image width in pixels.
    ///   - height: Image height in pixels.
    ///   - hasAlpha: If true, generates semi-transparent and transparent pixel regions.
    ///   - destinationURL: Optional custom file URL. If nil, creates a UUID-named file in the temporary directory.
    /// - Returns: File URL of the generated PNG asset.
    @discardableResult
    public static func createPNG(
        width: Int = 200,
        height: Int = 200,
        hasAlpha: Bool = true,
        destinationURL: URL? = nil
    ) throws -> URL {
        let validWidth = max(1, width)
        let validHeight = max(1, height)

        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_\(UUID().uuidString)")
            .appendingPathExtension("png")

        try prepareDestination(at: targetURL)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        let bitmapInfo = hasAlpha
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: validWidth,
            height: validHeight,
            bitsPerComponent: 8,
            bytesPerRow: validWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        if hasAlpha {
            // Clear entire background to complete transparency
            context.clear(CGRect(x: 0, y: 0, width: validWidth, height: validHeight))

            // Smooth diagonal multi-stop gradient with varying alpha transparency (photographic / modern UI style)
            if let gradient = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(srgbRed: 0.1, green: 0.4, blue: 0.9, alpha: 0.5),
                    CGColor(srgbRed: 0.8, green: 0.2, blue: 0.6, alpha: 0.75),
                    CGColor(srgbRed: 0.95, green: 0.85, blue: 0.1, alpha: 0.95)
                ] as CFArray,
                locations: [0.0, 0.5, 1.0]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: validWidth, y: validHeight),
                    options: []
                )
            }

            // Central circle element with alpha transparency
            let radius = CGFloat(min(validWidth, validHeight)) * 0.2
            context.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.9))
            context.fillEllipse(in: CGRect(
                x: CGFloat(validWidth) / 2.0 - radius,
                y: CGFloat(validHeight) / 2.0 - radius,
                width: radius * 2,
                height: radius * 2
            ))
        } else {
            // Opaque smooth diagonal gradient (emerald to amber to crimson)
            if let gradient = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(srgbRed: 0.15, green: 0.75, blue: 0.35, alpha: 1.0),
                    CGColor(srgbRed: 0.95, green: 0.75, blue: 0.15, alpha: 1.0),
                    CGColor(srgbRed: 0.85, green: 0.25, blue: 0.35, alpha: 1.0)
                ] as CFArray,
                locations: [0.0, 0.5, 1.0]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: validWidth, y: validHeight),
                    options: []
                )
            }

            // Contrasting central block
            context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1.0))
            context.fill(CGRect(
                x: validWidth / 4,
                y: validHeight / 4,
                width: validWidth / 2,
                height: validHeight / 2
            ))
        }

        guard let image = context.makeImage() else {
            throw SyntheticAssetError.imageCreationFailed
        }

        guard let destination = CGImageDestinationCreateWithURL(
            targetURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw SyntheticAssetError.destinationCreationFailed
        }

        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SyntheticAssetError.finalizationFailed
        }

        return targetURL
    }

    // MARK: - 3. HEIC Image Generation

    /// Synthesizes a valid HEIC image container with specific EXIF orientation and metadata.
    ///
    /// - Parameters:
    ///   - width: Image width in pixels.
    ///   - height: Image height in pixels.
    ///   - orientation: Image orientation flag (e.g. .up, .down, .left, .right).
    ///   - destinationURL: Optional custom file URL. If nil, creates a UUID-named file in the temporary directory.
    /// - Returns: File URL of the generated HEIC asset.
    @discardableResult
    public static func createHEIC(
        width: Int = 200,
        height: Int = 200,
        orientation: CGImagePropertyOrientation = .up,
        destinationURL: URL? = nil
    ) throws -> URL {
        let validWidth = max(1, width)
        let validHeight = max(1, height)

        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_\(UUID().uuidString)")
            .appendingPathExtension("heic")

        try prepareDestination(at: targetURL)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        guard let context = CGContext(
            data: nil,
            width: validWidth,
            height: validHeight,
            bitsPerComponent: 8,
            bytesPerRow: validWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw SyntheticAssetError.contextCreationFailed
        }

        // Smooth photographic gradient background
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 0.35, green: 0.15, blue: 0.65, alpha: 1.0),
                CGColor(srgbRed: 0.15, green: 0.45, blue: 0.75, alpha: 1.0),
                CGColor(srgbRed: 0.85, green: 0.35, blue: 0.25, alpha: 1.0)
            ] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: validWidth, y: validHeight),
                options: []
            )
        } else {
            context.setFillColor(CGColor(srgbRed: 0.4, green: 0.2, blue: 0.7, alpha: 1.0))
            context.fill(CGRect(x: 0, y: 0, width: validWidth, height: validHeight))
        }

        // Asymmetric gold indicator in the top-left quadrant to visually verify orientation changes
        context.setFillColor(CGColor(srgbRed: 1.0, green: 0.9, blue: 0.1, alpha: 1.0))
        context.fill(CGRect(
            x: 0,
            y: 0,
            width: max(1, validWidth / 3),
            height: max(1, validHeight / 3)
        ))

        guard let image = context.makeImage() else {
            throw SyntheticAssetError.imageCreationFailed
        }

        guard let destination = CGImageDestinationCreateWithURL(
            targetURL as CFURL,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            throw SyntheticAssetError.destinationCreationFailed
        }

        let exifDict: [CFString: Any] = [
            kCGImagePropertyExifPixelXDimension: validWidth,
            kCGImagePropertyExifPixelYDimension: validHeight,
            kCGImagePropertyExifDateTimeOriginal: "2026:01:01 12:00:00"
        ]

        let tiffDict: [CFString: Any] = [
            kCGImagePropertyTIFFOrientation: orientation.rawValue,
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: "iPhone 15 Pro",
            kCGImagePropertyTIFFSoftware: "MediaLite Synthetic Generator"
        ]

        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation.rawValue,
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyExifDictionary: exifDict,
            kCGImagePropertyTIFFDictionary: tiffDict
        ]

        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw SyntheticAssetError.finalizationFailed
        }

        return targetURL
    }

    // MARK: - 4. Synthetic Video Generation

    /// Synthesizes a valid MP4 or MOV video file using AVAssetWriter and CVPixelBufferAdaptor.
    ///
    /// Supports H.264, HEVC 10-bit HLG (HDR), stereo AAC audio, silent video, and custom transform matrices.
    ///
    /// - Parameters:
    ///   - durationSeconds: Total duration of the video.
    ///   - fps: Frames per second.
    ///   - resolution: Pixel dimensions (e.g. 1920x1080).
    ///   - hasAudio: If true, writes a synchronized 44.1kHz AAC stereo audio track. If false, creates a silent video.
    ///   - isHDR: If true, configures 10-bit HLG HEVC with ITU-R 2020 color primaries.
    ///   - transform: Affine transform applied to video track (e.g. 90-degree portrait rotation).
    ///   - destinationURL: Optional custom destination URL. If nil, creates a temporary file.
    /// - Returns: File URL of the generated video asset.
    @discardableResult
    public static func createVideo(
        durationSeconds: Double = 1.0,
        fps: Int32 = 30,
        resolution: CGSize = CGSize(width: 1920, height: 1080),
        hasAudio: Bool = true,
        isHDR: Bool = false,
        transform: CGAffineTransform = .identity,
        destinationURL: URL? = nil
    ) async throws -> URL {
        guard durationSeconds > 0, fps > 0, resolution.width > 0, resolution.height > 0 else {
            throw SyntheticAssetError.invalidParameters("Duration, fps, and resolution dimensions must be positive.")
        }

        let ext = destinationURL?.pathExtension.lowercased() ?? (isHDR ? "mov" : "mp4")
        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "mp4" : ext)

        try prepareDestination(at: targetURL)

        let fileType: AVFileType = (targetURL.pathExtension.lowercased() == "mov") ? .mov : .mp4

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: targetURL, fileType: fileType)
        } catch {
            throw SyntheticAssetError.writerInitializationFailed(error)
        }

        let videoWidth = Int(resolution.width)
        let videoHeight = Int(resolution.height)

        var compressionProps: [String: Any] = [:]
        if isHDR {
            #if canImport(VideoToolbox)
            compressionProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
            #endif
            // Realistic iPhone 10-bit HDR video bitrate (~12-16 Mbps for 1080p)
            compressionProps[AVVideoAverageBitRateKey] = max(16_000_000, videoWidth * videoHeight * 10)
        } else {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            compressionProps[AVVideoAverageBitRateKey] = max(1_000_000, videoWidth * videoHeight * 3)
        }

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: isHDR ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: videoWidth,
            AVVideoHeightKey: videoHeight,
            AVVideoCompressionPropertiesKey: compressionProps
        ]

        if isHDR {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform

        guard writer.canAdd(videoInput) else {
            throw SyntheticAssetError.writerConfigurationFailed("Cannot add video input to AVAssetWriter.")
        }
        writer.add(videoInput)

        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
            kCVPixelBufferWidthKey as String: videoWidth,
            kCVPixelBufferHeightKey as String: videoHeight,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        var audioInput: AVAssetWriterInput?
        let sampleRate: Double = 44100.0
        let samplesPerBuffer: CMItemCount = 1024
        let totalAudioSamples = hasAudio ? Int(durationSeconds * sampleRate) : 0
        var audioSamplesWritten = 0

        if hasAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: sampleRate,
                AVEncoderBitRateKey: 128000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = false
            if writer.canAdd(aInput) {
                writer.add(aInput)
                audioInput = aInput
            }
        }

        guard writer.startWriting() else {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        // 1. Write Video Frames & Audio Buffers concurrently in an interleaved, timestamp-aligned feed loop
        let totalFrames = max(1, Int(ceil(durationSeconds * Double(fps))))
        var videoFramesWritten = 0
        var lastProgressDate = Date()
        var videoFinished = false
        var audioFinished = (audioInput == nil)
        let interleaveToleranceSeconds = 0.10

        while !videoFinished || !audioFinished {
            var wroteData = false

            let currentVideoTime = videoFinished ? Double.infinity : Double(videoFramesWritten) / Double(fps)
            let currentAudioTime = audioFinished ? Double.infinity : Double(audioSamplesWritten) / sampleRate

            // A. Video Feed: feed next frame if video is ready and not running excessively ahead of audio
            if !videoFinished {
                if videoFramesWritten < totalFrames {
                    let canWriteVideo = audioFinished || (currentVideoTime <= currentAudioTime + interleaveToleranceSeconds)
                    if canWriteVideo && videoInput.isReadyForMoreMediaData {
                        let pts = CMTime(value: CMTimeValue(videoFramesWritten), timescale: fps)
                        if let pixelBuffer = makePixelBuffer(
                            width: videoWidth,
                            height: videoHeight,
                            frameIndex: videoFramesWritten,
                            totalFrames: totalFrames,
                            isHDR: isHDR
                        ) {
                            let appended = adaptor.append(pixelBuffer, withPresentationTime: pts)
                            if !appended && writer.status == .failed {
                                throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "adaptor.append failed")
                            }
                        }
                        videoFramesWritten += 1
                        wroteData = true
                    }
                } else {
                    videoInput.markAsFinished()
                    videoFinished = true
                    wroteData = true
                }
            }

            // B. Audio Feed: feed next buffer if audio is ready and not running excessively ahead of video
            if !audioFinished, let aInput = audioInput {
                if audioSamplesWritten < totalAudioSamples {
                    let canWriteAudio = videoFinished || (currentAudioTime <= currentVideoTime + interleaveToleranceSeconds)
                    if canWriteAudio && aInput.isReadyForMoreMediaData {
                        let framesToGenerate = min(samplesPerBuffer, CMItemCount(totalAudioSamples - audioSamplesWritten))
                        let pts = CMTime(value: CMTimeValue(audioSamplesWritten), timescale: CMTimeScale(sampleRate))
                        if let sampleBuffer = makeAudioSampleBuffer(
                            sampleRate: sampleRate,
                            channels: 2,
                            frames: framesToGenerate,
                            presentationTimeStamp: pts
                        ) {
                            let appended = aInput.append(sampleBuffer)
                            if !appended && writer.status == .failed {
                                throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "audioInput.append failed")
                            }
                        }
                        audioSamplesWritten += Int(framesToGenerate)
                        wroteData = true
                    }
                } else {
                    aInput.markAsFinished()
                    audioFinished = true
                    wroteData = true
                }
            }

            if writer.status == .failed || writer.status == .cancelled {
                throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "Writer failed")
            }

            if wroteData {
                lastProgressDate = Date()
            } else if !videoFinished || !audioFinished {
                if Date().timeIntervalSince(lastProgressDate) > 30.0 {
                    throw SyntheticAssetError.writerFailed("Timed out waiting for video/audio input readiness")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }

        if !videoFinished {
            videoInput.markAsFinished()
        }
        if !audioFinished {
            audioInput?.markAsFinished()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        if writer.status == .failed {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
        }

        return targetURL
    }

    /// Convenience overload accepting `duration` instead of `durationSeconds` to match test specifications.
    @discardableResult
    public static func createVideo(
        duration: Double,
        fps: Int32 = 30,
        resolution: CGSize = CGSize(width: 1920, height: 1080),
        hasAudio: Bool = true,
        isHDR: Bool = false,
        transform: CGAffineTransform = .identity,
        destinationURL: URL? = nil
    ) async throws -> URL {
        try await createVideo(
            durationSeconds: duration,
            fps: fps,
            resolution: resolution,
            hasAudio: hasAudio,
            isHDR: isHDR,
            transform: transform,
            destinationURL: destinationURL
        )
    }

    // MARK: - Audio-Only and Zero-Duration Assets

    /// Synthesizes a valid audio-only media asset (M4A container with AAC audio track, zero video tracks).
    @discardableResult
    public static func createAudioOnlyVideo(
        durationSeconds: Double = 0.5,
        destinationURL: URL? = nil
    ) async throws -> URL {
        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_audio_\(UUID().uuidString)")
            .appendingPathExtension("m4a")

        try prepareDestination(at: targetURL)

        let writer = try AVAssetWriter(outputURL: targetURL, fileType: .m4a)
        let sampleRate: Double = 44100.0
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: 128000
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw SyntheticAssetError.writerConfigurationFailed("Cannot add audio input")
        }
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let samplesPerBuffer: CMItemCount = 1024
        let totalSamples = max(samplesPerBuffer, Int(durationSeconds * sampleRate))
        var samplesWritten = 0

        while samplesWritten < totalSamples {
            while !audioInput.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            let frames = min(samplesPerBuffer, CMItemCount(totalSamples - samplesWritten))
            let pts = CMTime(value: CMTimeValue(samplesWritten), timescale: CMTimeScale(sampleRate))
            if let sampleBuffer = makeAudioSampleBuffer(
                sampleRate: sampleRate,
                channels: 2,
                frames: frames,
                presentationTimeStamp: pts
            ) {
                audioInput.append(sampleBuffer)
            }
            samplesWritten += Int(frames)
        }
        audioInput.markAsFinished()

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting { c.resume() }
        }

        guard writer.status != .failed else {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
        }

        return targetURL
    }

    /// Synthesizes a valid MP4 video container with a video track but zero duration (0.0 seconds).
    @discardableResult
    public static func createZeroDurationVideo(
        destinationURL: URL? = nil
    ) async throws -> URL {
        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_zeroduration_\(UUID().uuidString)")
            .appendingPathExtension("mp4")

        try prepareDestination(at: targetURL)

        let writer = try AVAssetWriter(outputURL: targetURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 240
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw SyntheticAssetError.writerConfigurationFailed("Cannot add video input")
        }
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 240,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
        )

        guard writer.startWriting() else {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        while !videoInput.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        if let pixelBuffer = makePixelBuffer(
            width: 320,
            height: 240,
            frameIndex: 0,
            totalFrames: 1,
            isHDR: false
        ) {
            adaptor.append(pixelBuffer, withPresentationTime: .zero)
        }

        // End session at .zero so effective movie duration is zero
        writer.endSession(atSourceTime: .zero)
        videoInput.markAsFinished()

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting { c.resume() }
        }

        guard writer.status != .failed else {
            throw SyntheticAssetError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
        }

        return targetURL
    }

    // MARK: - 5. Zero-Byte File Generation

    /// Creates an empty (0 bytes) file with the given extension for boundary and error-handling tests.
    ///
    /// - Parameters:
    ///   - fileExtension: Extension such as "jpg", "mp4", etc.
    ///   - destinationURL: Optional custom destination URL.
    /// - Returns: File URL of the generated zero-byte file.
    @discardableResult
    public static func createZeroByteFile(
        fileExtension: String,
        destinationURL: URL? = nil
    ) throws -> URL {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_zerobyte_\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "dat" : ext)

        try prepareDestination(at: targetURL)
        try Data().write(to: targetURL, options: .atomic)
        return targetURL
    }

    /// Convenience overload accepting `extension` parameter name.
    @discardableResult
    public static func createZeroByteFile(
        `extension`: String,
        destinationURL: URL? = nil
    ) throws -> URL {
        try createZeroByteFile(fileExtension: `extension`, destinationURL: destinationURL)
    }

    // MARK: - 6. Corrupted File Generation

    /// Creates a corrupt media file containing invalid headers and junk bytes to test error handling.
    ///
    /// - Parameters:
    ///   - fileExtension: Target format extension ("jpg", "png", "heic", "mp4", "mov").
    ///   - destinationURL: Optional custom destination URL.
    /// - Returns: File URL of the generated corrupted file.
    @discardableResult
    public static func createCorruptedFile(
        fileExtension: String,
        destinationURL: URL? = nil
    ) throws -> URL {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let targetURL = destinationURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic_corrupt_\(UUID().uuidString)")
            .appendingPathExtension(ext.isEmpty ? "dat" : ext)

        try prepareDestination(at: targetURL)

        var corruptBytes: [UInt8] = []
        switch ext.lowercased() {
        case "jpg", "jpeg":
            // Valid SOI (0xFF, 0xD8) immediately followed by invalid marker and broken segment
            corruptBytes = [0xFF, 0xD8, 0xFF, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x00]
        case "png":
            // Standard PNG signature followed by truncated and corrupted IHDR chunk
            corruptBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0xDE, 0xAD]
        case "heic":
            // HEIC ftyp header followed by garbage bytes
            corruptBytes = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63, 0xFF, 0xFF, 0xFF, 0xFF]
        case "mp4", "mov":
            // MP4/QuickTime ftyp box with broken size and unparsable atoms
            corruptBytes = [0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, 0xDE, 0xAD, 0xBE, 0xEF]
        default:
            corruptBytes = [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03]
        }

        // Append pseudorandom junk bytes
        for index in 0..<128 {
            corruptBytes.append(UInt8((index * 37 + 101) % 256))
        }

        let corruptData = Data(corruptBytes)
        try corruptData.write(to: targetURL, options: .atomic)
        return targetURL
    }

    /// Convenience overload accepting `extension` parameter name.
    @discardableResult
    public static func createCorruptedFile(
        `extension`: String,
        destinationURL: URL? = nil
    ) throws -> URL {
        try createCorruptedFile(fileExtension: `extension`, destinationURL: destinationURL)
    }

    // MARK: - 7. Resource Cleanup Helpers

    /// Deletes the files at the specified URLs, ignoring non-existent paths.
    public static func cleanup(urls: [URL]) {
        let fileManager = FileManager.default
        for url in urls {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Deletes a single file at the specified URL.
    public static func cleanup(url: URL) {
        cleanup(urls: [url])
    }

    // MARK: - Private Helpers

    private static func prepareDestination(at url: URL) throws {
        let parentDir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDir.path) {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func makePixelBuffer(
        width: Int,
        height: Int,
        frameIndex: Int,
        totalFrames: Int,
        isHDR: Bool
    ) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let options: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32ARGB,
            options as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        if isHDR {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        let colorSpace: CGColorSpace
        if isHDR, let itur2020 = CGColorSpace(name: CGColorSpace.itur_2020) {
            colorSpace = itur2020
        } else {
            colorSpace = CGColorSpaceCreateDeviceRGB()
        }

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else {
            return nil
        }

        // Color dynamic background (with gradient for HDR to model natural scene entropy)
        let progress = totalFrames > 1 ? CGFloat(frameIndex) / CGFloat(totalFrames - 1) : 0.0
        let r = 0.2 + 0.6 * progress
        let g = 0.4 + 0.3 * (1.0 - progress)
        let b = 0.7

        if isHDR, let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0),
                CGColor(srgbRed: 0.95, green: 0.65, blue: 0.35, alpha: 1.0),
                CGColor(srgbRed: 0.2, green: 0.5, blue: 0.85, alpha: 1.0)
            ] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: height),
                options: []
            )

            let panOffset = CGFloat(width) * 0.15 * progress

            // High-dynamic-range sun glow simulating authentic 10-bit HDR highlights
            let sunCenter = CGPoint(
                x: CGFloat(width) * 0.75 - panOffset,
                y: CGFloat(height) * 0.3
            )
            let sunRadius = max(20.0, CGFloat(min(width, height)) * 0.15)
            if let sunGradient = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(srgbRed: 1.0, green: 0.98, blue: 0.9, alpha: 0.95),
                    CGColor(srgbRed: 1.0, green: 0.8, blue: 0.3, alpha: 0.5),
                    CGColor(srgbRed: 1.0, green: 0.5, blue: 0.1, alpha: 0.0)
                ] as CFArray,
                locations: [0.0, 0.4, 1.0]
            ) {
                context.drawRadialGradient(
                    sunGradient,
                    startCenter: sunCenter,
                    startRadius: 0,
                    endCenter: sunCenter,
                    endRadius: sunRadius,
                    options: []
                )
            }

            // Realistic HDR natural landscape: distant mountains
            let mountainHorizonY = CGFloat(height) * 0.45
            context.setFillColor(CGColor(srgbRed: 0.22, green: 0.38, blue: 0.48, alpha: 1.0))
            let mountainPath = CGMutablePath()
            mountainPath.move(to: CGPoint(x: 0, y: CGFloat(height)))
            mountainPath.addLine(to: CGPoint(x: 0, y: mountainHorizonY + CGFloat(height) * 0.1))
            mountainPath.addLine(to: CGPoint(x: CGFloat(width) * 0.25 - panOffset * 0.5, y: mountainHorizonY - CGFloat(height) * 0.18))
            mountainPath.addLine(to: CGPoint(x: CGFloat(width) * 0.65 - panOffset * 0.5, y: mountainHorizonY - CGFloat(height) * 0.10))
            mountainPath.addLine(to: CGPoint(x: CGFloat(width), y: mountainHorizonY + CGFloat(height) * 0.05))
            mountainPath.addLine(to: CGPoint(x: CGFloat(width), y: CGFloat(height)))
            mountainPath.closeSubpath()
            context.addPath(mountainPath)
            context.fillPath()

            // Mountain ridge lines (spatial details on mountains)
            let ridgeStep: CGFloat = 20.0
            let startRidgeX = -(panOffset * 0.5).truncatingRemainder(dividingBy: ridgeStep)
            for rx in stride(from: startRidgeX, to: CGFloat(width) + ridgeStep, by: ridgeStep) {
                let wx = rx + panOffset * 0.5
                let rh = 40.0 + 20.0 * sin(Double(wx) * 0.04)
                context.setStrokeColor(CGColor(srgbRed: 0.18, green: 0.32, blue: 0.42, alpha: 0.6))
                context.setLineWidth(2.0)
                context.strokeLineSegments(between: [
                    CGPoint(x: rx, y: mountainHorizonY + CGFloat(height) * 0.08),
                    CGPoint(x: rx, y: mountainHorizonY - CGFloat(rh) * CGFloat(height) / 300.0)
                ])
            }

            // Midground rolling hills and forest base
            let midHorizonY = CGFloat(height) * 0.58
            context.setFillColor(CGColor(srgbRed: 0.14, green: 0.30, blue: 0.18, alpha: 1.0))
            let midPath = CGMutablePath()
            midPath.move(to: CGPoint(x: 0, y: CGFloat(height)))
            midPath.addLine(to: CGPoint(x: 0, y: midHorizonY))
            midPath.addLine(to: CGPoint(x: CGFloat(width) * 0.4 - panOffset * 0.75, y: midHorizonY - CGFloat(height) * 0.08))
            midPath.addLine(to: CGPoint(x: CGFloat(width), y: midHorizonY + CGFloat(height) * 0.02))
            midPath.addLine(to: CGPoint(x: CGFloat(width), y: CGFloat(height)))
            midPath.closeSubpath()
            context.addPath(midPath)
            context.fillPath()

            // Dense midground forest canopy texture
            let midTreeStep: CGFloat = 10.0
            let startMidX = -(panOffset * 0.75).truncatingRemainder(dividingBy: midTreeStep)
            for x in stride(from: startMidX, to: CGFloat(width) + midTreeStep, by: midTreeStep) {
                let wx = x + panOffset * 0.75
                let th = 30.0 + 15.0 * sin(Double(wx) * 0.06)
                context.setFillColor(CGColor(srgbRed: 0.10, green: 0.25, blue: 0.14, alpha: 0.85))
                context.fill(CGRect(
                    x: x,
                    y: midHorizonY - CGFloat(th) * CGFloat(height) / 300.0,
                    width: max(2.0, midTreeStep * 0.7),
                    height: CGFloat(th) * CGFloat(height) / 300.0
                ))
            }

            // Foreground hills and landscape terrain
            let fgHorizonY = CGFloat(height) * 0.70
            context.setFillColor(CGColor(srgbRed: 0.10, green: 0.22, blue: 0.12, alpha: 1.0))
            let fgPath = CGMutablePath()
            fgPath.move(to: CGPoint(x: 0, y: CGFloat(height)))
            fgPath.addLine(to: CGPoint(x: 0, y: fgHorizonY))
            fgPath.addLine(to: CGPoint(x: CGFloat(width) * 0.5 - panOffset, y: fgHorizonY - CGFloat(height) * 0.06))
            fgPath.addLine(to: CGPoint(x: CGFloat(width), y: fgHorizonY + CGFloat(height) * 0.02))
            fgPath.addLine(to: CGPoint(x: CGFloat(width), y: CGFloat(height)))
            fgPath.closeSubpath()
            context.addPath(fgPath)
            context.fillPath()

            // Dense foreground trees and field textures across entire lower terrain
            let fgTreeStep: CGFloat = 8.0
            let startFgX = -panOffset.truncatingRemainder(dividingBy: fgTreeStep)
            for x in stride(from: startFgX, to: CGFloat(width) + fgTreeStep, by: fgTreeStep) {
                let wx = x + panOffset
                let th = 40.0 + 20.0 * sin(Double(wx) * 0.05)
                context.setFillColor(CGColor(srgbRed: 0.06, green: 0.18, blue: 0.08, alpha: 0.95))
                context.fill(CGRect(
                    x: x,
                    y: CGFloat(height) - CGFloat(th) * CGFloat(height) / 180.0,
                    width: max(2.0, fgTreeStep * 0.7),
                    height: CGFloat(th) * CGFloat(height) / 180.0
                ))
            }

            // Terraced field contour lines covering foreground terrain
            let contourStep: CGFloat = 12.0
            for y in stride(from: fgHorizonY, to: CGFloat(height), by: contourStep) {
                let alpha = 0.25 + 0.10 * sin(Double(y) * 0.08)
                context.setStrokeColor(CGColor(srgbRed: 0.16, green: 0.32, blue: 0.18, alpha: alpha))
                context.setLineWidth(2.0)
                context.strokeLineSegments(between: [
                    CGPoint(x: 0, y: y),
                    CGPoint(x: CGFloat(width), y: y)
                ])
            }

            // Cloud layers in sky with authentic soft gradients, translating smoothly
            for c in 0..<4 {
                let cloudX = CGFloat(width) * (0.15 + CGFloat(c) * 0.28) - panOffset * 0.3
                let cloudY = CGFloat(height) * (0.12 + CGFloat(c) * 0.07)
                let cloudW = CGFloat(width) * 0.22
                let cloudH = CGFloat(height) * 0.06
                context.setFillColor(CGColor(srgbRed: 1.0, green: 0.95, blue: 0.9, alpha: 0.45))
                context.fillEllipse(in: CGRect(x: cloudX - cloudW / 2, y: cloudY - cloudH / 2, width: cloudW, height: cloudH))
            }
        } else {
            context.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        // Moving ball to guarantee motion vectors for video encoders
        let radius = max(10.0, CGFloat(min(width, height)) * 0.1)
        let centerX = radius + (CGFloat(width) - 2 * radius) * progress
        let centerY = CGFloat(height) / 2.0 + sin(Double(progress) * .pi * 2.0) * (CGFloat(height) * 0.2)

        context.setFillColor(CGColor(srgbRed: 1.0, green: 0.9, blue: 0.2, alpha: 1.0))
        context.fillEllipse(in: CGRect(
            x: centerX - radius,
            y: centerY - radius,
            width: radius * 2,
            height: radius * 2
        ))

        return buffer
    }

    private static func makeAudioSampleBuffer(
        sampleRate: Float64,
        channels: UInt32,
        frames: CMItemCount,
        presentationTimeStamp: CMTime
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let formatStatus = withUnsafePointer(to: asbd) { ptr in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: ptr,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        }
        guard formatStatus == noErr, let format = formatDesc else { return nil }

        let bufferSize = Int(frames) * Int(asbd.mBytesPerFrame)
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bufferSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bufferSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let buffer = blockBuffer else { return nil }

        // Generate a 440Hz sine wave tone
        let sampleCount = Int(frames) * Int(channels)
        var samples = [Int16](repeating: 0, count: sampleCount)
        let toneFrequency: Double = 440.0
        let twoPi = 2.0 * Double.pi

        for frame in 0..<Int(frames) {
            let t = Double(frame) / sampleRate
            let wave = sin(twoPi * toneFrequency * t)
            let sampleVal = Int16(clamping: Int(wave * 16384.0))
            for ch in 0..<Int(channels) {
                samples[frame * Int(channels) + ch] = sampleVal
            }
        }

        let replaceStatus = samples.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: buffer,
                offsetIntoDestination: 0,
                dataLength: bufferSize
            )
        }
        guard replaceStatus == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: frames,
            presentationTimeStamp: presentationTimeStamp,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )

        return (sampleStatus == noErr) ? sampleBuffer : nil
    }
}
