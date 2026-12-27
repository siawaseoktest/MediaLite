//
//  ConvertViewModel.swift
//  MediaLite
//
//  Created for MediaLite Milestone 5.
//  ViewModel managing video selection, AVAsset inspection, mode selection,
//  live conversion progress, cancellation, AVPlayer preview, and library export.
//

import SwiftUI
import PhotosUI
import AVKit
import UniformTypeIdentifiers

// MARK: - MovieTransferable

public struct MovieTransferable: Transferable {
    public let url: URL
    
    let name: String
    public init(url: URL, name: String? = nil) {
        self.name = name ?? url.lastPathComponent
        self.url = url
    }
    
    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let item = try await MediaFileImporter.load(received.file, photo: false, files: .shared)
            guard let url = item.url else { throw MediaFileImporter.Failure.movie }
            return MovieTransferable(url: url, name: item.suggestedFileName)
        }
    }
}

// MARK: - ConvertViewModel

@MainActor
public final class ConvertViewModel: ObservableObject {
    // MARK: - Dependencies
    private let videoProcessor: VideoProcessorProtocol
    private let historyStorage: HistoryStorageProtocol
    private let photoLibrary: PhotoLibraryProtocol
    private let tempFileManager: TempFileManager
    private let settingsOverride: AppSettings?
    @Published private(set) var isSaving = false
    
    // MARK: - Selection & Inspection
    @Published private(set) var pendingVideos: [MediaItem] = []
    @Published private(set) var isImporting = false

    private var loadingTask: Task<Void, Never>?
    private var generation = UUID()
    private var inspectionID = UUID()
    @Published private(set) var importProgress = 0.0

    func beginImport(_ result: Result<[URL], Error>) {
        loadingTask?.cancel()
        loadingTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.importFiles(result)
        }
    }

    func cancelLoading() {
        generation = UUID()
        loadingTask?.cancel()
        loadingTask = nil
        isImporting = false
        isLoadingVideo = false
        selectedPickerItem = nil
    }

    func importFiles(_ result: Result<[URL], Error>) async {
        let session = UUID()
        generation = session
        importProgress = 0
        isImporting = true
        defer { if session == generation { isImporting = false } }
        var failures: [String] = []
        do {
            let urls = try result.get()
            for (index, url) in urls.enumerated() {
                guard session == generation, !Task.isCancelled else { return }
                importProgress = Double(index) / Double(urls.count)
                do {
                    let item = try await MediaFileImporter.load(url, photo: false, files: tempFileManager)
                    guard session == generation, !Task.isCancelled else {
                        if let local = item.url { try? tempFileManager.cleanupTempFile(at: local) }
                        return
                    }
                    if selectedVideoURL == nil, let local = item.url {
                        do { try await loadVideo(from: local) }
                        catch {
                            try? tempFileManager.cleanupTempFile(at: local)
                            throw error
                        }
                        sourceFileName = item.suggestedFileName
                    } else {
                        pendingVideos.append(item)
                    }
                } catch {
                    failures.append(url.lastPathComponent + " — " + error.localizedDescription)
                }
            }
        } catch {
            failures.append(error.localizedDescription)
        }
        guard session == generation, !Task.isCancelled else { return }
        if !failures.isEmpty {
            errorMessage = ([String(localized: "Cannot read this format")] + failures).joined(separator: "\n")
            showErrorAlert = true
        }
    }

    @Published public var encoding = EncodingSettings()
    @Published public var selectedPickerItem: PhotosPickerItem? = nil {
        didSet {
            if let item = selectedPickerItem {
                loadingTask?.cancel()
                loadingTask = Task { [weak self] in
                    guard let self = self, !Task.isCancelled else { return }
                    await self.loadSelectedPickerItem(item)
                }
            }
        }
    }
    @Published public var selectedVideoURL: URL? = nil
    @Published public var sourceFileName: String = ""
    @Published public var sourceFileSize: Int64 = 0
    @Published public var videoMetadata: VideoMetadata? = nil
    @Published public var isLoadingVideo: Bool = false
    
    // MARK: - Configuration
    @Published public var selectedMode: VideoProcessingMode
    @Published public var selectedStrength: CompressionStrength
    @Published public var hasUserCustomizedResolution: Bool = false
    @Published public var optionCompress: Bool = true
    @Published public var optionUniversalMP4: Bool = true
    @Published public var optionToneMapping: Bool = true
    public var hasUserCustomizedMode: Bool = false

    /// High-level two-option user goal synced with `selectedMode`.
    public var processingGoal: ProcessingGoal {
        get {
            selectedMode == .improveCompatibility ? .compatibility : .compress
        }
        set {
            applyGoal(newValue)
        }
    }

    /// Switches between size reduction and universal MP4 compatibility goals.
    public func applyGoal(_ goal: ProcessingGoal) {
        switch goal {
        case .compress:
            applyModeSelection(.reduceSize)
        case .compatibility:
            applyModeSelection(.improveCompatibility)
        }
    }

    /// Sets a manual resolution limit (`nil` restores automatic preset-based resolution).
    public func setManualResolution(_ resolution: ResolutionLimit?) {
        if let resolution {
            hasUserCustomizedResolution = true
            encoding.resolution = resolution
        } else {
            hasUserCustomizedResolution = false
            encoding.resolution = .original
        }
    }

    /// Resolves the effective resolution considering manual override vs. preset auto-sizing.
    public var effectiveResolution: ResolutionLimit {
        if hasUserCustomizedResolution || encoding.resolution != .original {
            return encoding.resolution
        }
        guard processingGoal == .compress else {
            return .original
        }
        return selectedStrength.recommendedVideoResolution
    }
    
    /// Returns true if a video is currently selected and contains HDR content.
    public var isHDRVideo: Bool {
        selectedVideoURL != nil && (videoMetadata?.isHDR == true)
    }
    
    var canKeepHDR: Bool {
        selectedMode == .reduceSize && encoding.codec != .h264 && effectiveResolution == .original
    }

    // MARK: - Live Progress
    @Published public var isConverting: Bool = false
    @Published public var conversionProgress: Double = 0.0
    @Published public var progressDescription: String = ""
    
    // MARK: - Results & Player
    @Published public var conversionResult: VideoProcessingResult? = nil
    @Published public var isCompleted: Bool = false
    @Published public var isSavedToLibrary: Bool = false
    @Published public var avPlayer: AVPlayer? = nil
    
    // MARK: - Errors & Alerts
    @Published public var errorMessage: String? = nil
    @Published public var showErrorAlert: Bool = false
    @Published public var saveSuccessMessage: String? = nil
    
    private var historyID: UUID?
    private var activeProcessingTask: Task<VideoProcessingResult, Error>? = nil
    private var progressDrainTask: Task<Void, Never>? = nil
    private var completionTask: Task<Void, Never>? = nil
    
    // MARK: - Initialization
    public init(
        videoProcessor: VideoProcessorProtocol = VideoProcessorService(),
        historyStorage: HistoryStorageProtocol = HistoryStorageService.shared,
        photoLibrary: PhotoLibraryProtocol = PhotoLibraryService(),
        tempFileManager: TempFileManager = .shared,
        appSettings: AppSettings? = nil
    ) {
        self.videoProcessor = videoProcessor
        self.historyStorage = historyStorage
        self.photoLibrary = photoLibrary
        self.tempFileManager = tempFileManager
        self.settingsOverride = appSettings
        let appSettings = appSettings ?? .load()
        self.selectedMode = appSettings.defaultVideoMode
        self.selectedStrength = appSettings.defaultCompressionStrength
        
        switch appSettings.defaultVideoMode {
        case .reduceSize:
            self.optionCompress = true
            self.optionUniversalMP4 = false
            self.optionToneMapping = false
        case .improveCompatibility:
            self.optionCompress = false
            self.optionUniversalMP4 = true
            self.optionToneMapping = true
        case .compressAndConvert:
            self.optionCompress = true
            self.optionUniversalMP4 = true
            self.optionToneMapping = true
        }
    }
    
    // MARK: - Multi-Option Toggle Controls (Enforcing At Least One Active)
    
    public func toggleOptionCompress() {
        if optionCompress {
            guard optionUniversalMP4 || optionToneMapping else { return }
            optionCompress = false
        } else {
            optionCompress = true
        }
        hasUserCustomizedMode = true
        updateModeFromOptions()
    }
    
    public func toggleOptionUniversalMP4() {
        if optionUniversalMP4 {
            guard optionCompress || optionToneMapping else { return }
            optionUniversalMP4 = false
        } else {
            optionUniversalMP4 = true
        }
        hasUserCustomizedMode = true
        updateModeFromOptions()
    }
    
    public func toggleOptionToneMapping() {
        if optionToneMapping {
            guard optionCompress || optionUniversalMP4 else { return }
            optionToneMapping = false
        } else {
            optionToneMapping = true
        }
        hasUserCustomizedMode = true
        updateModeFromOptions()
    }
    
    private func updateModeFromOptions() {
        if optionCompress && optionUniversalMP4 {
            selectedMode = .compressAndConvert
        } else if optionUniversalMP4 {
            selectedMode = .improveCompatibility
        } else if optionCompress {
            selectedMode = .reduceSize
        } else {
            selectedMode = .improveCompatibility
        }
    }
    
    public func applyModeSelection(_ mode: VideoProcessingMode) {
        selectedMode = mode
        hasUserCustomizedMode = true
        switch mode {
        case .reduceSize:
            optionCompress = true
            optionUniversalMP4 = false
            optionToneMapping = false
        case .improveCompatibility:
            optionCompress = false
            optionUniversalMP4 = true
            optionToneMapping = true
        case .compressAndConvert:
            optionCompress = true
            optionUniversalMP4 = true
            optionToneMapping = true
        }
    }
    
    /// Synchronizes mode & strength with current settings if idle and not explicitly overridden.
    public func syncWithDefaultSettingsIfIdle() {
        guard !hasUserCustomizedMode && !isConverting && !isCompleted && selectedVideoURL == nil else { return }
        let currentSettings = AppSettings.load()
        applyModeSelection(currentSettings.defaultVideoMode)
        self.selectedStrength = currentSettings.defaultCompressionStrength
        if !isHDRVideo {
            self.optionToneMapping = false
        }
        hasUserCustomizedMode = false
    }
    
    // MARK: - Video Loading & Inspection
    
    public func loadSelectedPickerItem(_ item: PhotosPickerItem) async {
        let session = UUID()
        generation = session
        isLoadingVideo = true
        defer { if session == generation { isLoadingVideo = false } }
        do {
            guard let movie = try await item.loadTransferable(type: MovieTransferable.self) else {
                throw MediaFileImporter.Failure.movie
            }
            do {
                guard generation == session, !Task.isCancelled else { throw CancellationError() }
                try await loadVideo(from: movie.url)
                sourceFileName = movie.name
            } catch {
                try? TempFileManager.shared.cleanupTempFile(at: movie.url)
                throw error
            }
        } catch {
            guard generation == session, !Task.isCancelled else { return }
            selectedPickerItem = nil
            errorMessage = error.localizedDescription
            showErrorAlert = true
        }
    }

    public func loadVideo(from fileURL: URL) async throws {
        let session = generation
        let inspection = UUID()
        inspectionID = inspection
        let metadata: VideoMetadata
        if let service = videoProcessor as? VideoProcessorService {
            do {
                metadata = try await service.inspectVideo(at: fileURL)
            } catch {
                guard session == generation, inspectionID == inspection, !Task.isCancelled else { throw CancellationError() }
                errorMessage = error.localizedDescription
                showErrorAlert = true
                throw error
            }
        } else {
            // Default metadata fallback when mock is used
            let asset = AVURLAsset(url: fileURL)
            let durationSeconds = (try? await asset.load(.duration).seconds) ?? 0.0
            metadata = VideoMetadata(
                duration: durationSeconds,
                naturalSize: CGSize(width: 1920, height: 1080),
                preferredTransform: .identity,
                isHDR: false,
                hasAudio: true,
                codec: "avc1"
            )
        }
        
        guard session == generation, inspectionID == inspection, !Task.isCancelled else { throw CancellationError() }
        selectedVideoURL = fileURL
        sourceFileName = fileURL.lastPathComponent
        sourceFileSize = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        videoMetadata = metadata
        if metadata.isHDR {
            if selectedMode != .reduceSize {
                self.optionToneMapping = true
            }
        } else {
            self.optionToneMapping = false
        }
    }
    
    // MARK: - Conversion
    
    public func startConversion() {
        guard let sourceURL = selectedVideoURL, videoMetadata != nil, !isConverting, !isSaving, !isCompleted, !isLoadingVideo, !isImporting else { return }
        var options = encoding
        options.resolution = effectiveResolution
        if !optionCompress || selectedMode == .improveCompatibility { options.targetBytes = nil }
        options.toneMapHDR = optionToneMapping || !canKeepHDR
        if let info = videoMetadata {
            do {
                _ = try options.audioBudget(seconds: info.duration, hasAudio: info.hasAudio,
                                            preferred: optionCompress ? selectedStrength.audioRate : 192_000)
            } catch {
                errorMessage = error.localizedDescription
                showErrorAlert = true
                return
            }
        }
        let autoSave = (settingsOverride ?? .load()).autoSaveToLibrary
        isSavedToLibrary = false
        
        isConverting = true
        isCompleted = false
        conversionProgress = 0.0
        progressDescription = "Preparing conversion..."
        conversionResult = nil
        avPlayer = nil
        
        let preserveMOV = encoding.codec == .automatic && selectedMode == .reduceSize && sourceURL.pathExtension.lowercased() == "mov"
        let destinationExt = preserveMOV ? "mov" : "mp4"
        let destinationURL = tempFileManager.reserve(extension: destinationExt, originalName: sourceFileName)
        
        let (stream, task) = videoProcessor.configured(with: options).processVideo(
            at: sourceURL,
            mode: selectedMode,
            strength: selectedStrength,
            destinationURL: destinationURL
        )
        
        activeProcessingTask = task
        
        // Progress drain task
        progressDrainTask = Task { [weak self] in
            for await update in stream {
                guard let self = self, !Task.isCancelled else { break }
                self.conversionProgress = update.fractionCompleted
                self.progressDescription = update.description
            }
        }
        
        // Completion task
        completionTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let result = try await task.value
                guard !Task.isCancelled else {
                    try? self.tempFileManager.cleanupTempFile(at: destinationURL)
                    return
                }
                // History log
                let historyItem = CompressionHistoryItem(
                    fileName: self.sourceFileName,
                    mediaType: "video",
                    sourceFormat: sourceURL.pathExtension.uppercased(),
                    targetFormat: result.processedURL.pathExtension.uppercased(),
                    originalByteSize: result.originalSize,
                    compressedByteSize: result.processedSize,
                    compressionStrength: self.selectedStrength,
                    durationSeconds: result.duration,
                    isSavedToLibrary: false
                )
                do {
                    try await self.historyStorage.addItem(historyItem)
                } catch {
                    if !Task.isCancelled {
                        self.errorMessage = error.localizedDescription
                        self.showErrorAlert = true
                    }
                }
                guard !Task.isCancelled else {
                    try? self.tempFileManager.cleanupTempFile(at: destinationURL)
                    return
                }
                self.historyID = historyItem.id
                self.progressDrainTask?.cancel()
                self.conversionResult = result
                self.conversionProgress = 1
                self.progressDescription = "Complete"
                self.avPlayer = AVPlayer(url: result.processedURL)
                self.isConverting = false
                self.isCompleted = true
                if autoSave { await self.saveToPhotoLibrary() }
            } catch {
                try? self.tempFileManager.cleanupTempFile(at: destinationURL)
                if !Task.isCancelled && !(error is CancellationError) && (error as? VideoProcessingError) != .cancelled && (error as? VideoProcessingError) != .exportCancelled {
                    self.errorMessage = "Video conversion failed: \(error.localizedDescription)"
                    self.showErrorAlert = true
                }
            }
            if !Task.isCancelled {
                self.isConverting = false
            }
        }
    }
    
    public func cancelConversion() {
        activeProcessingTask?.cancel()
        activeProcessingTask = nil
        progressDrainTask?.cancel()
        progressDrainTask = nil
        completionTask?.cancel()
        completionTask = nil
        isConverting = false
        conversionProgress = 0.0
        progressDescription = "Cancelled"
    }
    
    public func saveToPhotoLibrary() async {
        guard let result = conversionResult, !isSaving, !isSavedToLibrary else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await photoLibrary.saveVideo(at: result.processedURL)
            self.isSavedToLibrary = true
            self.saveSuccessMessage = "Video saved to Photo Library"
        } catch {
            self.errorMessage = Formatters.localized("Video save failed") + "\n" + error.localizedDescription
            self.showErrorAlert = true
            return
        }
        if let historyID {
            do { try await historyStorage.markSaved(ids: [historyID]) }
            catch {
                errorMessage = error.localizedDescription
                showErrorAlert = true
            }
        }
    }

    func nextVideo(discardUnsaved: Bool = false) async {
        guard !isSaving, !isLoadingVideo, !isConverting, !isImporting,
              discardUnsaved || conversionResult == nil || isSavedToLibrary,
              !pendingVideos.isEmpty else { return }
        let next = pendingVideos.removeFirst()
        let rest = pendingVideos
        pendingVideos = []
        resetSelection()
        pendingVideos = rest
        let session = generation
        isLoadingVideo = true
        defer { if session == generation { isLoadingVideo = false } }
        if let url = next.url {
            do {
                try await loadVideo(from: url)
                sourceFileName = next.suggestedFileName
            } catch {
                try? tempFileManager.cleanupTempFile(at: url)
                guard session == generation else { return }
                errorMessage = error.localizedDescription
                showErrorAlert = true
            }
        }
    }

    public func resetSelection() {
        guard !isSaving else { return }
        cancelLoading()
        historyID = nil
        saveSuccessMessage = nil
        for item in pendingVideos {
            if let url = item.url { try? tempFileManager.cleanupTempFile(at: url) }
        }
        pendingVideos = []
        cancelConversion()
        if let url = selectedVideoURL {
            try? tempFileManager.cleanupTempFile(at: url)
        }
        if let result = conversionResult {
            try? tempFileManager.cleanupTempFile(at: result.processedURL)
        }
        
        selectedPickerItem = nil
        selectedVideoURL = nil
        sourceFileName = ""
        sourceFileSize = 0
        videoMetadata = nil
        conversionResult = nil
        avPlayer = nil
        isCompleted = false
        isSavedToLibrary = false
        conversionProgress = 0.0
        progressDescription = ""
        errorMessage = nil
        showErrorAlert = false
        optionToneMapping = false
    }
}
