//
//  CompressView.swift
//  MediaLite
//
//  Created for MediaLite Milestone 5.
//  Compress Tab view implementing multi-photo selection, quality control,
//  live batch progress, and result inspection.
//

import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import ImageIO

@MainActor
public struct CompressView: View {
    @State private var confirmDiscard = false
    @State private var sizeDraft: String?
    @State private var importing = false
    @State private var showAdvancedSettings = false
    @StateObject public var viewModel: CompressViewModel
    
    public init(viewModel: CompressViewModel? = nil) {
        self._viewModel = StateObject(wrappedValue: viewModel ?? CompressViewModel())
    }
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if viewModel.isCompleted {
                        // Results State
                        resultsView.disabled(viewModel.isSaving)
                        if viewModel.isSaving { ProgressView("Saving…") }
                    } else if viewModel.isProcessing {
                        // Processing State
                        processingView
                    } else {
                        // Configuration & Selection State
                        configurationView.disabled(viewModel.isImporting)
                        if viewModel.isImporting {
                            ProgressView(value: viewModel.importProgress)
                            Button("Cancel") { viewModel.cancelLoading() }
                        }
                    }
                }
                .padding(.horizontal, DesignSystem.Metrics.paddingMedium)
                .padding(.top, DesignSystem.Metrics.paddingSmall)
                .padding(.bottom, DesignSystem.Metrics.scrollBottomPadding)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.jpeg, .heic, .heif, .png], allowsMultipleSelection: true) { result in
                viewModel.beginImport(result)
            }
            .navigationTitle("Photos")
            .alert("Error", isPresented: $viewModel.showErrorAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.errorMessage ?? "An unknown error occurred.")
            }
            .onAppear {
                viewModel.syncWithDefaultSettingsIfIdle()
            }
        }
    }
    
    // MARK: - Configuration & Selection View
    
    private var configurationView: some View {
        VStack(spacing: 16) {
            // Unified White Settings Card
            settingsCard
            
            // Photo Picker Drop Zone or Selected Items
            if viewModel.selectedItems.isEmpty {
                VStack(spacing: 12) {
                    photoPickerDropZone
                    AddFromFilesButton(accessibilityID: "photos_add_from_files_button") {
                        importing = true
                    }
                }
            } else {
                selectedItemsSection
                AddFromFilesButton(accessibilityID: "photos_add_from_files_button") {
                    importing = true
                }
            }
            
            // Action Button
            if !viewModel.selectedItems.isEmpty {
                Button {
                    viewModel.encoding.targetBytes = TargetSizeControl.committed(sizeDraft, current: viewModel.encoding.targetBytes)
                    sizeDraft = nil
                    viewModel.startCompression()
                } label: {
                    HStack {
                        Image(systemName: viewModel.processingGoal == .compress ? "arrow.down.circle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                            .font(.headline)
                        if viewModel.processingGoal == .compress {
                            Text("Compress \(viewModel.selectedItems.count) Photos")
                                .font(DesignSystem.Fonts.headline)
                        } else {
                            Text("Convert \(viewModel.selectedItems.count) Photos")
                                .font(DesignSystem.Fonts.headline)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(DesignSystem.Metrics.paddingMedium)
                    .background(DesignSystem.Colors.accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Metrics.buttonCornerRadius, style: .continuous))
                }
                .accessibilityIdentifier("button_start_compression")
            }
        }
    }
    
    // MARK: - Unified Settings Card
    
    private var manualResolutionBinding: Binding<ResolutionLimit?> {
        Binding(
            get: {
                (viewModel.hasUserCustomizedResolution || viewModel.encoding.resolution != .original)
                    ? viewModel.encoding.resolution
                    : nil
            },
            set: { newValue in
                viewModel.setManualResolution(newValue)
            }
        )
    }

    private var manualPhotoFormatBinding: Binding<EncodingSettings.PhotoFormat> {
        Binding(
            get: { viewModel.effectivePhotoFormat },
            set: { newValue in
                viewModel.setManualPhotoFormat(newValue)
            }
        )
    }

    private var showsPNGSizeWarning: Bool {
        let format = viewModel.effectivePhotoFormat
        return format == .png || viewModel.selectedItems.contains(where: {
            format.output(for: $0.format) == .png
        })
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Two-option Goal Selector
            ProcessingGoalPicker(selection: viewModel.processingGoal) { goal in
                viewModel.applyGoal(goal)
            }

            Divider().opacity(0.35)

            // 2. Preset Selector (Compress) or Compatibility Guidance (Play Anywhere)
            if viewModel.processingGoal == .compress {
                if viewModel.effectivePhotoFormat != .png {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledPickerRow(
                            "Compression Preset",
                            selection: $viewModel.selectedQuality,
                            accessibilityID: "picker_compression_quality"
                        ) {
                            ForEach(CompressionStrength.allCases, id: \.self) { strength in
                                Text(LocalizedStringKey(strength.displayName)).tag(strength)
                            }
                        }
                        .onChange(of: viewModel.selectedQuality) { _, _ in
                            viewModel.hasUserCustomizedQuality = true
                        }

                        Text(LocalizedStringKey(viewModel.selectedQuality.localizedDescription))
                            .font(DesignSystem.Fonts.caption)
                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("PNG photos may be much larger")
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .padding(.top, 1)

                    Text("Converts photos to JPEG format that can be opened on PC and Android while preserving quality as much as possible.")
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().opacity(0.35)

            // 3. Collapsible Advanced Settings (closed by default)
            AdvancedSettingsDisclosure(
                isExpanded: $showAdvancedSettings,
                accessibilityID: "photos_advanced_settings_toggle"
            ) {
                TargetSizeControl(bytes: $viewModel.encoding.targetBytes, draft: $sizeDraft)

                Divider().opacity(0.25)

                LabeledPickerRow(
                    "Resolution (Manual)",
                    selection: manualResolutionBinding,
                    accessibilityID: "picker_photo_resolution"
                ) {
                    Text("Automatic (Preset)").tag(ResolutionLimit?.none)
                    ForEach(ResolutionLimit.allCases, id: \.self) { limit in
                        Text(LocalizedStringKey(limit.labelKey)).tag(Optional(limit))
                    }
                }

                Divider().opacity(0.25)

                VStack(alignment: .leading, spacing: 8) {
                    LabeledPickerRow(
                        "Output Format",
                        selection: manualPhotoFormatBinding,
                        accessibilityID: "picker_photo_format"
                    ) {
                        Text("Automatic format").tag(EncodingSettings.PhotoFormat.automatic)
                        Text("HEIC (smaller)").tag(EncodingSettings.PhotoFormat.heic)
                        Text("JPEG (compatible)").tag(EncodingSettings.PhotoFormat.jpeg)
                        Text("PNG (lossless)").tag(EncodingSettings.PhotoFormat.png)
                    }

                    if showsPNGSizeWarning {
                        Text("PNG photos may be much larger")
                            .font(DesignSystem.Fonts.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider().opacity(0.25)

                Toggle(isOn: Binding(
                    get: { viewModel.encoding.keepMetadata },
                    set: {
                        viewModel.metadataCustomized = true
                        viewModel.encoding.keepMetadata = $0
                        if !$0 { viewModel.encoding.keepLocation = false }
                    }
                )) {
                    Text("Keep Date & Location")
                        .font(DesignSystem.Fonts.body)
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tint(DesignSystem.Colors.accent)
                .accessibilityIdentifier("toggle_keep_metadata")

                if viewModel.encoding.keepMetadata {
                    Toggle(isOn: $viewModel.encoding.keepLocation) {
                        Text("Include GPS location")
                            .font(DesignSystem.Fonts.body)
                            .foregroundStyle(DesignSystem.Colors.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .tint(DesignSystem.Colors.accent)
                    .accessibilityIdentifier("toggle_keep_location")
                }
            }
        }
        .padding(DesignSystem.Metrics.cardPadding)
        .liquidGlassCard()
        .accessibilityIdentifier("photos_settings_card")
    }
    
    // MARK: - Photo Picker Drop Zone
    
    private var photoPickerDropZone: some View {
        PhotosPicker(
            selection: $viewModel.selectedPickerItems,
            maxSelectionCount: 0,
            matching: .images
        ) {
            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(DesignSystem.Colors.accent.opacity(0.12))
                        .frame(width: 68, height: 68)
                    
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.accent)
                }
                
                Text("Select from Photo Library")
                    .font(DesignSystem.Fonts.headline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                
                Text("Supports JPEG, HEIC, and PNG.\nSelect multiple photos for batch processing.")
                    .font(DesignSystem.Fonts.subheadline)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal, DesignSystem.Metrics.cardPadding)
            .liquidGlassCard()
            .overlay {
                RoundedRectangle(cornerRadius: DesignSystem.Metrics.cardCornerRadius, style: .continuous)
                    .strokeBorder(
                        DesignSystem.Colors.accent.opacity(0.35),
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                    )
            }
        }
        .accessibilityIdentifier("photos_picker_button")
    }
    
    // MARK: - Selected Items Section
    
    private var selectedItemsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Selected Photos (\(viewModel.selectedItems.count))")
                    .font(DesignSystem.Fonts.headline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                
                Spacer()
                
                PhotosPicker(
                    selection: $viewModel.selectedPickerItems,
                    maxSelectionCount: 0,
                    matching: .images
                ) {
                    Text("Add More")
                        .font(DesignSystem.Fonts.subheadline)
                        .foregroundStyle(DesignSystem.Colors.accent)
                }
                
                Button("Clear") {
                    viewModel.clearSelection()
                }
                .font(DesignSystem.Fonts.subheadline)
                .foregroundStyle(.red)
                .padding(.leading, 8)
                .accessibilityIdentifier("button_clear_photos")
            }
            
            VStack(spacing: 8) {
                ForEach(Array(viewModel.selectedItems.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 12) {
                        Image(systemName: "photo.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .frame(width: 32, height: 32)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.suggestedFileName)
                                .font(DesignSystem.Fonts.headline)
                                .foregroundStyle(DesignSystem.Colors.primaryText)
                                .lineLimit(1)
                            
                            Text("\(item.format.preferredFilenameExtension?.uppercased() ?? "IMAGE") • \(Formatters.formatBytes(item.byteSize))")
                                .font(DesignSystem.Fonts.caption)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                        }
                        
                        Spacer()
                        
                        Button {
                            viewModel.removeItem(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                        }
                        .accessibilityIdentifier("remove_photo_\(index)")
                    }
                    .padding(DesignSystem.Metrics.paddingMedium)
                    .liquidGlassCard(cornerRadius: DesignSystem.Metrics.buttonCornerRadius)
                }
            }
        }
    }
    
    // MARK: - Processing View
    
    private var processingView: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                ProgressView(value: viewModel.batchCount == 1 ? nil : viewModel.overallProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(DesignSystem.Colors.accent)
                
                HStack {
                    Text(viewModel.currentProcessingFileName)
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                        .lineLimit(1)
                    
                    Spacer()
                    
                    Text(viewModel.batchCount == 1 ? "" : "\(Int(viewModel.overallProgress * 100))%")
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                }
                
                Text("Compressing \(viewModel.currentProcessingIndex + 1) of \(viewModel.batchCount)...")
                    .font(DesignSystem.Fonts.subheadline)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
            }
            .padding(DesignSystem.Metrics.cardPadding)
            .liquidGlassCard()
            
            Button("Cancel") {
                viewModel.cancelCompression()
            }
            .font(DesignSystem.Fonts.headline)
            .foregroundStyle(.red)
            .accessibilityIdentifier("button_cancel_compression")
        }
        .padding(.vertical, 30)
    }
    
    // MARK: - Results View
    
    private var resultsView: some View {
        VStack(spacing: 20) {
            if !viewModel.compressionResults.isEmpty {
                ShareLink(items: viewModel.compressionResults.map(\.compressedURL), preview: { SharePreview($0.lastPathComponent) }) { Label("Export files", systemImage: "square.and.arrow.up") }
            }
            // Savings Hero Card
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(LocalizedStringKey(viewModel.failedItems.isEmpty ? "BATCH COMPRESSION COMPLETE" : "Some photos are unfinished"))
                            .font(DesignSystem.Fonts.caption)
                            .fontWeight(.bold)
                            .foregroundStyle(DesignSystem.Colors.secondaryText)
                        
                        Text(Formatters.formatBytes(viewModel.totalSavedBytes))
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(viewModel.isSizeIncreased ? DesignSystem.Colors.increaseWarning : DesignSystem.Colors.savingsGreen)
                    }
                    
                    Spacer()
                    
                    SavingsBadge(
                        reductionPercentage: viewModel.totalReductionPercentage,
                        isSizeIncreased: viewModel.isSizeIncreased,
                        style: .compact
                    )
                }
                
                Divider().opacity(0.3)
                
                Text(Formatters.localizedSavings(
                    originalSize: viewModel.totalOriginalSize,
                    compressedSize: viewModel.totalCompressedSize
                ))
                .font(DesignSystem.Fonts.subheadline)
                .foregroundStyle(DesignSystem.Colors.primaryText)
            }
            .padding(DesignSystem.Metrics.cardPadding)
            .liquidGlassCard()
            .accessibilityIdentifier("compression_results_card")
            
            // Individual Results List
            if !viewModel.compressionResults.isEmpty {
                individualResultsSection
            }
            
            if !viewModel.failedItems.isEmpty {
                ForEach(viewModel.failedItems) { item in
                    Label(item.suggestedFileName, systemImage: "exclamationmark.triangle")
                }
                Button("Retry failed photos") { viewModel.startCompression() }
            }
            // Action Buttons
            VStack(spacing: 12) {
                Button {
                    Task {
                        await viewModel.saveAllToLibrary()
                    }
                } label: {
                    HStack {
                        Image(systemName: viewModel.isSavedToLibrary ? "checkmark.circle.fill" : "square.and.arrow.down.fill")
                        if viewModel.isSavedToLibrary {
                            Text("Saved to Photos")
                        } else if viewModel.savedURLs.isEmpty {
                            Text("Save All to Photo Library")
                        } else {
                            Text("Save remaining photos")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(DesignSystem.Metrics.paddingMedium)
                    .background(viewModel.isSavedToLibrary ? Color.green : DesignSystem.Colors.accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Metrics.buttonCornerRadius, style: .continuous))
                }
                .disabled(viewModel.isSavedToLibrary)
                .accessibilityIdentifier("button_save_all_photos")
                
                Button("Done") {
                    if viewModel.isSavedToLibrary { viewModel.clearSelection() }
                    else { confirmDiscard = true }
                }
                .confirmationDialog("Discard unsaved results?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                    Button("Discard", role: .destructive) { viewModel.clearSelection() }
                }
                .font(DesignSystem.Fonts.headline)
                .foregroundStyle(DesignSystem.Colors.accent)
                .padding(.top, 4)
                .accessibilityIdentifier("button_done_compression")
            }
        }
    }
    
    // MARK: - Individual Results List Section
    
    private var individualResultsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LocalizedStringKey("Individual Results"))
                .font(DesignSystem.Fonts.headline)
                .foregroundStyle(DesignSystem.Colors.primaryText)
            
            LazyVStack(spacing: 8) {
                ForEach(Array(viewModel.compressionResults.enumerated()), id: \.offset) { index, result in
                    let item = viewModel.resultItems[result.compressedURL]
                    individualResultRow(for: result, item: item, index: index)
                }
            }
        }
        .accessibilityIdentifier("compression_individual_results_section")
    }
    
    private func individualResultRow(for result: PhotoCompressionResult, item: MediaItem?, index: Int) -> some View {
        let fileName = item?.suggestedFileName ?? result.originalURL.lastPathComponent
        
        return HStack(spacing: 12) {
            // Thumbnail
            ResultThumbnail(url: result.compressedURL, id: item?.id)
            
            // File Name & Sizes
            VStack(alignment: .leading, spacing: 3) {
                Text(fileName)
                    .font(DesignSystem.Fonts.headline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                    .lineLimit(1)
                
                if let size = result.pixelSize {
                    Text("\(result.format.preferredFilenameExtension?.uppercased() ?? "") · \(Int(size.width)) × \(Int(size.height)) px")
                        .font(.caption)
                }
                if viewModel.savedURLs.contains(result.compressedURL) {
                    Label("Saved to Photos", systemImage: "checkmark.circle")
                }
                if let limit = viewModel.encoding.targetBytes, result.compressedSize > limit {
                    Label("Target size missed", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Text("\(Formatters.formatBytes(result.originalSize)) → \(Formatters.formatBytes(result.compressedSize))")
                    .font(DesignSystem.Fonts.caption)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
                    .lineLimit(1)
            }
            
            Spacer()
            
            // Savings Badge
            SavingsBadge(
                reductionPercentage: result.reductionPercentage,
                isSizeIncreased: result.isSizeIncreased,
                style: .compact
            )
        }
        .padding(DesignSystem.Metrics.paddingMedium)
        .liquidGlassCard(cornerRadius: DesignSystem.Metrics.buttonCornerRadius)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("compression_result_row_\(index)")
    }
    
}

private actor ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSUUID, CGImage>()

    init() { cache.totalCostLimit = 8 * 1024 * 1024 }

    func image(at url: URL, id: UUID?) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let id, let hit = cache.object(forKey: id as NSUUID) { return hit }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 120,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let id { cache.setObject(image, forKey: id as NSUUID, cost: image.bytesPerRow * image.height) }
        return image
    }
}

private struct ResultThumbnail: View {
    let url: URL
    let id: UUID?
    @State private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "photo.fill")
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let image = await ThumbnailCache.shared.image(at: url, id: id)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}
