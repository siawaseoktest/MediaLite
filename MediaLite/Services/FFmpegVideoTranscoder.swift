//
//  FFmpegVideoTranscoder.swift
//  MediaLite
//
//  WebM / MKV decoding path built on FFmpegBuild-SPM (FFmpeg 8.1 + dav1d,
//  decode-only slim xcframeworks, LGPL-2.1, no network stack).
//
//  AVFoundation cannot open Matroska containers, so files whose container is
//  Matroska/WebM (detected by the EBML magic bytes, not only by extension)
//  are demuxed and decoded here (VP8 / VP9 / AV1 / H.264 / HEVC video,
//  Opus / Vorbis / AAC audio), converted to NV12 (or P010 for HDR
//  preservation) CVPixelBuffers and interleaved 16-bit PCM, and handed to
//  the same AVAssetWriter H.264/HEVC + AAC pipeline and the same
//  EncodingSettings budget calculations as the AVFoundation path.
//
//  HDR note: when HDR preservation is requested (reduce-size mode, HEVC,
//  original resolution, HLG/PQ) the 10-bit signal is passed through as P010
//  and declared as BT.2020 HLG/PQ. Otherwise the picture is converted to
//  BT.709 SDR with libswscale colorspace conversion only; libswscale does
//  not apply an HDR tone curve, so highlights are clipped rather than
//  tone-mapped. This limitation is also documented in the README.
//
//  Subtitle tracks are ignored. Only the main audio track (default
//  disposition, otherwise the first) is converted.
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale
import AetherLibswresample

enum FFmpegVideoTranscoder {

    // MARK: - Container detection

    /// Matroska/WebM files start with the EBML header magic 1A 45 DF A3.
    /// Extension is a fallback for files that cannot be read for sniffing.
    static func requiresFFmpeg(_ url: URL) -> Bool {
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let magic = try? handle.read(upToCount: 4), magic.count == 4 {
                return [UInt8](magic) == [0x1A, 0x45, 0xDF, 0xA3]
            }
        }
        return ["webm", "mkv"].contains(url.pathExtension.lowercased())
    }

    // MARK: - Probe

    struct Probe {
        var duration: Double
        var naturalSize: CGSize
        var transform: CGAffineTransform
        var isHDR: Bool
        var transfer: AVColorTransferCharacteristic
        var hasAudio: Bool
        var codecName: String
        var sourceCodecID: AVCodecID
        var frameRate: Double
        var bitRate: Double
    }

    private final class Input {
        var format: UnsafeMutablePointer<AVFormatContext>?
        var videoIndex = -1
        var audioIndex = -1

        init(url: URL) throws {
            var ctx: UnsafeMutablePointer<AVFormatContext>?
            let openResult = avformat_open_input(&ctx, url.path, nil, nil)
            guard openResult >= 0, let ctx else {
                throw VideoProcessingError.corruptVideo(Self.message(openResult))
            }
            format = ctx
            let infoResult = avformat_find_stream_info(ctx, nil)
            guard infoResult >= 0 else {
                throw VideoProcessingError.corruptVideo(Self.message(infoResult))
            }
            videoIndex = Int(av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
            guard videoIndex >= 0 else { throw VideoProcessingError.noVideoTrack(url) }
            audioIndex = Self.mainAudioIndex(ctx)
        }

        deinit { avformat_close_input(&format) }

        var streams: [UnsafeMutablePointer<AVStream>] {
            guard let format else { return [] }
            let count = Int(format.pointee.nb_streams)
            return (0..<count).compactMap { format.pointee.streams[$0] }
        }

        func stream(_ index: Int) -> UnsafeMutablePointer<AVStream>? {
            let all = streams
            return all.indices.contains(index) ? all[index] : nil
        }

        private static func mainAudioIndex(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Int {
            var first = -1
            for index in 0..<Int(ctx.pointee.nb_streams) {
                guard let stream = ctx.pointee.streams[index],
                      stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { continue }
                if first < 0 { first = index }
                if stream.pointee.disposition & AV_DISPOSITION_DEFAULT != 0 { return index }
            }
            return first
        }

        static func message(_ code: Int32) -> String {
            var buffer = [CChar](repeating: 0, count: 256)
            av_strerror(code, &buffer, buffer.count)
            return String(cString: buffer)
        }
    }

    static func inspect(at url: URL) throws -> VideoMetadata {
        let probe = try probe(at: url)
        return VideoMetadata(
            duration: probe.duration,
            naturalSize: probe.naturalSize,
            preferredTransform: probe.transform,
            isHDR: probe.isHDR,
            hasAudio: probe.hasAudio,
            codec: probe.codecName
        )
    }

    private static func probe(at url: URL) throws -> Probe {
        let input = try Input(url: url)
        return try probe(input: input, url: url)
    }

    private static func probe(input: Input, url: URL) throws -> Probe {
        guard let format = input.format,
              let video = input.stream(input.videoIndex) else {
            throw VideoProcessingError.noVideoTrack(url)
        }
        let par = video.pointee.codecpar.pointee
        guard par.width >= 2, par.height >= 2 else {
            throw VideoProcessingError.corruptVideo("Invalid video dimensions")
        }
        var duration = Double(format.pointee.duration) / Double(AV_TIME_BASE)
        if !(duration > 0 && duration.isFinite), video.pointee.duration > 0 {
            duration = Double(video.pointee.duration) * av_q2d(video.pointee.time_base)
        }
        guard duration > 0, duration.isFinite else {
            throw VideoProcessingError.zeroDuration(url)
        }
        let fps = av_q2d(video.pointee.avg_frame_rate)
        let transfer = par.color_trc
        let isHDR = transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67
        let codecName = avcodec_get_name(par.codec_id).map { String(cString: $0) } ?? "unknown"
        var bitRate = Double(format.pointee.bit_rate)
        if !(bitRate > 0) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            bitRate = Double(size) * 8 / duration
        }
        return Probe(
            duration: duration,
            naturalSize: CGSize(width: Int(par.width), height: Int(par.height)),
            transform: rotationTransform(video),
            isHDR: isHDR,
            transfer: transfer,
            hasAudio: input.audioIndex >= 0,
            codecName: codecName,
            sourceCodecID: par.codec_id,
            frameRate: fps.isFinite && fps > 0 ? min(fps, 1000) : 30,
            bitRate: bitRate
        )
    }

    /// Rotation from the display-matrix side data (Matroska stores rotation
    /// there), falling back to the legacy "rotate" metadata tag.
    private static func rotationTransform(_ stream: UnsafeMutablePointer<AVStream>) -> CGAffineTransform {
        var degrees = 0.0
        if let side = av_packet_side_data_get(
            stream.pointee.codecpar.pointee.coded_side_data,
            stream.pointee.codecpar.pointee.nb_coded_side_data,
            AV_PKT_DATA_DISPLAYMATRIX
        ), side.pointee.size >= 9 * MemoryLayout<Int32>.size {
            let matrix = UnsafeRawPointer(side.pointee.data)
                .bindMemory(to: Int32.self, capacity: 9)
            degrees = -av_display_rotation_get(matrix)
        } else if let tag = av_dict_get(stream.pointee.metadata, "rotate", nil, 0),
                  let value = tag.pointee.value {
            degrees = Double(String(cString: value)) ?? 0
        }
        let normalized = ((Int(degrees.rounded()) % 360) + 360) % 360
        switch normalized {
        case 90: return CGAffineTransform(rotationAngle: .pi / 2)
        case 180: return CGAffineTransform(rotationAngle: .pi)
        case 270: return CGAffineTransform(rotationAngle: -.pi / 2)
        default: return .identity
        }
    }

    // MARK: - Transcode

    static func transcode(
        sourceURL: URL,
        mode: VideoProcessingMode,
        strength: CompressionStrength,
        settings: EncodingSettings,
        destinationURL: URL,
        originalByteSize: Int64,
        continuation: AsyncStream<VideoProcessingProgress>.Continuation?
    ) async throws -> VideoProcessingResult {
        // Decoding is CPU-bound and synchronous; keep it off the caller's
        // executor and poll Task cancellation inside the packet loop.
        let worker = Task.detached(priority: .userInitiated) {
            try transcodeSync(
                sourceURL: sourceURL, mode: mode, strength: strength,
                settings: settings, destinationURL: destinationURL,
                originalByteSize: originalByteSize, continuation: continuation
            )
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func transcodeSync(
        sourceURL: URL,
        mode: VideoProcessingMode,
        strength: CompressionStrength,
        settings: EncodingSettings,
        destinationURL: URL,
        originalByteSize: Int64,
        continuation: AsyncStream<VideoProcessingProgress>.Continuation?
    ) throws -> VideoProcessingResult {
        let input = try Input(url: sourceURL)
        let info = try probe(input: input, url: sourceURL)
        guard let format = input.format,
              let videoStream = input.stream(input.videoIndex) else {
            throw VideoProcessingError.noVideoTrack(sourceURL)
        }
        let audioStream = input.audioIndex >= 0 ? input.stream(input.audioIndex) : nil

        try Task.checkCancellation()
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.15,
                                                    description: "Configuring transcode pipeline"))

        // Same codec / bitrate decisions as the AVFoundation path.
        let compatibility = mode == .improveCompatibility
        let preserveHDR = info.isHDR && !settings.toneMapHDR && mode == .reduceSize
            && settings.codec != .h264 && settings.resolution == .original
        let targetCodec: AVVideoCodecType
        if mode != .reduceSize || settings.codec == .h264 {
            targetCodec = .h264
        } else if preserveHDR || settings.codec == .hevc {
            targetCodec = .hevc
        } else {
            targetCodec = .h264 // VP8/VP9/AV1 have no AVAssetWriter encoder.
        }
        let outputSize = settings.resolution.size(for: info.naturalSize, video: true)
        let targetWidth = Int(outputSize.width)
        let targetHeight = Int(outputSize.height)
        let fps = settings.fpsLimit > 0 ? min(info.frameRate, Double(settings.fpsLimit)) : info.frameRate
        var rateSettings = settings
        if compatibility { rateSettings.targetBytes = nil }
        let audioRate = try rateSettings.audioBudget(
            seconds: info.duration, hasAudio: info.hasAudio,
            preferred: compatibility ? 192_000 : strength.audioRate)
        let budget = rateSettings.videoBudget(seconds: info.duration, audio: audioRate)
        let desired = budget ?? strength.videoRate(size: outputSize, fps: fps, hevc: targetCodec == .hevc)
        let targetBitrate: Int
        if compatibility {
            // VP9/AV1/HEVC sources are far more efficient than H.264.
            let efficient = [AV_CODEC_ID_VP9, AV_CODEC_ID_AV1, AV_CODEC_ID_HEVC].contains(info.sourceCodecID)
            targetBitrate = Int(min(1_000_000_000, max(16_000, info.bitRate * (efficient ? 1.6 : 1))))
        } else {
            targetBitrate = max(1, Int(min(info.bitRate, Double(desired))))
        }

        // Destination handling mirrors VideoProcessorService.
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
        let outputFileType: AVFileType = destinationURL.pathExtension.lowercased() == "mov" ? .mov : .mp4
        guard let writer = try? AVAssetWriter(outputURL: destinationURL, fileType: outputFileType) else {
            throw VideoProcessingError.destinationCreationFailed(destinationURL)
        }

        var color: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
        if preserveHDR {
            color = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: info.transfer == AVCOL_TRC_ARIB_STD_B67
                    ? AVVideoTransferFunction_ITU_R_2100_HLG
                    : AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }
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
        videoInput.transform = VideoMetadata.normalized(info.transform, for: outputSize)
        guard writer.canAdd(videoInput) else {
            throw VideoProcessingError.destinationCreationFailed(destinationURL)
        }
        writer.add(videoInput)

        let pixelFormat = preserveHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat),
                kCVPixelBufferWidthKey as String: targetWidth,
                kCVPixelBufferHeightKey as String: targetHeight
            ])

        var audioInput: AVAssetWriterInput?
        if info.hasAudio {
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44100.0,
                AVEncoderBitRateKey: audioRate
            ])
            aInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(aInput) else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            writer.add(aInput)
            audioInput = aInput
        }

        // Decoders.
        let videoDecoder = try Decoder(stream: videoStream)
        let audioDecoder = try audioStream.map { try Decoder(stream: $0) }
        let converter = try FrameConverter(
            width: targetWidth, height: targetHeight,
            format: preserveHDR ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12,
            preserveHDR: preserveHDR)
        let resampler = try audioDecoder.map { try AudioResampler(decoder: $0) }

        guard writer.startWriting() else {
            throw VideoProcessingError.exportFailed(writer.error?.localizedDescription ?? "Failed to start writing")
        }
        writer.startSession(atSourceTime: .zero)
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 0.35,
                                                    description: "Encoding media streams"))

        let sink = SampleSink(
            writer: writer, videoInput: videoInput, adaptor: adaptor,
            audioInput: audioInput, fpsLimit: settings.fpsLimit,
            duration: info.duration, continuation: continuation)
        do {
            try pump(input: input, format: format, videoDecoder: videoDecoder,
                     audioDecoder: audioDecoder, converter: converter,
                     resampler: resampler, sink: sink)
        } catch {
            writer.cancelWriting()
            throw error
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            if Task.isCancelled { throw CancellationError() }
            throw VideoProcessingError.exportFailed(writer.error?.localizedDescription ?? "Writer failed")
        }

        let processedByteSize = Int64(
            (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        // The output is MP4/MOV, so validate it through AVFoundation.
        let output = try inspectOutput(at: destinationURL)
        guard processedByteSize > 0, output.hasAudio == info.hasAudio,
              output.naturalSize == outputSize, output.isHDR == preserveHDR,
              abs(output.duration - info.duration) <= max(0.15, 2 / fps) else {
            throw VideoProcessingError.exportFailed(String(localized: "Incomplete or unexpected video output"))
        }
        continuation?.yield(VideoProcessingProgress(fractionCompleted: 1.0,
                                                    description: "Transcoding complete"))
        return VideoProcessingResult(
            originalURL: sourceURL,
            processedURL: destinationURL,
            originalSize: originalByteSize,
            processedSize: processedByteSize,
            duration: output.duration,
            displaySize: output.displaySize
        )
    }

    private static func inspectOutput(at url: URL) throws -> VideoMetadata {
        // Synchronous AVFoundation probe of the freshly written MP4/MOV.
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<VideoMetadata, Error>!
        Task {
            do { result = .success(try await VideoProcessorService().inspectVideo(at: url)) }
            catch { result = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return try result.get()
    }

    // MARK: - Packet pump

    private static func pump(
        input: Input,
        format: UnsafeMutablePointer<AVFormatContext>,
        videoDecoder: Decoder,
        audioDecoder: Decoder?,
        converter: FrameConverter,
        resampler: AudioResampler?,
        sink: SampleSink
    ) throws {
        guard let packet = av_packet_alloc() else {
            throw VideoProcessingError.transcodeFailed("Out of memory")
        }
        defer { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }

        // Normalize timestamps so the earliest stream starts at zero.
        var activeStreams: [UnsafeMutablePointer<AVStream>] = []
        if let video = input.stream(input.videoIndex) { activeStreams.append(video) }
        if input.audioIndex >= 0, let audio = input.stream(input.audioIndex) {
            activeStreams.append(audio)
        }
        let startOffset: Double = activeStreams.map { stream -> Double in
            let startTime = stream.pointee.start_time
            guard startTime != AV_NOPTS_VALUE else { return 0 }
            return Double(startTime) * av_q2d(stream.pointee.time_base)
        }.min() ?? 0

        func drainVideo() throws {
            while let frame = try videoDecoder.receive() {
                let pts = seconds(frame, timeBase: videoDecoder.timeBase) - startOffset
                if pts < -0.5 { continue }
                if let buffer = try converter.convert(frame) {
                    try sink.appendVideo(buffer, at: max(0, pts))
                }
            }
        }
        func drainAudio() throws {
            guard let audioDecoder, let resampler else { return }
            while let frame = try audioDecoder.receive() {
                let pts = seconds(frame, timeBase: audioDecoder.timeBase) - startOffset
                for chunk in try resampler.convert(frame, at: max(0, pts)) {
                    try sink.appendAudio(chunk.data, frames: chunk.frames, at: chunk.offset)
                }
            }
        }

        while true {
            try Task.checkCancellation()
            let read = av_read_frame(format, packet)
            if read < 0 { break } // EOF (or unreadable tail): flush below.
            defer { av_packet_unref(packet) }
            switch Int(packet.pointee.stream_index) {
            case input.videoIndex:
                try videoDecoder.send(packet) { try drainVideo() }
                try drainVideo()
            case input.audioIndex where audioDecoder != nil:
                try audioDecoder?.send(packet) { try drainAudio() }
                try drainAudio()
            default:
                break // Subtitles and extra tracks are ignored.
            }
        }
        try videoDecoder.send(nil) { try drainVideo() }
        try drainVideo()
        if let audioDecoder, let resampler {
            try audioDecoder.send(nil) { try drainAudio() }
            try drainAudio()
            for chunk in try resampler.flush() {
                try sink.appendAudio(chunk.data, frames: chunk.frames, at: chunk.offset)
            }
        }
        guard sink.wroteVideo else {
            throw VideoProcessingError.corruptVideo("No decodable video frames")
        }
    }

    private static func seconds(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational) -> Double {
        let pts = frame.pointee.pts
        guard pts != AV_NOPTS_VALUE else { return 0 }
        return Double(pts) * av_q2d(timeBase)
    }

    // MARK: - Decoder wrapper

    private final class Decoder {
        let context: UnsafeMutablePointer<AVCodecContext>
        let timeBase: AVRational
        private let frame: UnsafeMutablePointer<AVFrame>

        init(stream: UnsafeMutablePointer<AVStream>) throws {
            guard let par = stream.pointee.codecpar else {
                throw VideoProcessingError.corruptVideo("Missing codec parameters")
            }
            guard let codec = avcodec_find_decoder(par.pointee.codec_id),
                  let ctx = avcodec_alloc_context3(codec) else {
                throw VideoProcessingError.corruptVideo(
                    "Unsupported codec: \(avcodec_get_name(par.pointee.codec_id).map { String(cString: $0) } ?? "?")")
            }
            context = ctx
            timeBase = stream.pointee.time_base
            ctx.pointee.thread_count = 0 // Let FFmpeg pick; VP9/AV1 benefit.
            var result = avcodec_parameters_to_context(ctx, par)
            if result >= 0 { result = avcodec_open2(ctx, codec, nil) }
            guard result >= 0, let allocated = av_frame_alloc() else {
                var c: UnsafeMutablePointer<AVCodecContext>? = ctx
                avcodec_free_context(&c)
                throw VideoProcessingError.corruptVideo(Input.message(result))
            }
            frame = allocated
        }

        deinit {
            var c: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&c)
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&f)
        }

        func send(_ packet: UnsafeMutablePointer<AVPacket>?,
                  drain: () throws -> Void) throws {
            var result = avcodec_send_packet(context, packet)
            while result == AVERROR(EAGAIN) {
                // Decoder output is full; drain frames to make room.
                try drain()
                result = avcodec_send_packet(context, packet)
            }
            guard result >= 0 || result == AVERROR_EOF else {
                throw VideoProcessingError.corruptVideo(Input.message(result))
            }
        }

        /// Returns the internal frame (valid until the next receive) or nil.
        func receive() throws -> UnsafeMutablePointer<AVFrame>? {
            let result = avcodec_receive_frame(context, frame)
            if result == AVERROR(EAGAIN) || result == AVERROR_EOF { return nil }
            guard result >= 0 else {
                throw VideoProcessingError.corruptVideo(Input.message(result))
            }
            return frame
        }
    }

    // MARK: - Video frame conversion (libswscale -> CVPixelBuffer)

    private final class FrameConverter {
        private var sws: UnsafeMutablePointer<SwsContext>?
        private var sourceWidth = 0
        private var sourceHeight = 0
        private var sourceFormat = AV_PIX_FMT_NONE
        private let width: Int
        private let height: Int
        private let format: AVPixelFormat
        private let preserveHDR: Bool
        private var pool: CVPixelBufferPool?

        init(width: Int, height: Int, format: AVPixelFormat, preserveHDR: Bool) throws {
            self.width = width
            self.height = height
            self.format = format
            self.preserveHDR = preserveHDR
            let pixelFormat = preserveHDR
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let created else {
                throw VideoProcessingError.transcodeFailed("Cannot allocate pixel buffers")
            }
            pool = created
        }

        deinit { sws_freeContext(sws) }

        func convert(_ frame: UnsafeMutablePointer<AVFrame>) throws -> CVPixelBuffer? {
            let srcFormat = AVPixelFormat(rawValue: frame.pointee.format)
            if sws == nil || sourceWidth != Int(frame.pointee.width)
                || sourceHeight != Int(frame.pointee.height) || sourceFormat != srcFormat {
                sws_freeContext(sws)
                sws = sws_getContext(
                    frame.pointee.width, frame.pointee.height, srcFormat,
                    Int32(width), Int32(height), format,
                    Int32(SWS_BILINEAR.rawValue), nil, nil, nil)
                guard sws != nil else {
                    throw VideoProcessingError.transcodeFailed("Unsupported pixel format conversion")
                }
                sourceWidth = Int(frame.pointee.width)
                sourceHeight = Int(frame.pointee.height)
                sourceFormat = srcFormat
                configureColorspace(frame)
            }
            guard let pool else { return nil }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else {
                throw VideoProcessingError.transcodeFailed("Cannot allocate pixel buffer")
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let srcData: [UnsafePointer<UInt8>?] = [
                UnsafePointer(frame.pointee.data.0), UnsafePointer(frame.pointee.data.1),
                UnsafePointer(frame.pointee.data.2), UnsafePointer(frame.pointee.data.3)
            ]
            let srcStride: [Int32] = [
                frame.pointee.linesize.0, frame.pointee.linesize.1,
                frame.pointee.linesize.2, frame.pointee.linesize.3
            ]
            var dstData: [UnsafeMutablePointer<UInt8>?] = [nil, nil, nil, nil]
            var dstStride: [Int32] = [0, 0, 0, 0]
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                dstData[plane] = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?
                    .assumingMemoryBound(to: UInt8.self)
                dstStride[plane] = Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
            }
            let scaled = sws_scale(sws, srcData, srcStride, 0, frame.pointee.height,
                                   &dstData, &dstStride)
            guard scaled == Int32(height) else {
                throw VideoProcessingError.transcodeFailed("Frame conversion failed")
            }
            return buffer
        }

        private func configureColorspace(_ frame: UnsafeMutablePointer<AVFrame>) {
            guard let sws else { return }
            let srcSpace = sws_getCoefficients(swsColorspace(frame.pointee.colorspace))
            let dstSpace = sws_getCoefficients(preserveHDR ? SWS_CS_BT2020 : SWS_CS_ITU709)
            let srcRange: Int32 = frame.pointee.color_range == AVCOL_RANGE_JPEG ? 1 : 0
            // NV12/P010 writer inputs are video-range.
            sws_setColorspaceDetails(sws, srcSpace, srcRange, dstSpace, 0, 0, 1 << 16, 1 << 16)
        }

        private func swsColorspace(_ space: AVColorSpace) -> Int32 {
            switch space {
            case AVCOL_SPC_BT709: return SWS_CS_ITU709
            case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL: return SWS_CS_BT2020
            case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: return SWS_CS_ITU601
            default: return SWS_CS_DEFAULT
            }
        }
    }

    // MARK: - Audio resampling (libswresample -> s16 stereo 44.1 kHz)

    private final class AudioResampler {
        struct Chunk { var data: Data; var frames: Int; var offset: Double }
        private var swr: OpaquePointer?
        private var nextPTS: Double?

        init(decoder: Decoder) throws {
            var outLayout = AVChannelLayout()
            av_channel_layout_default(&outLayout, 2)
            defer { av_channel_layout_uninit(&outLayout) }
            var inLayout = decoder.context.pointee.ch_layout
            if inLayout.nb_channels == 0 {
                av_channel_layout_default(&inLayout, max(1, decoder.context.pointee.ch_layout.nb_channels))
            }
            var ctx: OpaquePointer?
            var result = swr_alloc_set_opts2(
                &ctx, &outLayout, AV_SAMPLE_FMT_S16, 44100,
                &inLayout, decoder.context.pointee.sample_fmt,
                decoder.context.pointee.sample_rate, 0, nil)
            if result >= 0, let ctx { result = swr_init(ctx) }
            guard result >= 0, let initialized = ctx else {
                swr_free(&ctx)
                throw VideoProcessingError.transcodeFailed(Input.message(result))
            }
            swr = initialized
        }

        deinit { swr_free(&swr) }

        func convert(_ frame: UnsafeMutablePointer<AVFrame>, at pts: Double) throws -> [Chunk] {
            // Anchor to the frame PTS, but never go backwards: resampling
            // delay can otherwise produce overlapping timestamps.
            nextPTS = max(nextPTS ?? pts, pts)
            let capacity = Int(swr_get_out_samples(swr, frame.pointee.nb_samples)) + 1024
            return try produce(capacity: capacity) { out in
                let input: [UnsafePointer<UInt8>?] = [
                    UnsafePointer(frame.pointee.data.0), UnsafePointer(frame.pointee.data.1),
                    UnsafePointer(frame.pointee.data.2), UnsafePointer(frame.pointee.data.3),
                    UnsafePointer(frame.pointee.data.4), UnsafePointer(frame.pointee.data.5),
                    UnsafePointer(frame.pointee.data.6), UnsafePointer(frame.pointee.data.7)
                ]
                return swr_convert(swr, &out, Int32(capacity), input, frame.pointee.nb_samples)
            }
        }

        func flush() throws -> [Chunk] {
            try produce(capacity: 8192) { out in
                swr_convert(swr, &out, 8192, nil, 0)
            }
        }

        private func produce(capacity: Int,
                             _ convert: (inout UnsafeMutablePointer<UInt8>?) -> Int32) throws -> [Chunk] {
            var storage = [UInt8](repeating: 0, count: capacity * 2 * MemoryLayout<Int16>.size)
            let frames = storage.withUnsafeMutableBufferPointer { buffer -> Int32 in
                var out: UnsafeMutablePointer<UInt8>? = buffer.baseAddress
                return convert(&out)
            }
            guard frames >= 0 else {
                throw VideoProcessingError.transcodeFailed(Input.message(frames))
            }
            guard frames > 0 else { return [] }
            let bytes = Int(frames) * 2 * MemoryLayout<Int16>.size
            let offset = nextPTS ?? 0
            // nextPTS is anchored by convert(at:) / previous chunk end.
            nextPTS = offset + Double(frames) / 44100
            return [Chunk(data: Data(storage.prefix(bytes)), frames: Int(frames), offset: offset)]
        }
    }

    // MARK: - Writer sink with backpressure, FPS cap and progress

    private final class SampleSink {
        private let writer: AVAssetWriter
        private let videoInput: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let audioInput: AVAssetWriterInput?
        private let fpsLimit: Int
        private let duration: Double
        private let continuation: AsyncStream<VideoProcessingProgress>.Continuation?
        private var lastSlot: Double?
        private var lastFraction = 0.35
        private var audioFormat: CMAudioFormatDescription?
        private(set) var wroteVideo = false

        init(writer: AVAssetWriter, videoInput: AVAssetWriterInput,
             adaptor: AVAssetWriterInputPixelBufferAdaptor,
             audioInput: AVAssetWriterInput?, fpsLimit: Int, duration: Double,
             continuation: AsyncStream<VideoProcessingProgress>.Continuation?) {
            self.writer = writer
            self.videoInput = videoInput
            self.adaptor = adaptor
            self.audioInput = audioInput
            self.fpsLimit = fpsLimit
            self.duration = duration
            self.continuation = continuation
        }

        func appendVideo(_ buffer: CVPixelBuffer, at seconds: Double) throws {
            if fpsLimit > 0 {
                let slot = floor(seconds * Double(fpsLimit) + 0.000001)
                if slot == lastSlot { return }
                lastSlot = slot
            }
            try waitReady(videoInput)
            let time = CMTime(seconds: seconds, preferredTimescale: 600_000)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writerError()
            }
            wroteVideo = true
            report(seconds)
        }

        func appendAudio(_ data: Data, frames: Int, at seconds: Double) throws {
            guard let audioInput else { return }
            try waitReady(audioInput)
            let sample = try makeAudioSample(data, frames: frames, at: seconds)
            guard audioInput.append(sample) else { throw writerError() }
        }

        private func waitReady(_ input: AVAssetWriterInput) throws {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if writer.status == .failed || writer.status == .cancelled {
                    throw writerError()
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        private func writerError() -> Error {
            if Task.isCancelled { return CancellationError() }
            return VideoProcessingError.transcodeFailed(
                writer.error?.localizedDescription ?? "Sample transfer failed")
        }

        private func report(_ seconds: Double) {
            let fraction = 0.35 + 0.55 * min(1, seconds / duration)
            if fraction >= lastFraction + 0.01 {
                lastFraction = fraction
                continuation?.yield(VideoProcessingProgress(
                    fractionCompleted: fraction, description: "Encoding media streams"))
            }
        }

        private func makeAudioSample(_ data: Data, frames: Int, at seconds: Double) throws -> CMSampleBuffer {
            if audioFormat == nil {
                var asbd = AudioStreamBasicDescription(
                    mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                    mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
                var format: CMAudioFormatDescription?
                guard CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                    formatDescriptionOut: &format) == noErr, let format else {
                    throw VideoProcessingError.transcodeFailed("Cannot configure audio")
                }
                audioFormat = format
            }
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: data.count, flags: 0,
                blockBufferOut: &block) == noErr, let block else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            let copied = data.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: block,
                    offsetIntoDestination: 0, dataLength: data.count)
            }
            guard copied == noErr else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 44100),
                presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 44100),
                decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil,
                formatDescription: audioFormat, sampleCount: frames,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil,
                sampleBufferOut: &sample) == noErr, let sample else {
                throw VideoProcessingError.transcodeFailed("Cannot configure audio")
            }
            return sample
        }
    }
}

// C macros that Swift's Clang importer cannot bridge directly.
// AV_NOPTS_VALUE is ((int64_t)UINT64_C(0x8000000000000000)) == Int64.min in libavutil/avutil.h.
private let AV_NOPTS_VALUE = Int64.min
private func AVERROR(_ code: Int32) -> Int32 { -code }
private let AVERROR_EOF: Int32 = -541478725 // FFERRTAG('E','O','F',' ')
