//
//  CompressViewModelTests.swift
//  MediaLiteTests
//
//  Unit tests for CompressViewModel covering item addition/removal,
//  batch compression execution, cancellation, aggregates calculation,
//  history logging, and photo library export.
//

import XCTest
import UniformTypeIdentifiers
import Photos
@testable import MediaLite

// MARK: - Test Mocks

private final class MockPhotoCompressor: PhotoCompressorProtocol, @unchecked Sendable {
    var shouldFail: Bool = false
    var failingSource: URL?
    var compressedSizeMultiplier: Double = 0.5
    private(set) var compressedCallCount: Int = 0
    private(set) var lastSettings: EncodingSettings?
    private(set) var lastStrength: CompressionStrength?

    func configured(with settings: EncodingSettings) -> any PhotoCompressorProtocol {
        lastSettings = settings
        return self
    }

    func compressPhoto(
        at sourceURL: URL,
        strength: CompressionStrength,
        destinationURL: URL
    ) async throws -> PhotoCompressionResult {
        compressedCallCount += 1
        lastStrength = strength
        if shouldFail || sourceURL == failingSource {
            throw PhotoCompressionError.compressionFailed("Mock failure triggered")
        }

        let origSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 1_000_000
        let compSize = Int64(Double(origSize) * compressedSizeMultiplier)

        // Write small dummy payload to destinationURL
        let dummyData = Data(repeating: 0xAA, count: max(1, Int(compSize)))
        try dummyData.write(to: destinationURL)

        return PhotoCompressionResult(
            originalURL: sourceURL,
            compressedURL: destinationURL,
            originalSize: origSize,
            compressedSize: compSize,
            format: .jpeg
        )
    }
}

private final class MockPhotoLibrary: PhotoLibraryProtocol, @unchecked Sendable {
    var authorizationStatus: PHAuthorizationStatus = .authorized
    var failedAttempts: Set<Int> = []
    var attempts: [URL] = []
    var saveImageCallCount: Int = 0
    var saveVideoCallCount: Int = 0
    var shouldFail: Bool = false

    func checkAuthorizationStatus() -> PHAuthorizationStatus {
        authorizationStatus
    }

    func requestAuthorization() async -> PHAuthorizationStatus {
        authorizationStatus
    }

    func saveImage(at fileURL: URL) async throws -> String {
        attempts.append(fileURL)
        if shouldFail {
            throw PhotoLibraryError.saveFailed("Mock photo library save error")
        }
        if failedAttempts.contains(attempts.count) { throw CocoaError(.fileWriteOutOfSpace) }
        saveImageCallCount += 1
        return "asset-image-\(saveImageCallCount)"
    }

    func saveVideo(at fileURL: URL) async throws -> String {
        if shouldFail {
            throw PhotoLibraryError.saveFailed("Mock photo library video save error")
        }
        saveVideoCallCount += 1
        return "asset-video-\(saveVideoCallCount)"
    }
}

// MARK: - CompressViewModelTests

final class CompressViewModelTests: XCTestCase {

    private var tempDirectoryURL: URL!
    private var historyFileURL: URL!
    private var historyStore: HistoryStorageService!
    private var mockCompressor: MockPhotoCompressor!
    private var mockLibrary: MockPhotoLibrary!

    override func setUp() {
        super.setUp()
        let uniqueID = UUID().uuidString
        tempDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("com.medialite.tests.compressvm.\(uniqueID)")
        try? FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
        historyFileURL = tempDirectoryURL.appendingPathComponent("history.json")
        historyStore = HistoryStorageService(storageURL: historyFileURL)
        mockCompressor = MockPhotoCompressor()
        mockLibrary = MockPhotoLibrary()
    }

    override func tearDown() {
        if let tempDirectoryURL = tempDirectoryURL {
            try? FileManager.default.removeItem(at: tempDirectoryURL)
        }
        tempDirectoryURL = nil
        historyFileURL = nil
        historyStore = nil
        mockCompressor = nil
        mockLibrary = nil
        super.tearDown()
    }

    private func createTestFile(named name: String, byteCount: Int = 10_000) -> URL {
        let fileURL = tempDirectoryURL.appendingPathComponent(name)
        let data = Data(repeating: 0x55, count: byteCount)
        try? data.write(to: fileURL)
        return fileURL
    }

    @MainActor
    func testCompressViewModelInitialState() {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        XCTAssertTrue(viewModel.selectedItems.isEmpty)
        XCTAssertTrue(viewModel.compressionResults.isEmpty)
        XCTAssertFalse(viewModel.isProcessing)
        XCTAssertFalse(viewModel.isCompleted)
        XCTAssertFalse(viewModel.isSavedToLibrary)
        XCTAssertEqual(viewModel.overallProgress, 0.0)
        XCTAssertEqual(viewModel.currentProcessingIndex, 0)
        XCTAssertNil(viewModel.errorMessage)
    }

    @MainActor
    func testCompressViewModelAddAndRemoveMediaItem() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file1 = createTestFile(named: "photo1.jpg", byteCount: 20_000)
        let file2 = createTestFile(named: "photo2.png", byteCount: 40_000)

        await viewModel.addMediaItem(at: file1, originalFormat: .jpeg)
        await viewModel.addMediaItem(at: file2, originalFormat: .png)

        XCTAssertEqual(viewModel.selectedItems.count, 2)
        XCTAssertEqual(viewModel.selectedItems[0].byteSize, 20_000)
        XCTAssertEqual(viewModel.selectedItems[1].byteSize, 40_000)

        viewModel.removeItem(at: 0)
        XCTAssertEqual(viewModel.selectedItems.count, 1)
        XCTAssertEqual(viewModel.selectedItems[0].suggestedFileName, "photo2.png")
    }

    @MainActor
    func testCompressViewModelClearSelection() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file1 = createTestFile(named: "photo1.jpg", byteCount: 15_000)
        await viewModel.addMediaItem(at: file1, originalFormat: .jpeg)
        XCTAssertEqual(viewModel.selectedItems.count, 1)

        viewModel.clearSelection()
        XCTAssertTrue(viewModel.selectedItems.isEmpty)
        XCTAssertEqual(viewModel.overallProgress, 0.0)
        XCTAssertFalse(viewModel.isProcessing)
    }

    @MainActor
    func testCompressViewModelBatchCompressionSuccess() async throws {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file1 = createTestFile(named: "img1.jpg", byteCount: 100_000)
        let file2 = createTestFile(named: "img2.jpg", byteCount: 200_000)

        await viewModel.addMediaItem(at: file1, originalFormat: .jpeg)
        await viewModel.addMediaItem(at: file2, originalFormat: .jpeg)

        viewModel.startCompression()

        // Wait for batch completion
        var attempts = 0
        while !viewModel.isCompleted && attempts < 50 {
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
            attempts += 1
        }

        XCTAssertTrue(viewModel.isCompleted)
        XCTAssertFalse(viewModel.isProcessing)
        XCTAssertEqual(viewModel.compressionResults.count, 2)
        XCTAssertEqual(mockCompressor.compressedCallCount, 2)

        // Verify math: 0.5 multiplier means 50% savings
        XCTAssertEqual(viewModel.totalOriginalSize, 300_000)
        XCTAssertEqual(viewModel.totalCompressedSize, 150_000)
        XCTAssertEqual(viewModel.totalSavedBytes, 150_000)
        XCTAssertEqual(viewModel.totalReductionPercentage, 50.0, accuracy: 0.1)

        // Verify history was saved
        let historyItems = try await historyStore.loadHistory()
        XCTAssertEqual(historyItems.count, 2)
    }

    @MainActor
    func testCompressViewModelCancellation() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let file = createTestFile(named: "large.jpg", byteCount: 500_000)
        await viewModel.addMediaItem(at: file, originalFormat: .jpeg)

        viewModel.startCompression()
        viewModel.cancelCompression()

        XCTAssertFalse(viewModel.isProcessing)
    }

    @MainActor
    func testCompressViewModelSaveAllToLibrary() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let dest1 = createTestFile(named: "dest1.jpg", byteCount: 5_000)
        let dest2 = createTestFile(named: "dest2.jpg", byteCount: 8_000)

        viewModel.compressionResults = [
            PhotoCompressionResult(originalURL: dest1, compressedURL: dest1, originalSize: 10_000, compressedSize: 5_000, format: .jpeg),
            PhotoCompressionResult(originalURL: dest2, compressedURL: dest2, originalSize: 16_000, compressedSize: 8_000, format: .jpeg)
        ]

        await viewModel.saveAllToLibrary()

        XCTAssertTrue(viewModel.isSavedToLibrary)
        XCTAssertEqual(mockLibrary.saveImageCallCount, 2)
        XCTAssertNotNil(viewModel.saveSuccessMessage)
    }

    @MainActor
    func testCompressViewModelInferredFormatDetection() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )
        let file1 = createTestFile(named: "magic_jpeg.dat", byteCount: 1_000)
        let jpegMagic = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        await viewModel.addMediaItem(at: file1, originalFormat: nil, data: jpegMagic)

        let file2 = createTestFile(named: "magic_png.dat", byteCount: 1_000)
        let pngMagic = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        await viewModel.addMediaItem(at: file2, originalFormat: nil, data: pngMagic)

        XCTAssertEqual(viewModel.selectedItems.count, 2)
        XCTAssertEqual(viewModel.selectedItems[0].format, .jpeg)
        XCTAssertEqual(viewModel.selectedItems[1].format, .png)
    }

    @MainActor
    func testCompressViewModelCancellationCleansTempFiles() async {
        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary
        )

        let tempFile = createTestFile(named: "to_cancel.jpg", byteCount: 10_000)
        viewModel.compressionResults = [
            PhotoCompressionResult(originalURL: tempFile, compressedURL: tempFile, originalSize: 10_000, compressedSize: 5_000, format: .jpeg)
        ]

        viewModel.cancelCompression()
        XCTAssertTrue(viewModel.compressionResults.isEmpty)
    }

    @MainActor
    func testRetryKeepsUnsavedOutputsUntilExplicitCancellation() async throws {
        let model = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            tempFileManager: TempFileManager(baseDirectory: tempDirectoryURL),
            appSettings: AppSettings(autoSaveToLibrary: false)
        )
        let first = createTestFile(named: "first.jpg")
        let second = createTestFile(named: "second.jpg")
        await model.addMediaItem(at: first, originalFormat: .jpeg)
        await model.addMediaItem(at: second, originalFormat: .jpeg)

        mockCompressor.failingSource = second
        model.startCompression()
        for _ in 0..<200 where model.isProcessing {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isProcessing)
        XCTAssertEqual(model.compressionResults.count, 1)
        let originalOutput = try XCTUnwrap(model.compressionResults.first?.compressedURL)

        model.syncWithDefaultSettingsIfIdle()
        mockCompressor.failingSource = nil
        model.startCompression()
        for _ in 0..<200 where model.isProcessing {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isProcessing)
        XCTAssertEqual(mockCompressor.compressedCallCount, 3)
        let outputs = model.compressionResults.map(\.compressedURL)
        XCTAssertEqual(outputs.count, 2)
        XCTAssertTrue(outputs.contains(originalOutput))
        for url in outputs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }

        model.cancelCompression()
        XCTAssertTrue(model.compressionResults.isEmpty)
        XCTAssertTrue(model.resultItems.isEmpty)
        XCTAssertFalse(model.isCompleted)
        XCTAssertEqual(model.selectedItems.count, 2)
        for url in outputs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        for url in [first, second] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @MainActor
    func testCompressViewModelSyncWithDefaultSettings() {
        let testDefaults = UserDefaults(suiteName: "com.medialite.tests.compressviewmodel")!
        testDefaults.removePersistentDomain(forName: "com.medialite.tests.compressviewmodel")
        
        var customSettings = AppSettings()
        customSettings.defaultCompressionStrength = .high
        customSettings.save(to: testDefaults)

        let viewModel = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            appSettings: customSettings
        )

        XCTAssertEqual(viewModel.selectedQuality, .high)
    }
}

extension CompressViewModelTests {
    @MainActor
    func testPartialAutoSaveRetriesOnlyFailedOutputs() async throws {
        mockLibrary.failedAttempts = [1, 5, 10]
        let model = CompressViewModel(compressor: mockCompressor, historyStorage: historyStore,
                                      photoLibrary: mockLibrary, appSettings: AppSettings(autoSaveToLibrary: true))
        defer { model.clearSelection() }
        for index in 1...10 {
            await model.addMediaItem(at: createTestFile(named: "\(index).jpg", byteCount: 1024), originalFormat: .jpeg)
        }
        model.startCompression()
        for _ in 0..<200 where model.isProcessing || model.isSaving {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isSavedToLibrary)
        XCTAssertTrue(model.showErrorAlert)
        XCTAssertEqual(model.savedURLs.count, 7)
        let partial = try await historyStore.loadHistory()
        XCTAssertEqual(partial.filter(\.isSavedToLibrary).count, 7)
        let missing = Set(mockLibrary.attempts).subtracting(model.savedURLs)
        await model.saveAllToLibrary()
        XCTAssertTrue(model.isSavedToLibrary)
        XCTAssertEqual(mockLibrary.attempts.count, 13)
        XCTAssertEqual(Set(mockLibrary.attempts.suffix(3)), missing)
        let complete = try await historyStore.loadHistory()
        XCTAssertEqual(complete.filter(\.isSavedToLibrary).count, 10)
    }
}

extension CompressViewModelTests {
    @MainActor
    func testDeniedAutoSaveNeverClaimsSuccess() async throws {
        let library = PhotoLibraryService(statusProvider: { .denied })
        let model = CompressViewModel(compressor: mockCompressor, historyStorage: historyStore,
                                      photoLibrary: library, appSettings: AppSettings(autoSaveToLibrary: true))
        defer { model.clearSelection() }
        await model.addMediaItem(at: createTestFile(named: "denied.jpg", byteCount: 512), originalFormat: .jpeg)
        model.startCompression()
        for _ in 0..<200 where model.isProcessing || model.isSaving {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.isCompleted)
        XCTAssertTrue(model.showErrorAlert)
        XCTAssertFalse(model.isSavedToLibrary)
        XCTAssertNil(model.saveSuccessMessage)
        let history = try await historyStore.loadHistory()
        XCTAssertEqual(history.first?.isSavedToLibrary, false)
        let result = try XCTUnwrap(model.compressionResults.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.compressedURL.path))
    }

    @MainActor
    func testGoalSelectionAndCompatibilityModeUsesHighQualityJPEG() async throws {
        let model = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            tempFileManager: TempFileManager(baseDirectory: tempDirectoryURL),
            appSettings: AppSettings(defaultCompressionStrength: .high, autoSaveToLibrary: false)
        )
        defer { model.clearSelection() }

        XCTAssertEqual(model.processingGoal, .compress)
        XCTAssertEqual(model.effectivePhotoFormat, .automatic)
        XCTAssertEqual(model.effectiveResolution, .fullHD)
        XCTAssertEqual(model.effectiveCompressionStrength, .high)

        model.applyGoal(.compatibility)
        XCTAssertEqual(model.processingGoal, .compatibility)
        XCTAssertEqual(model.effectivePhotoFormat, .jpeg)
        XCTAssertEqual(model.effectiveResolution, .original)
        XCTAssertEqual(model.effectiveCompressionStrength, .low)

        let source = createTestFile(named: "compat.heic", byteCount: 20_000)
        await model.addMediaItem(at: source, originalFormat: .heic)
        model.startCompression()
        for _ in 0..<200 where model.isProcessing {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(model.isCompleted)
        XCTAssertEqual(mockCompressor.lastSettings?.photoFormat, .jpeg)
        XCTAssertEqual(mockCompressor.lastSettings?.resolution, .original)
        XCTAssertEqual(mockCompressor.lastStrength, .low)

        model.applyGoal(.compress)
        XCTAssertEqual(model.effectivePhotoFormat, .automatic)
        XCTAssertEqual(model.effectiveCompressionStrength, .high)
    }

    @MainActor
    func testManualAdvancedSettingsOverridePresetDefaults() {
        let model = CompressViewModel(
            compressor: mockCompressor,
            historyStorage: historyStore,
            photoLibrary: mockLibrary,
            appSettings: AppSettings(defaultCompressionStrength: .high, preserveMetadata: true)
        )

        XCTAssertEqual(model.effectiveResolution, .fullHD)

        model.setManualResolution(.hd)
        XCTAssertTrue(model.hasUserCustomizedResolution)
        XCTAssertEqual(model.effectiveResolution, .hd)

        model.setManualResolution(nil)
        XCTAssertFalse(model.hasUserCustomizedResolution)
        XCTAssertEqual(model.effectiveResolution, .fullHD)

        model.applyGoal(.compatibility)
        XCTAssertEqual(model.effectivePhotoFormat, .jpeg)
        model.setManualPhotoFormat(.heic)
        XCTAssertEqual(model.effectivePhotoFormat, .heic)

        model.encoding.targetBytes = 2_000_000
        model.encoding.keepMetadata = false
        model.encoding.keepLocation = false
        let resolved = model.effectiveEncoding()
        XCTAssertEqual(resolved.targetBytes, 2_000_000)
        XCTAssertFalse(resolved.keepMetadata)
        XCTAssertFalse(resolved.keepLocation)
    }
}
