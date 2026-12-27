//
//  ConvertViewModelTests.swift
//  MediaLiteTests
//
//  Unit tests for ConvertViewModel covering video loading & inspection,
//  conversion progress streaming, cancellation, result evaluation,
//  history logging, and photo library video export.
//

import XCTest
import AVFoundation
import Photos
@testable import MediaLite

// MARK: - Test Mocks

private final class MockVideoProcessor: VideoProcessorProtocol, @unchecked Sendable {
    var shouldFail: Bool = false
    var resultDuration: Double = 10.0
    var compressedSizeMultiplier: Double = 0.4
    private(set) var processCallCount: Int = 0
    private(set) var lastSettings: EncodingSettings?
    private(set) var lastMode: VideoProcessingMode?
    private(set) var lastStrength: CompressionStrength?

    func configured(with settings: EncodingSettings) -> any VideoProcessorProtocol {
        lastSettings = settings
        return self
    }

    func processVideo(
        at sourceURL: URL,
        mode: VideoProcessingMode,
        strength: CompressionStrength,
        destinationURL: URL
    ) -> (stream: AsyncStream<VideoProcessingProgress>, task: Task<VideoProcessingResult, Error>) {
        processCallCount += 1
        lastMode = mode
        lastStrength = strength

        let shouldFail = self.shouldFail
        let duration = self.resultDuration
        let multiplier = self.compressedSizeMultiplier

        let (stream, continuation) = AsyncStream<VideoProcessingProgress>.makeStream()

        let task = Task<VideoProcessingResult, Error> {
            continuation.yield(VideoProcessingProgress(fractionCompleted: 0.25, description: "Demuxing tracks..."))
            try await Task.sleep(nanoseconds: 10_000_000)

            if Task.isCancelled {
                continuation.finish()
                throw VideoProcessingError.cancelled
            }

            continuation.yield(VideoProcessingProgress(fractionCompleted: 0.75, description: "Encoding video stream..."))
            try await Task.sleep(nanoseconds: 10_000_000)

            if Task.isCancelled {
                continuation.finish()
                throw VideoProcessingError.cancelled
            }

            if shouldFail {
                continuation.finish()
                throw VideoProcessingError.transcodeFailed("Mock transcode error triggered")
            }

            let origSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 5_000_000
            let compSize = Int64(Double(origSize) * multiplier)

            // Write dummy payload to destinationURL
            let dummy = Data(repeating: 0xEE, count: max(1, Int(compSize)))
            try dummy.write(to: destinationURL)

            continuation.yield(VideoProcessingProgress(fractionCompleted: 1.0, description: "Finalizing MP4 container..."))
            continuation.finish()

            return VideoProcessingResult(
                originalURL: sourceURL,
                processedURL: destinationURL,
                originalSize: origSize,
                processedSize: compSize,
                duration: duration
            )
        }

        return (stream: stream, task: task)
    }
}

private final class MockPhotoLibraryForConvert: PhotoLibraryProtocol, @unchecked Sendable {
    var authorizationStatus: PHAuthorizationStatus = .authorized
    var saveVideoCallCount: Int = 0
    var shouldFail: Bool = false

    func checkAuthorizationStatus() -> PHAuthorizationStatus {
        authorizationStatus
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        authorizationStatus
    }

    func saveImage(at fileURL: URL) async throws -> String {
        return "asset-image"
    }

    func saveVideo(at fileURL: URL) async throws -> String {
        if shouldFail {
            throw PhotoLibraryError.saveFailed("Mock video library error")
        }
        saveVideoCallCount += 1
        return "asset-video-\(saveVideoCallCount)"
    }
}

// MARK: - ConvertViewModelTests

final class ConvertViewModelTests: XCTestCase {

    private var tempDirectoryURL: URL!
    private var historyFileURL: URL!
    private var historyStore: HistoryStorageService!
    private var mockProcessor: MockVideoProcessor!
    private var mockLibrary: MockPhotoLibraryForConvert!

    override func setUp() {
        super.setUp()
        let uniqueID = UUID().uuidString
        tempDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("com.medialite.tests.convertvm.\(uniqueID)")
        try? FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        historyFileURL = tempDirectoryURL.appendingPathComponent("history.json")
        historyStore = HistoryStorageService(storageURL: historyFileURL)
        mockProcessor = MockVideoProcessor()
        mockLibrary = MockPhotoLibraryForConvert()
    }

    override func tearDown() {
        if let tempDirectoryURL = tempDirectoryURL {
            try? FileManager.default.removeItem(at: tempDirectoryURL)
        }
        tempDirectoryURL = nil
        historyFileURL = nil
        historyStore = nil
        mockProcessor = nil
        mockLibrary = nil
        super.tearDown()
    }

    private func createTestVideoFile(named name: String = "sample.mov", byteCount: Int = 50_000) -> URL {
        let fileURL = tempDirectoryURL.appendingPathComponent(name)
        let data = Data(repeating: 0x33, count: byteCount)
        try? data.write(to: fileURL)
        return fileURL
    }

    @MainActor
    func testConvertViewModelInitialState() {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        XCTAssertNil(viewModel.selectedPickerItem)
        XCTAssertNil(viewModel.selectedVideoURL)
        XCTAssertTrue(viewModel.sourceFileName.isEmpty)
        XCTAssertEqual(viewModel.sourceFileSize, 0)
        XCTAssertNil(viewModel.videoMetadata)
        XCTAssertFalse(viewModel.isConverting)
        XCTAssertFalse(viewModel.isCompleted)
        XCTAssertFalse(viewModel.isSavedToLibrary)
        XCTAssertNil(viewModel.avPlayer)
        XCTAssertNil(viewModel.conversionResult)
        XCTAssertEqual(viewModel.conversionProgress, 0.0)
    }

    @MainActor
    func testConvertViewModelLoadVideo() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file = createTestVideoFile(named: "vacation.mov", byteCount: 80_000)
        try await viewModel.loadVideo(from: file)

        XCTAssertEqual(viewModel.selectedVideoURL, file)
        XCTAssertEqual(viewModel.sourceFileName, "vacation.mov")
        XCTAssertEqual(viewModel.sourceFileSize, 80_000)
        XCTAssertNotNil(viewModel.videoMetadata)
    }

    @MainActor
    func testConvertViewModelStartConversionSuccess() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file = createTestVideoFile(named: "video.mov", byteCount: 100_000)
        try await viewModel.loadVideo(from: file)

        viewModel.startConversion()

        var attempts = 0
        while !viewModel.isCompleted && attempts < 50 {
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
            attempts += 1
        }

        XCTAssertTrue(viewModel.isCompleted)
        XCTAssertFalse(viewModel.isConverting)
        XCTAssertNotNil(viewModel.conversionResult)
        XCTAssertNotNil(viewModel.avPlayer)

        let result = viewModel.conversionResult!
        XCTAssertEqual(result.originalSize, 100_000)
        XCTAssertEqual(result.processedSize, 40_000) // 0.4 multiplier
        XCTAssertEqual(result.byteDelta, 60_000)
        XCTAssertEqual(result.reductionPercentage, 60.0, accuracy: 0.1)

        // Verify history persistence
        let history = try await historyStore.loadHistory()
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.fileName, "video.mov")
        XCTAssertEqual(history.first?.mediaType, "video")
    }

    @MainActor
    func testConvertViewModelCancellation() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file = createTestVideoFile(named: "cancel.mov", byteCount: 200_000)
        try await viewModel.loadVideo(from: file)

        viewModel.startConversion()
        viewModel.cancelConversion()

        XCTAssertFalse(viewModel.isConverting)
        XCTAssertEqual(viewModel.progressDescription, "Cancelled")
    }

    @MainActor
    func testConvertViewModelCancellationSuppressesErrorAlert() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )
        let file = createTestVideoFile(named: "cancel_race.mov", byteCount: 100_000)
        try await viewModel.loadVideo(from: file)
        viewModel.startConversion()
        viewModel.cancelConversion()
        
        // Allow completion task to settle
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        
        XCTAssertFalse(viewModel.showErrorAlert, "Error alert must NOT be shown on cancellation")
        XCTAssertNil(viewModel.errorMessage, "errorMessage must be nil on cancellation")
        XCTAssertFalse(viewModel.isConverting)
    }

    @MainActor
    func testConvertViewModelSaveToPhotoLibrary() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let dest = createTestVideoFile(named: "processed.mp4", byteCount: 10_000)
        viewModel.conversionResult = VideoProcessingResult(
            originalURL: dest,
            processedURL: dest,
            originalSize: 20_000,
            processedSize: 10_000,
            duration: 5.0
        )

        await viewModel.saveToPhotoLibrary()

        XCTAssertTrue(viewModel.isSavedToLibrary)
        XCTAssertEqual(mockLibrary.saveVideoCallCount, 1)
        XCTAssertNotNil(viewModel.saveSuccessMessage)
    }

    @MainActor
    func testConvertViewModelResetSelection() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file = createTestVideoFile(named: "test.mov", byteCount: 20_000)
        try await viewModel.loadVideo(from: file)
        XCTAssertNotNil(viewModel.selectedVideoURL)

        viewModel.resetSelection()

        XCTAssertNil(viewModel.selectedVideoURL)
        XCTAssertTrue(viewModel.sourceFileName.isEmpty)
        XCTAssertEqual(viewModel.sourceFileSize, 0)
        XCTAssertNil(viewModel.videoMetadata)
        XCTAssertFalse(viewModel.isCompleted)
    }

    @MainActor
    func testConvertViewModelMultiOptionTogglesAndEnforceAtLeastOne() {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        // Initial default from app settings (.reduceSize or .compressAndConvert)
        XCTAssertTrue(viewModel.optionCompress || viewModel.optionUniversalMP4 || viewModel.optionToneMapping)

        // Turn all on
        viewModel.applyModeSelection(.compressAndConvert)
        XCTAssertTrue(viewModel.optionCompress)
        XCTAssertTrue(viewModel.optionUniversalMP4)
        XCTAssertTrue(viewModel.optionToneMapping)
        XCTAssertEqual(viewModel.selectedMode, .compressAndConvert)

        // Toggle Compress off -> Universal MP4 + ToneMapping still active
        viewModel.toggleOptionCompress()
        XCTAssertFalse(viewModel.optionCompress)
        XCTAssertTrue(viewModel.optionUniversalMP4)
        XCTAssertEqual(viewModel.selectedMode, .improveCompatibility)

        // Toggle Universal MP4 off -> ToneMapping still active
        viewModel.toggleOptionUniversalMP4()
        XCTAssertFalse(viewModel.optionUniversalMP4)
        XCTAssertTrue(viewModel.optionToneMapping)

        // Attempt to toggle the last remaining active option (ToneMapping) off -> MUST NOT turn off (validation)
        viewModel.toggleOptionToneMapping()
        XCTAssertTrue(viewModel.optionToneMapping, "At least one option must remain active at all times")

        // Re-enable Compress
        viewModel.toggleOptionCompress()
        XCTAssertTrue(viewModel.optionCompress)
        // Now ToneMapping can be toggled off because Compress is on
        viewModel.toggleOptionToneMapping()
        XCTAssertFalse(viewModel.optionToneMapping)
        XCTAssertEqual(viewModel.selectedMode, .reduceSize)
    }

    @MainActor
    func testConvertViewModelSyncWithDefaultSettings() {
        let testDefaults = UserDefaults(suiteName: "com.medialite.tests.convertviewmodel")!
        testDefaults.removePersistentDomain(forName: "com.medialite.tests.convertviewmodel")
        
        var customSettings = AppSettings()
        customSettings.defaultVideoMode = .improveCompatibility
        customSettings.defaultCompressionStrength = .high
        customSettings.save(to: testDefaults)

        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            appSettings: customSettings
        )

        XCTAssertEqual(viewModel.selectedMode, .improveCompatibility)
        XCTAssertEqual(viewModel.selectedStrength, .high)
        XCTAssertFalse(viewModel.optionCompress)
        XCTAssertTrue(viewModel.optionUniversalMP4)
    }

    @MainActor
    func testConvertViewModelHDRDetectionAndAutoDisableToneMapping() async throws {
        let viewModel = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        // 1. Initial state (no video selected): isHDRVideo is false
        XCTAssertFalse(viewModel.isHDRVideo)

        // 2. Load SDR video (fallback metadata from mock has isHDR == false)
        let file = createTestVideoFile(named: "sdr_video.mov", byteCount: 40_000)
        try await viewModel.loadVideo(from: file)
        XCTAssertFalse(viewModel.isHDRVideo)
        XCTAssertFalse(viewModel.optionToneMapping, "Tone mapping must be automatically deselected (OFF) for SDR video")

        // 3. Simulate HDR video metadata
        viewModel.videoMetadata = VideoMetadata(
            duration: 10.0,
            naturalSize: CGSize(width: 3840, height: 2160),
            preferredTransform: .identity,
            isHDR: true,
            hasAudio: true,
            codec: "hvc1"
        )
        XCTAssertTrue(viewModel.isHDRVideo, "isHDRVideo must be true when HDR video is selected")

        // 4. Reset selection -> resets isHDRVideo and optionToneMapping
        viewModel.resetSelection()
        XCTAssertFalse(viewModel.isHDRVideo)
        XCTAssertFalse(viewModel.optionToneMapping)
    }
}

extension ConvertViewModelTests {
    @MainActor
    func testFailedVideoAutoSaveRetainsOutputAndRetries() async throws {
        mockLibrary.shouldFail = true
        let model = ConvertViewModel(videoProcessor: mockProcessor, historyStorage: historyStore,
                                     photoLibrary: mockLibrary, appSettings: AppSettings(autoSaveToLibrary: true))
        defer { model.resetSelection() }
        try await model.loadVideo(from: createTestVideoFile())
        model.startConversion()
        for _ in 0..<200 where model.isConverting || model.isSaving {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.showErrorAlert)
        XCTAssertFalse(model.isSavedToLibrary)
        let output = try XCTUnwrap(model.conversionResult?.processedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        mockLibrary.shouldFail = false
        await model.saveToPhotoLibrary()
        XCTAssertTrue(model.isSavedToLibrary)
        let history = try await historyStore.loadHistory()
        XCTAssertEqual(history.first?.isSavedToLibrary, true)
    }
}

extension ConvertViewModelTests {
    @MainActor
    func testQueueRequiresExplicitDiscardAndKeepsNames() async throws {
        let first = try await SyntheticAssetGenerator.createVideo(durationSeconds: 0.5, fps: 30,
            resolution: CGSize(width: 320, height: 240), hasAudio: false, isHDR: false)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = tempDirectoryURL.appendingPathComponent("second.mp4")
        try FileManager.default.copyItem(at: first, to: second)
        let model = ConvertViewModel(videoProcessor: mockProcessor, historyStorage: historyStore,
                                     photoLibrary: mockLibrary, appSettings: .default)
        defer { model.resetSelection() }
        await model.importFiles(.success([first, second]))
        XCTAssertEqual(model.pendingVideos.count, 1)
        XCTAssertEqual(model.sourceFileName, first.lastPathComponent)
        model.startConversion()
        for _ in 0..<200 where model.isConverting {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let output = try XCTUnwrap(model.conversionResult?.processedURL)
        await model.nextVideo()
        XCTAssertEqual(model.conversionResult?.processedURL, output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(model.pendingVideos.count, 1)
        await model.nextVideo(discardUnsaved: true)
        XCTAssertEqual(model.sourceFileName, "second.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(model.pendingVideos.isEmpty)
        XCTAssertFalse(model.isCompleted)
    }

    @MainActor
    func testInvalidVideoCannotStart() async {
        let model = ConvertViewModel(historyStorage: historyStore, photoLibrary: mockLibrary)
        await model.importFiles(.success([createTestVideoFile()]))
        XCTAssertTrue(model.showErrorAlert)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.selectedVideoURL)
        model.startConversion()
        XCTAssertFalse(model.isConverting)
    }

    @MainActor
    func testGoalSelectionAndPresetAutoResolution() async throws {
        let model = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            appSettings: AppSettings(defaultCompressionStrength: .medium, defaultVideoMode: .reduceSize)
        )
        defer { model.resetSelection() }

        XCTAssertEqual(model.processingGoal, .compress)
        XCTAssertEqual(model.effectiveResolution, .fullHD)

        model.selectedStrength = .low
        XCTAssertEqual(model.effectiveResolution, .original)

        model.selectedStrength = .high
        XCTAssertEqual(model.effectiveResolution, .hd)

        let file = createTestVideoFile(named: "preset_hd.mov", byteCount: 60_000)
        try await model.loadVideo(from: file)
        model.startConversion()
        for _ in 0..<200 where model.isConverting {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.isCompleted)
        XCTAssertEqual(mockProcessor.lastSettings?.resolution, .hd)
        XCTAssertEqual(mockProcessor.lastMode, .reduceSize)
        XCTAssertEqual(mockProcessor.lastStrength, .high)

        model.applyGoal(.compatibility)
        XCTAssertEqual(model.processingGoal, .compatibility)
        XCTAssertEqual(model.selectedMode, .improveCompatibility)
        XCTAssertFalse(model.optionCompress)
        XCTAssertTrue(model.optionUniversalMP4)
        XCTAssertEqual(model.effectiveResolution, .original)
    }

    @MainActor
    func testManualResolutionOverridesAutoPresetAndUpdatesCanKeepHDR() {
        let model = ConvertViewModel(
            videoProcessor: mockProcessor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            appSettings: AppSettings(defaultCompressionStrength: .medium, defaultVideoMode: .reduceSize)
        )

        // Medium preset auto-caps to Full HD, so HDR cannot be kept without overriding resolution to original
        XCTAssertEqual(model.effectiveResolution, .fullHD)
        XCTAssertFalse(model.canKeepHDR)

        model.setManualResolution(.original)
        XCTAssertTrue(model.hasUserCustomizedResolution)
        XCTAssertEqual(model.effectiveResolution, .original)
        XCTAssertTrue(model.canKeepHDR)

        model.setManualResolution(.compact)
        XCTAssertEqual(model.effectiveResolution, .compact)
        XCTAssertFalse(model.canKeepHDR)

        model.setManualResolution(nil)
        XCTAssertFalse(model.hasUserCustomizedResolution)
        XCTAssertEqual(model.effectiveResolution, .fullHD)
    }
}
