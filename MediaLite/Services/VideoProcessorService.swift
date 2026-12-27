//
//  VideoProcessorService.swift
//  MediaLite
//
//  Production-grade AVFoundation video processing and transcoding engine.
//  Implements VideoProcessorProtocol with support for:
//  - Mode 1: Reduce Size (bitrate compression preserving source codec & container)
//  - Mode 2: Universal Compatibility (transcode to H.264/AAC/MP4)
//  - Mode 3: Compress & Convert (H.264/AAC/MP4 with dimension & bitrate downscaling)
//  - HDR detection & Rec. 709 SDR tone mapping via AVVideoComposition
//  - Aspect ratio and orientation transform preservation via preferredTransform
//  - Silent video protection (safe handling of videos without audio tracks)
//  - Live progress reporting via AsyncStream
//  - Cooperative cancellation and temp file cleanup
//  - Video inspection metadata helper
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

// MARK: - VideoProcessingError

/// Strongly typed error representation for video processing failures.
public enum VideoProcessingError: LocalizedError, Sendable, Equatable {
    case fileNotFound(URL)
    case zeroByteFile(URL)
    case unreadableAsset(String)
    case zeroDuration(URL)
    case trackNotFound(String)
    case noVideoTrack(URL)
    case corruptVideo(String)
    case destinationCreationFailed(URL)
    case compositionFailed(String)
    case exportFailed(String)
    case transcodeFailed(String)
    case exportCancelled
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "Source video file not found at '\(url.path)'."
        case .zeroByteFile(let url):
            return "Source video file at '\(url.path)' is empty (0 bytes)."
        case .unreadableAsset(let reason):
            return "Video asset is unreadable: \(reason)."
        case .zeroDuration(let url):
            return "Video asset at '\(url.path)' has zero or invalid duration."
        case .trackNotFound(let reason):
            return "Required media track not found: \(reason)."
        case .noVideoTrack(let url):
            return "No video track found in asset at '\(url.path)'."
        case .corruptVideo(let reason):
            return "Corrupted or unreadable video file: \(reason)."
        case .destinationCreationFailed(let url):
            return "Failed to initialize destination video writer at '\(url.path)'."
        case .compositionFailed(let reason):
            return "Failed to build video composition: \(reason)."
        case .exportFailed(let reason):
            return "Video export failed: \(reason)."
        case .transcodeFailed(let reason):
            return "Video transcoding failed: \(reason)."
        case .exportCancelled, .cancelled:
            return "Video processing operation was cancelled."
        }
    }
}

// MARK: - VideoMetadata

/// Inspected metadata of a video asset.
public struct VideoMetadata: Sendable, Equatable {
    public let duration: Double
    public let naturalSize: CGSize
    public let preferredTransform: CGAffineTransform

    public var displaySize: CGSize {
        CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).standardized.size
    }

    static func normalized(_ transform: CGAffineTransform, for size: CGSize) -> CGAffineTransform {
        var result = transform
        result.tx = 0
        result.ty = 0
        let bounds = CGRect(origin: .zero, size: size).applying(result)
        result.tx = -bounds.minX
        result.ty = -bounds.minY
        return result
    }
    public let isHDR: Bool
    public let hasAudio: Bool
    public let codec: String

    public init(
        duration: Double,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        isHDR: Bool,
        hasAudio: Bool,
        codec: String
    ) {
        self.duration = duration
        self.naturalSize = naturalSize
        self.preferredTransform = preferredTransform
        self.isHDR = isHDR
        self.hasAudio = hasAudio
        self.codec = codec
    }
}

// MARK: - VideoProcessorService

/// Production implementation of VideoProcessorProtocol using AVFoundation reader/writer pipelines.
public final class VideoProcessorService: VideoProcessorProtocol, @unchecked Sendable {

    private let settings: EncodingSettings

    public init(settings: EncodingSettings = EncodingSettings()) {
        self.settings = settings
    }

    public func configured(with settings: EncodingSettings) -> any VideoProcessorProtocol {
        VideoProcessorService(settings: settings)
    }

    // MARK: - VideoProcessorProtocol

    public func processVideo(
        at sourceURL: URL,
        mode: VideoProcessingMode,
        strength: CompressionStrength,
        destinationURL: URL
    ) -> (stream: AsyncStream<VideoProcessingProgress>, task: Task<VideoProcessingResult, Error>) {

        var continuation: AsyncStream<VideoProcessingProgress>.Continuation?
        let stream = AsyncStream<VideoProcessingProgress> { cont in
            continuation = cont
        }

        let task = Task<VideoProcessingResult, Error> {
            do {
                let result = try await self.executeProcessing(
                    sourceURL: sourceURL,
                    mode: mode,
                    strength: strength,
                    destinationURL: destinationURL,
                    continuation: continuation
                )
                continuation?.finish()
                return result
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: destinationURL)
                continuation?.finish()
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                continuation?.finish()
                throw error
            }
        }

        return (stream: stream, task: task)
    }

    // MARK: - Video Inspection

    /// Inspects the video at `sourceURL` and returns comprehensive metadata.
    public func inspectVideo(at sourceURL: URL) async throws -> VideoMetadata {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VideoProcessingError.fileNotFound(sourceURL)
        }
        let sourceAttrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let originalByteSize = (sourceAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard originalByteSize > 0 else {
            throw VideoProcessingError.zeroByteFile(sourceURL)
        }

        // Matroska/WebM containers are not readable by AVFoundation.
        if FFmpegVideoTranscoder.requiresFFmpeg(sourceURL) {
            return try FFmpegVideoTranscoder.inspect(at: sourceURL)
        }

        let asset = AVURLAsset(url: sourceURL)

        // 1. Check video tracks first: audio-only containers fail fast with .noVideoTrack
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw VideoProcessingError.noVideoTrack(sourceURL)
        }

        // 2. Check duration on video assets: zero duration videos fail with .zeroDuration
        let durationTime = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(durationTime)
        guard durationSeconds > 0, durationSeconds.isFinite else {
            throw VideoProcessingError.zeroDuration(sourceURL)
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        guard naturalSize.width.isFinite, naturalSize.height.isFinite,
              naturalSize.width >= 2, naturalSize.height >= 2 else {
            throw VideoProcessingError.corruptVideo("Invalid video dimensions")
        }
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let isHDR = await Self.isHDRVideo(track: videoTrack)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let hasAudio = !audioTracks.isEmpty

        var codecName = "H.264"
        if let formatDescriptions = try? await videoTrack.load(.formatDescriptions) {
            for desc in formatDescriptions {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                if subType == kCMVideoCodecType_HEVC {
                    codecName = "HEVC"
                    break
                } else if subType == kCMVideoCodecType_H264 {
                    codecName = "H.264"
                    break
                }
            }
        }

        return VideoMetadata(
            duration: durationSeconds,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            isHDR: isHDR,
            hasAudio: hasAudio,
            codec: codecName
        )
    }

    // MARK: - HDR Detection

    /// Detects whether an AVAssetTrack contains High Dynamic Range (HDR) content.
    /// Checks track.hasMediaCharacteristic(.containsHDRVideo) first, then falls back
    /// to inspecting CMFormatDescription extensions for HDR color primaries and transfer functions.
    public static func isHDRVideo(track: AVAssetTrack) async -> Bool {
        // 1. Primary check: AVMediaCharacteristic.containsHDRVideo
        if track.hasMediaCharacteristic(.containsHDRVideo) {
            return true
        }

        // 2. Fallback check: CMFormatDescription extensions
        guard let descriptions = try? await track.load(.formatDescriptions) else {
            return false
        }

        for desc in descriptions {
            guard let extensions = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any] else {
                continue
            }

            // Transfer functions indicating HDR (HLG or PQ / SMPTE ST 2084)
            if let transfer = extensions[kCVImageBufferTransferFunctionKey] as? String {
                if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ||
                   transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ||
                   transfer.contains("2100") ||
                   transfer.contains("2084") ||
                   transfer.contains("HLG") ||
                   transfer.contains("PQ") {
                    return true
                }
            }

            // Color primaries indicating wide gamut / HDR (ITU-R 2020 / 2100)
            if let primaries = extensions[kCVImageBufferColorPrimariesKey] as? String {
                if primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) ||
                   primaries.contains("2020") {
                    return true
                }
            }
        }

        return false
    }

    // MARK: - SDR Tone Mapping Composition

    /// Builds an AVMutableVideoComposition configured with ITU-R 709 SDR tone mapping parameters.
    public static func buildSDRVideoComposition(
        for asset: AVAsset,
        track: AVAssetTrack,
        renderSize: CGSize? = nil
    ) async throws -> AVMutableVideoComposition {
        let composition = AVMutableVideoComposition()
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let naturalSize = (try? await track.load(.naturalSize)) ?? CGSize(width: 1920, height: 1080)
        composition.renderSize = renderSize ?? naturalSize

        let nominalFrameRate = (try? await track.load(.nominalFrameRate)) ?? 30.0
        let rate = nominalFrameRate.isFinite && nominalFrameRate > 0 ? Double(nominalFrameRate) : 30
        composition.frameDuration = CMTime(seconds: 1 / rate, preferredTimescale: 600_000)

        let durationTime = (try? await asset.load(.duration)) ?? CMTime(value: 1, timescale: 1)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: durationTime)

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        // Scale appropriately if renderSize differs from naturalSize while preserving upright orientation
        let sx = naturalSize.width > 0 ? composition.renderSize.width / naturalSize.width : 1.0
        let sy = naturalSize.height > 0 ? composition.renderSize.height / naturalSize.height : 1.0
        layerInstruction.setTransform(CGAffineTransform(scaleX: sx, y: sy), at: .zero)
        instruction.layerInstructions = [layerInstruction]
        composition.instructions = [instruction]

        return composition
    }

    // MARK: - Private Pipeline Execution

    private func executeProcessing(
        sourceURL: URL,
        mode: VideoProcessingMode,
        strength: CompressionStrength,
        destinationURL: URL,
        continuation: AsyncStream<VideoProcessingProgress>.Continuation?
    ) async throws -> VideoProcessingResult {

        // 1. Validate file existence
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VideoProcessingError.fileNotFound(sourceURL)
        }

        // 2. Validate non-zero file size
        let sourceAttrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let originalByteSize = (sourceAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard originalByteSize > 0 else {
            throw VideoProcessingError.zeroByteFile(sourceURL)
        }

        try Task.checkCancellation()
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.05, description: "Inspecting video tracks"))

        if FFmpegVideoTranscoder.requiresFFmpeg(sourceURL) {
            return try await FFmpegVideoTranscoder.transcode(
                sourceURL: sourceURL, mode: mode, strength: strength,
                settings: settings, destinationURL: destinationURL,
                originalByteSize: originalByteSize, continuation: continuation)
        }

        // 3. Load asset and tracks
        let asset = AVURLAsset(url: sourceURL)

        // Check video tracks first: audio-only containers fail fast with .noVideoTrack
        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw VideoProcessingError.corruptVideo(error.localizedDescription)
        }
        guard let videoTrack = videoTracks.first else {
            throw VideoProcessingError.noVideoTrack(sourceURL)
        }

        // Check duration on video assets: zero duration videos fail with .zeroDuration
        let durationTime: CMTime
        do {
            durationTime = try await asset.load(.duration)
        } catch {
            throw VideoProcessingError.corruptVideo(error.localizedDescription)
        }
        let durationSeconds = CMTimeGetSeconds(durationTime)
        guard durationSeconds > 0, durationSeconds.isFinite else {
            throw VideoProcessingError.zeroDuration(sourceURL)
        }

        let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
        guard naturalSize.width > 0 && naturalSize.height > 0 else {
            throw VideoProcessingError.corruptVideo("Invalid video dimensions")
        }

        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let isHDR = await Self.isHDRVideo(track: videoTrack)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let hasAudio = !audioTracks.isEmpty

        try Task.checkCancellation()
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.15, description: "Configuring transcode pipeline"))

        // 4. Prepare destination directory & purge prior destination
        let destinationFolder = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: destinationFolder.path) {
            do {
                try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            } catch {
                throw VideoProcessingError.destinationCreationFailed(destinationURL)
            }
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        // 5. Determine target file type
        let destExt = destinationURL.pathExtension.lowercased()
        let outputFileType: AVFileType
        switch destExt {
        case "mov":
            outputFileType = .mov
        case "m4v":
            outputFileType = .m4v
        default:
            outputFileType = .mp4
        }

        // Determine source video codec
        var sourceCodec: AVVideoCodecType = .h264
        if let descriptions = try? await videoTrack.load(.formatDescriptions) {
            for desc in descriptions {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                if subType == kCMVideoCodecType_HEVC {
                    sourceCodec = .hevc
                    break
                } else if subType == kCMVideoCodecType_H264 {
                    sourceCodec = .h264
                    break
                }
            }
        }

        let targetCodec: AVVideoCodecType
        let preserveHDR = isHDR && !settings.toneMapHDR
        if mode != .reduceSize || settings.codec == .h264 {
            targetCodec = .h264
        } else if preserveHDR || settings.codec == .hevc {
            targetCodec = .hevc
        } else {
            targetCodec = sourceCodec
        }

        guard naturalSize.width >= 2, naturalSize.height >= 2 else {
            throw VideoProcessingError.corruptVideo("Invalid frame dimensions")
        }
        let outputSize = settings.resolution.size(for: naturalSize, video: true)
        let targetWidth = Int(outputSize.width)
        let targetHeight = Int(outputSize.height)

        let nominal = Double((try? await videoTrack.load(.nominalFrameRate)) ?? 0)
        let sourceFPS = nominal.isFinite && nominal > 0 ? min(nominal, 1000) : 30
        let fps = settings.fpsLimit > 0 ? min(sourceFPS, Double(settings.fpsLimit)) : sourceFPS
        let compatibility = mode == .improveCompatibility
        var rateSettings = settings
        if compatibility { rateSettings.targetBytes = nil }
        let audioRate = try rateSettings.audioBudget(seconds: durationSeconds, hasAudio: hasAudio,
                                                 preferred: compatibility ? 192_000 : strength.audioRate)
        let estimate = Double((try? await videoTrack.load(.estimatedDataRate)) ?? 0)
        let sourceRate = estimate.isFinite && estimate > 0 ? estimate : Double(originalByteSize) * 8 / durationSeconds
        let budget = rateSettings.videoBudget(seconds: durationSeconds, audio: audioRate)
        let desired = budget ?? strength.videoRate(size: outputSize, fps: fps, hevc: targetCodec == .hevc)
        let targetBitrate: Int
        if compatibility {
            // H.264 needs extra headroom when transcoding an efficient HEVC source.
            let rate = sourceRate * (sourceCodec == .hevc ? 1.6 : 1)
            targetBitrate = Int(min(1_000_000_000, max(16_000, rate)))
        } else {
            targetBitrate = max(1, Int(min(sourceRate, Double(desired))))
        }

        var color: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        if preserveHDR {
            let descriptions = try await videoTrack.load(.formatDescriptions)
            guard targetCodec == .hevc, outputSize == naturalSize,
                  let description = descriptions.first,
                  let extensions = CMFormatDescriptionGetExtensions(description) as? [CFString: Any],
                  let transfer = extensions[kCVImageBufferTransferFunctionKey] as? String,
                  transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ||
                  transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) else {
                throw VideoProcessingError.transcodeFailed(String(localized: "HDR requires original resolution, HEVC and HLG or PQ."))
            }
            color = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }

        // 7. Configure AVAssetWriter
        guard let writer = try? AVAssetWriter(outputURL: destinationURL, fileType: outputFileType) else {
            throw VideoProcessingError.destinationCreationFailed(destinationURL)
        }

        // Use Main10 only on the HDR preservation path.
        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps * 2).rounded())),
            AVVideoExpectedSourceFrameRateKey: fps
        ]

        if targetCodec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264MainAutoLevel
        }

        if preserveHDR {
            compressionProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: targetCodec,
            AVVideoWidthKey: targetWidth,
            AVVideoHeightKey: targetHeight,
            AVVideoColorPropertiesKey: color,
            AVVideoCompressionPropertiesKey: compressionProps
        ]

        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw VideoProcessingError.transcodeFailed(String(localized: "Video settings unsupported on this device"))
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        // Preserve orientation / rotation transform
        videoInput.transform = VideoMetadata.normalized(preferredTransform, for: outputSize)

        guard writer.canAdd(videoInput) else {
            throw VideoProcessingError.destinationCreationFailed(destinationURL)
        }
        writer.add(videoInput)

        // Encode just the first audio track. Silent sources stay silent.
        var audioInput: AVAssetWriterInput?
        if hasAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44100.0,
                AVEncoderBitRateKey: audioRate
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(aInput) else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            writer.add(aInput)
            audioInput = aInput
        }

        try Task.checkCancellation()
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.25, description: "Initializing reader and writer"))

        guard writer.startWriting() else {
            let errorMsg = writer.error?.localizedDescription ?? "Failed to start writing"
            throw VideoProcessingError.exportFailed(errorMsg)
        }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        // 8. Configure AVAssetReader
        guard let reader = try? AVAssetReader(asset: asset) else {
            throw VideoProcessingError.corruptVideo("Failed to initialize AVAssetReader")
        }

        let readerVideoOutput: AVAssetReaderOutput
        if (isHDR && !preserveHDR) || outputSize != naturalSize {
            let composition = try await Self.buildSDRVideoComposition(
                for: asset,
                track: videoTrack,
                renderSize: CGSize(width: targetWidth, height: targetHeight)
            )
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            )
            compOutput.videoComposition = composition
            readerVideoOutput = compOutput
        } else {
            readerVideoOutput = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(preserveHDR
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)]
            )
        }

        guard reader.canAdd(readerVideoOutput) else {
            throw VideoProcessingError.corruptVideo("Cannot add reader video output")
        }
        reader.add(readerVideoOutput)

        var readerAudioOutput: AVAssetReaderTrackOutput?
        if hasAudio, let audioTrack = audioTracks.first, audioInput != nil {
            let aOutput = AVAssetReaderTrackOutput(
                track: audioTrack,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            )
            guard reader.canAdd(aOutput) else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            reader.add(aOutput)
            readerAudioOutput = aOutput
        }

        guard reader.startReading() else {
            throw VideoProcessingError.corruptVideo(reader.error?.localizedDescription ?? "Reader failed to start")
        }

        defer { if reader.status == .reading { reader.cancelReading() } }

        // 9. Transfer video & audio samples in an interleaved fashion to prevent muxer backpressure deadlocks
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.35, description: "Encoding media streams"))

        let transfer = SampleTransfer(reader: reader, writer: writer, duration: durationSeconds,
                                      fpsLimit: settings.fpsLimit, progress: continuation)
        try await transfer.run(video: videoInput, videoOutput: readerVideoOutput,
                               audio: audioInput, audioOutput: readerAudioOutput)
        try Task.checkCancellation()

        // 11. Finalize writer
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.92, description: "Finalizing container"))

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                c.resume()
            }
        }

        if writer.status == .failed || writer.status == .cancelled {
            try? FileManager.default.removeItem(at: destinationURL)
            if Task.isCancelled {
                throw CancellationError()
            }
            let errorMsg = writer.error?.localizedDescription ?? "Writer failed"
            throw VideoProcessingError.exportFailed(errorMsg)
        }

        try Task.checkCancellation()
        let processedAttrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let processedByteSize = (processedAttrs[.size] as? NSNumber)?.int64Value ?? 0
        let output = try await inspectVideo(at: destinationURL)
        try Task.checkCancellation()
        guard writer.status == .completed, processedByteSize > 0,
              output.hasAudio == hasAudio, output.naturalSize == outputSize,
              output.isHDR == preserveHDR,
              abs(output.duration - durationSeconds) <= max(0.15, 2 / fps) else {
            throw VideoProcessingError.exportFailed(String(localized: "Incomplete or unexpected video output"))
        }
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 1.0, description: "Transcoding complete"))

        return VideoProcessingResult(
            originalURL: sourceURL,
            processedURL: destinationURL,
            originalSize: originalByteSize,
            processedSize: processedByteSize,
            duration: output.duration,
            displaySize: output.displaySize
        )
    }
}

// Reader, writer and completion are confined to queue. The cancellation flag
// also needs to be visible while a long ready callback is still draining.
private final class SampleTransfer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MediaLite.samples")
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let duration: Double
    private let fpsLimit: Int
    private let progress: AsyncStream<VideoProcessingProgress>.Continuation?
    private var completion: CheckedContinuation<Void, Error>?
    private let cancellationLock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { cancellationLock.withLock { cancelled } }
    private var videoDone = false
    private var audioDone = false
    private var videoTime = 0.0
    private var audioTime = 0.0
    private var lastFraction = 0.35
    private var lastSlot: Double?
    private var statusObservation: NSKeyValueObservation?

    init(reader: AVAssetReader, writer: AVAssetWriter, duration: Double, fpsLimit: Int,
         progress: AsyncStream<VideoProcessingProgress>.Continuation?) {
        self.reader = reader
        self.writer = writer
        self.duration = duration
        self.fpsLimit = fpsLimit
        self.progress = progress
    }

    func run(video: AVAssetWriterInput, videoOutput: AVAssetReaderOutput,
             audio: AVAssetWriterInput?, audioOutput: AVAssetReaderOutput?) async throws {
        defer { withExtendedLifetime(self) {} }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    self.completion = continuation
                    guard !self.isCancelled else { return self.finish(.failure(CancellationError())) }
                    self.statusObservation = self.writer.observe(\.status, options: [.initial, .new]) { [weak self] writer, _ in
                        if writer.status == .failed || writer.status == .cancelled {
                            self?.queue.async { [weak self] in self?.fail() }
                        }
                    }
                    self.audioDone = audio == nil
                    self.start(video, output: videoOutput, isVideo: true)
                    if let audio, let audioOutput {
                        self.start(audio, output: audioOutput, isVideo: false)
                    }
                }
            }
        } onCancel: {
            self.cancellationLock.withLock { self.cancelled = true }
            self.queue.async {
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func start(_ input: AVAssetWriterInput, output: AVAssetReaderOutput, isVideo: Bool) {
        input.requestMediaDataWhenReady(on: queue) { [weak self, weak input] in
            guard let self, let input else { return }
            while self.completion != nil && input.isReadyForMoreMediaData {
                if self.isCancelled { return self.finish(.failure(CancellationError())) }
                if (isVideo ? self.videoDone : self.audioDone) { return }
                guard let sample = output.copyNextSampleBuffer() else {
                    guard self.reader.status != .failed else { return self.fail() }
                    input.markAsFinished()
                    if isVideo { self.videoDone = true } else { self.audioDone = true }
                    if self.videoDone && self.audioDone { self.finish(.success(())) }
                    return
                }
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if isVideo && self.fpsLimit > 0 {
                    let slot = floor(time * Double(self.fpsLimit) + 0.000001)
                    if slot == self.lastSlot { continue }
                    self.lastSlot = slot
                }
                guard input.append(sample) else { return self.fail() }
                if isVideo { self.videoTime = time } else { self.audioTime = time }
                let elapsed = min(self.videoDone ? self.duration : self.videoTime,
                                  self.audioDone ? self.duration : self.audioTime)
                let fraction = 0.35 + 0.55 * min(1, elapsed / self.duration)
                if fraction >= self.lastFraction + 0.01 {
                    self.lastFraction = fraction
                    self.progress?.yield(VideoProcessingProgress(fractionCompleted: fraction,
                                                                  description: "Encoding media streams"))
                }
            }
        }
    }

    private func fail() {
        let reason = writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "Sample transfer failed"
        finish(.failure(VideoProcessingError.transcodeFailed(reason)))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation = completion else { return }
        completion = nil
        statusObservation = nil
        continuation.resume(with: result)
    }
}
