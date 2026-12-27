//
//  CompressViewModel.swift
//  MediaLite
//
//  Created for MediaLite Milestone 5.
//  ViewModel managing photo multi-selection, compression settings,
//  sequential batch compression, cancellation, history logging, and library export.
//

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

private struct PickerPhoto: Transferable {
    let item: MediaItem
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let item = try await MediaFileImporter.load(received.file, photo: true, files: .shared)
            return PickerPhoto(item: item)
        }
    }
}

@MainActor
public final class CompressViewModel: ObservableObject {
    // MARK: - Dependencies
    private let compressor: PhotoCompressorProtocol
    private let historyStorage: HistoryStorageProtocol
    private let photoLibrary: PhotoLibraryProtocol
    private let tempFileManager: TempFileManager
    private let settingsOverride: AppSettings?
    @Published private(set) var isSaving = false
    
    // MARK: - Configuration & Selection
    @Published private(set) var isImporting = false

    private var loadingTask: Task<Void, Never>?
    private var generation = UUID()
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
        selectedPickerItems = []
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
                    let item = try await MediaFileImporter.load(url, photo: true, files: tempFileManager)
                    guard session == generation, !Task.isCancelled else {
                        if let local = item.url { try? tempFileManager.cleanupTempFile(at: local) }
                        return
                    }
                    selectedItems.append(item)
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
    @Published public var processingGoal: ProcessingGoal = .compress
    @Published public var selectedQuality: CompressionStrength
    @Published public var hasUserCustomizedResolution: Bool = false
    @Published public var hasUserCustomizedFormat: Bool = false
    @Published public var selectedPickerItems: [PhotosPickerItem] = [] {
        didSet {
            if !selectedPickerItems.isEmpty {
                loadingTask?.cancel()
                loadingTask = Task { [weak self] in
                    guard let self = self, !Task.isCancelled else { return }
                    await self.loadSelectedPickerItems(self.selectedPickerItems)
                }
            }
        }
    }
    @Published public var selectedItems: [MediaItem] = []
    
    // MARK: - Batch Progress
    @Published public var isProcessing: Bool = false
    @Published private(set) var batchCount = 0
    @Published public var overallProgress: Double = 0.0
    @Published public var currentProcessingIndex: Int = 0
    @Published public var currentProcessingFileName: String = ""
    
    // MARK: - Results
    @Published public var compressionResults: [PhotoCompressionResult] = []
    @Published public var isCompleted: Bool = false
    @Published public var isSavedToLibrary: Bool = false
    
    // MARK: - Errors & Alerts
    @Published public var errorMessage: String? = nil
    @Published public var showErrorAlert: Bool = false
    @Published public var saveSuccessMessage: String? = nil
    
    private var historyIDs: [URL: UUID] = [:]
    private(set) var resultItems: [URL: MediaItem] = [:]
    @Published private(set) var savedURLs: Set<URL> = []
    @Published private(set) var failedItems: [MediaItem] = []
    private var activeTask: Task<Void, Never>? = nil
    private var processedPickerItems: Set<PhotosPickerItem> = []
    private var pickerItemMap: [UUID: PhotosPickerItem] = [:]
    var metadataCustomized = false
    public var hasUserCustomizedQuality: Bool = false
    
    // MARK: - Initialization
    public init(
        compressor: PhotoCompressorProtocol = PhotoCompressorService(),
        historyStorage: HistoryStorageProtocol = HistoryStorageService.shared,
        photoLibrary: PhotoLibraryProtocol = PhotoLibraryService(),
        tempFileManager: TempFileManager = .shared,
        appSettings: AppSettings? = nil
    ) {
        self.compressor = compressor
        self.historyStorage = historyStorage
        self.photoLibrary = photoLibrary
        self.tempFileManager = tempFileManager
        self.settingsOverride = appSettings
        let appSettings = appSettings ?? .load()
        self.selectedQuality = appSettings.defaultCompressionStrength
        self.encoding.keepMetadata = appSettings.preserveMetadata
        self.encoding.keepLocation = false
    }
    
    /// Synchronizes quality with current settings if no active batch and not explicitly overridden.
    public func syncWithDefaultSettingsIfIdle() {
        if !metadataCustomized && !isProcessing && !isCompleted {
            encoding.keepMetadata = (settingsOverride ?? .load()).preserveMetadata
        }
        guard !hasUserCustomizedQuality && !isProcessing && !isCompleted && selectedItems.isEmpty else { return }
        let currentSettings = AppSettings.load()
        self.selectedQuality = currentSettings.defaultCompressionStrength
    }

    // MARK: - Goal & Effective Encoding Resolution

    /// Switches between size compression and universal JPEG compatibility modes.
    public func applyGoal(_ goal: ProcessingGoal) {
        processingGoal = goal
        hasUserCustomizedFormat = false
        encoding.photoFormat = (goal == .compatibility) ? .jpeg : .automatic
        if !hasUserCustomizedResolution {
            encoding.resolution = .original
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

    /// Sets an explicit output photo format from Advanced Settings.
    public func setManualPhotoFormat(_ format: EncodingSettings.PhotoFormat) {
        hasUserCustomizedFormat = true
        encoding.photoFormat = format
    }

    /// Effective output photo format considering goal selection and manual override.
    public var effectivePhotoFormat: EncodingSettings.PhotoFormat {
        if hasUserCustomizedFormat || encoding.photoFormat != .automatic {
            return encoding.photoFormat
        }
        return processingGoal == .compatibility ? .jpeg : .automatic
    }

    /// Effective resolution limit considering goal selection, preset, and manual override.
    public var effectiveResolution: ResolutionLimit {
        if hasUserCustomizedResolution || encoding.resolution != .original {
            return encoding.resolution
        }
        guard processingGoal == .compress else {
            return .original
        }
        return selectedQuality.recommendedPhotoResolution
    }

    /// Effective compression strength (compatibility mode prioritizes preserving visual quality).
    public var effectiveCompressionStrength: CompressionStrength {
        processingGoal == .compatibility ? .low : selectedQuality
    }

    /// Builds the resolved `EncodingSettings` passed into `PhotoCompressorProtocol`.
    public func effectiveEncoding() -> EncodingSettings {
        var resolved = encoding
        resolved.photoFormat = effectivePhotoFormat
        resolved.resolution = effectiveResolution
        return resolved
    }
    
    // MARK: - Computed Statistics
    
    public var totalOriginalSize: Int64 {
        compressionResults.reduce(Int64(0)) { $0 + $1.originalSize }
    }
    
    public var totalCompressedSize: Int64 {
        compressionResults.reduce(Int64(0)) { $0 + $1.compressedSize }
    }
    
    public var totalSavedBytes: Int64 {
        totalOriginalSize - totalCompressedSize
    }
    
    public var totalReductionPercentage: Double {
        guard totalOriginalSize > 0 else { return 0.0 }
        return (Double(totalSavedBytes) / Double(totalOriginalSize)) * 100.0
    }
    
    /// True if total compressed size is strictly larger than total original size.
    public var isSizeIncreased: Bool {
        totalCompressedSize > totalOriginalSize
    }
    
    // MARK: - Item Loading & Management
    
    public func loadSelectedPickerItems(_ items: [PhotosPickerItem]) async {
        let newItems = items.filter { !processedPickerItems.contains($0) }
        guard !newItems.isEmpty else { return }
        
        let session = UUID()
        generation = session
        isImporting = true
        importProgress = 0
        defer {
            if generation == session {
                isImporting = false
                selectedPickerItems = []
            }
        }
        for (index, item) in newItems.enumerated() {
            guard generation == session, !Task.isCancelled else { return }
            importProgress = Double(index) / Double(newItems.count)
            do {
                guard let loaded = try await item.loadTransferable(type: PickerPhoto.self) else {
                    throw MediaFileImporter.Failure.image
                }
                guard generation == session, !Task.isCancelled else {
                    if let url = loaded.item.url { try? TempFileManager.shared.cleanupTempFile(at: url) }
                    return
                }
                processedPickerItems.insert(item)
                pickerItemMap[loaded.item.id] = item
                selectedItems.append(loaded.item)
            } catch {
                guard generation == session, !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                showErrorAlert = true
            }
        }
    }

    public func addMediaItem(at url: URL, originalFormat: UTType? = nil, data: Data? = nil) async {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? Int64(data?.count ?? 0)
        let format: UTType
        if let f = originalFormat {
            format = f
        } else if let d = data {
            format = ExifHelper.detectFormat(from: d)
        } else if let detected = UTType(filenameExtension: url.pathExtension) {
            format = detected
        } else {
            format = .jpeg
        }
        
        var dimensions = CGSize.zero
        if let d = data, let meta = try? ExifHelper.extractMetadata(from: d) {
            dimensions = meta.pixelDimensions
        } else if let meta = try? ExifHelper.extractMetadata(from: url) {
            dimensions = meta.pixelDimensions
        }
        
        let mediaItem = MediaItem(
            url: url,
            data: data,
            format: format,
            originalDimensions: dimensions,
            byteSize: size,
            state: .queued,
            thumbnailData: nil
        )
        selectedItems.append(mediaItem)
    }
    
    public func removeItem(at index: Int) {
        guard index >= 0 && index < selectedItems.count else { return }
        let item = selectedItems.remove(at: index)
        if let pickerItem = pickerItemMap.removeValue(forKey: item.id) {
            processedPickerItems.remove(pickerItem)
            selectedPickerItems.removeAll { $0 == pickerItem }
        }
        if let url = item.url {
            try? tempFileManager.cleanupTempFile(at: url)
        }
    }
    
    public func clearSelection() {
        guard !isSaving else { return }
        cancelLoading()
        metadataCustomized = false
        encoding.keepMetadata = (settingsOverride ?? .load()).preserveMetadata
        encoding.keepLocation = false
        cancelCompression()

        for item in selectedItems {
            if let url = item.url {
                try? tempFileManager.cleanupTempFile(at: url)
            }
        }

        selectedPickerItems.removeAll()
        processedPickerItems.removeAll()
        pickerItemMap.removeAll()
        selectedItems.removeAll()
        errorMessage = nil
        showErrorAlert = false
    }
    
    // MARK: - Batch Compression
    
    public func startCompression() {
        guard !isProcessing, !isSaving, !isImporting, !selectedItems.isEmpty else { return }
        let batch = isCompleted ? failedItems : selectedItems
        guard !batch.isEmpty else { return }
        let autoSave = (settingsOverride ?? .load()).autoSaveToLibrary
        batchCount = batch.count
        failedItems = batch
        isProcessing = true
        isCompleted = false
        isSavedToLibrary = false
        overallProgress = 0.0
        currentProcessingIndex = 0
        
        activeTask = Task { [weak self] in
            guard let self = self else { return }
            let total = batch.count
            var history: [CompressionHistoryItem] = []
            
            for (idx, item) in batch.enumerated() {
                if Task.isCancelled { break }
                
                self.currentProcessingIndex = idx
                self.currentProcessingFileName = item.suggestedFileName
                self.overallProgress = Double(idx) / Double(total)
                
                guard let sourceURL = item.url else { continue }
                let resolvedEncoding = self.effectiveEncoding()
                let resolvedStrength = self.effectiveCompressionStrength
                let ext = resolvedEncoding.photoFormat.output(for: item.format).preferredFilenameExtension ?? "jpg"
                let destURL = self.tempFileManager.reserve(extension: ext, originalName: item.suggestedFileName)
                
                do {
                    let result = try await self.compressor.configured(with: resolvedEncoding).compressPhoto(
                        at: sourceURL,
                        strength: resolvedStrength,
                        destinationURL: destURL
                    )
                    
                    if Task.isCancelled {
                        try? self.tempFileManager.cleanupTempFile(at: destURL)
                        break
                    }
                    
                    self.resultItems[result.compressedURL] = item
                    self.failedItems.removeAll { $0.id == item.id }
                    self.compressionResults.append(result)
                    
                    // Log to history
                    let historyItem = CompressionHistoryItem(
                        fileName: item.suggestedFileName,
                        mediaType: "photo",
                        sourceFormat: item.format.identifier,
                        targetFormat: result.format.identifier,
                        originalByteSize: result.originalSize,
                        compressedByteSize: result.compressedSize,
                        compressionStrength: resolvedStrength,
                        isSavedToLibrary: false
                    )
                    history.append(historyItem)
                    self.historyIDs[result.compressedURL] = historyItem.id
                } catch {
                    try? self.tempFileManager.cleanupTempFile(at: destURL)
                    if !Task.isCancelled && !(error is CancellationError) {
                        self.errorMessage = "Failed to compress \(item.suggestedFileName): \(error.localizedDescription)"
                        self.showErrorAlert = true
                    }
                }
            }
            
            guard !Task.isCancelled else { return }
            do {
                try await self.historyStorage.addItems(history)
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.showErrorAlert = true
            }
            guard !Task.isCancelled else { return }
            self.overallProgress = 1
            self.isCompleted = !self.compressionResults.isEmpty
            self.isProcessing = false
            self.isSavedToLibrary = self.isCompleted && self.savedURLs.count == self.compressionResults.count
            if autoSave { await self.saveAllToLibrary() }
        }
    }

    /// Explicitly discard all batch outputs while keeping the inputs selected.
    public func cancelCompression() {
        guard !isSaving else { return }
        historyIDs.removeAll()
        resultItems.removeAll()
        savedURLs.removeAll()
        failedItems.removeAll()
        saveSuccessMessage = nil
        activeTask?.cancel()
        activeTask = nil

        for res in compressionResults {
            try? tempFileManager.cleanupTempFile(at: res.compressedURL)
        }
        compressionResults.removeAll()
        isProcessing = false
        batchCount = 0
        overallProgress = 0.0
        currentProcessingIndex = 0
        currentProcessingFileName = ""
        isCompleted = false
        isSavedToLibrary = false
    }

    public func saveAllToLibrary() async {
        guard !isSaving, !isProcessing, !compressionResults.isEmpty, !isSavedToLibrary else { return }
        isSaving = true
        defer { isSaving = false }
        var failures: [String] = []
        for result in compressionResults where !savedURLs.contains(result.compressedURL) {
            do {
                _ = try await photoLibrary.saveImage(at: result.compressedURL)
                savedURLs.insert(result.compressedURL)
            } catch {
                let name = resultItems[result.compressedURL]?.suggestedFileName ?? result.originalURL.lastPathComponent
                failures.append(name + " — " + error.localizedDescription)
            }
        }
        isSavedToLibrary = savedURLs.count == compressionResults.count
        let summary = String(format: Formatters.localized("Saved %d of %d, failed %d"),
                             savedURLs.count, compressionResults.count, failures.count)
        saveSuccessMessage = isSavedToLibrary ? summary : nil
        do {
            try await historyStorage.markSaved(ids: Set(savedURLs.compactMap { historyIDs[$0] }))
        } catch {
            failures.append(error.localizedDescription)
        }
        if !failures.isEmpty {
            errorMessage = ([summary] + failures).joined(separator: "\n")
            showErrorAlert = true
        }
    }
}
