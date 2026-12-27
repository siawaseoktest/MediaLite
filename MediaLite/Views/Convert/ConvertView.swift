//
//  ConvertView.swift
//  MediaLite
//
//  Created for MediaLite Milestone 5.
//  Convert Tab view featuring video selection, inspector card,
//  mode selection, live progress, and AVPlayer preview.
//

import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import AVKit

@MainActor
public struct ConvertView: View {
    @State private var advance = false
    @State private var confirmDiscard = false
    @State private var sizeDraft: String?
    @State private var importing = false
    @StateObject public var viewModel: ConvertViewModel
    
    public init(viewModel: ConvertViewModel? = nil) {
        self._viewModel = StateObject(wrappedValue: viewModel ?? ConvertViewModel())
    }
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if viewModel.isCompleted {
                        // Results State with AVPlayer
                        resultsView.disabled(viewModel.isSaving)
                        if viewModel.isSaving { ProgressView("Saving…") }
                    } else if viewModel.isConverting {
                        // Conversion In Progress State
                        convertingView
                    } else {
                        // Configuration & Selection State
                        configurationView.disabled(viewModel.isImporting || viewModel.isLoadingVideo)
                        if viewModel.isLoadingVideo {
                            ProgressView()
                            Button("Cancel") { viewModel.cancelLoading() }
                        }
                        if viewModel.isImporting {
                            ProgressView(value: viewModel.importProgress)
                            Button("Cancel") { viewModel.cancelLoading() }
                        }
                    }
                }
                .padding(.horizontal, DesignSystem.Metrics.paddingMedium)
                .padding(.top, DesignSystem.Metrics.paddingSmall)
                .padding(.bottom, DesignSystem.Metrics.paddingLarge)
            }
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: 60)
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.movie] + ["webm", "mkv"].compactMap { UTType(filenameExtension: $0) }, allowsMultipleSelection: true) { result in
                viewModel.beginImport(result)
            }
            .confirmationDialog("Discard unsaved results?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) {
                    if advance { Task { await viewModel.nextVideo(discardUnsaved: true) } }
                    else { viewModel.resetSelection() }
                }
            }
            .navigationTitle("Videos")
            .alert("Error", isPresented: $viewModel.showErrorAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.errorMessage ?? "An unknown error occurred.")
            }
            .onAppear {
                viewModel.syncWithDefaultSettingsIfIdle()
                if !viewModel.isHDRVideo {
                    viewModel.optionToneMapping = false
                }
            }
            .onChange(of: viewModel.isHDRVideo) { _, isHDR in
                if !isHDR {
                    viewModel.optionToneMapping = false
                }
            }
        }
    }
    
    // MARK: - Video Picker Drop Zone
    
    private var videoPickerDropZone: some View {
        PhotosPicker(
            selection: $viewModel.selectedPickerItem,
            matching: .videos
        ) {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(DesignSystem.Colors.accent.opacity(0.12))
                        .frame(width: 72, height: 72)
                    
                    Image(systemName: "video.badge.plus")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.accent)
                }
                
                Text("Select Video to Convert")
                    .font(DesignSystem.Fonts.headline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                
                Text("Supports MOV, MP4, and HDR videos.\nReduce size or transcode to universal H.264/MP4.")
                    .font(DesignSystem.Fonts.subheadline)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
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
        .accessibilityIdentifier("video_picker_button")
    }
    
    // MARK: - Configuration View
    
    private var configurationView: some View {
        VStack(spacing: 20) {
            if viewModel.optionCompress {
                TargetSizeControl(bytes: $viewModel.encoding.targetBytes, draft: $sizeDraft)
                if let info = viewModel.videoMetadata,
                   let bytes = TargetSizeControl.committed(sizeDraft, current: viewModel.encoding.targetBytes),
                   let minimum = EncodingSettings.minimumVideoBytes(seconds: info.duration, hasAudio: info.hasAudio),
                   bytes < minimum {
                    Label {
                        Text("Minimum estimated size") + Text("  " + Formatters.formatBytes(minimum))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .foregroundStyle(.orange)
                }
            }
            Picker("Resolution limit", selection: $viewModel.encoding.resolution) {
                ForEach(ResolutionLimit.allCases, id: \.self) { limit in
                    Text(limit.label).tag(limit)
                }
            }
            // Mode Selector
            modeSelectorSection
            
            // Strength Selector
            strengthSelectorSection.disabled(!viewModel.optionCompress)
            
            // Video Selection Drop Zone or Video Metadata Inspector Card
            if viewModel.selectedVideoURL == nil {
                Button("Add from Files") { importing = true }
                videoPickerDropZone
            } else {
                inspectorCard
            }
            queueControls
            
            // Action Button
            if viewModel.selectedVideoURL != nil {
                Button {
                    viewModel.encoding.targetBytes = TargetSizeControl.committed(sizeDraft, current: viewModel.encoding.targetBytes)
                    sizeDraft = nil
                    viewModel.startConversion()
                } label: {
                    HStack {
                        Image(systemName: "bolt.fill")
                        Text(LocalizedStringKey(viewModel.optionCompress ? "Start Video Compression" : "Start Conversion"))
                            .font(DesignSystem.Fonts.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(DesignSystem.Metrics.paddingMedium)
                    .background(DesignSystem.Colors.accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Metrics.buttonCornerRadius, style: .continuous))
                }
                .accessibilityIdentifier("button_start_conversion")
            }
        }
    }
    
    // MARK: - Inspector Card
    
    @ViewBuilder private var queueControls: some View {
        if !viewModel.pendingVideos.isEmpty {
            Button {
                if viewModel.conversionResult != nil && !viewModel.isSavedToLibrary {
                    advance = true
                    confirmDiscard = true
                } else {
                    Task { await viewModel.nextVideo() }
                }
            } label: {
                Text("Next video") + Text(" (\(viewModel.pendingVideos.count))")
            }
        }
    }

    private var inspectorCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.sourceFileName)
                        .font(DesignSystem.Fonts.headline)
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                        .lineLimit(1)
                    
                    Text("Original Size: \(Formatters.formatBytes(viewModel.sourceFileSize))")
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                }
                
                Spacer()
                
                Button("Change") {
                    viewModel.resetSelection()
                }
                .font(DesignSystem.Fonts.subheadline)
                .foregroundStyle(DesignSystem.Colors.accent)
                .accessibilityIdentifier("button_change_video")
            }
            
            Divider().opacity(0.3)
            
            if let meta = viewModel.videoMetadata {
                VStack(spacing: 12) {
                    // Top Row: Duration & Color/HDR (2 columns)
                    HStack(spacing: 12) {
                        StatMetricView(
                            title: "Duration",
                            value: Formatters.formatDuration(meta.duration),
                            systemImage: "clock.fill",
                            tintColor: DesignSystem.Colors.accent
                        )
                        
                        StatMetricView(
                            title: "Color / HDR",
                            value: meta.isHDR ? "HDR" : "SDR",
                            systemImage: meta.isHDR ? "sun.max.fill" : "sun.min.fill",
                            tintColor: DesignSystem.Colors.accent
                        )
                    }
                    
                    // Bottom Row: Full-width Resolution (1 column)
                    StatMetricView(
                        title: "Resolution",
                        value: "\(Int(meta.displaySize.width)) × \(Int(meta.displaySize.height))",
                        systemImage: "tv.fill",
                        tintColor: DesignSystem.Colors.accent
                    )
                }
            }
        }
        .padding(DesignSystem.Metrics.cardPadding)
        .liquidGlassCard()
        .accessibilityIdentifier("video_inspector_card")
    }
    
    // MARK: - Mode Selector Section
    
    private var modeSelectorSection: some View {
        VStack {
            Picker("Video mode", selection: Binding(
                get: { viewModel.selectedMode },
                set: { viewModel.applyModeSelection($0) }
            )) {
                ForEach(VideoProcessingMode.allCases, id: \.self) { mode in
                    Text(LocalizedStringKey(mode.title)).tag(mode)
                }
            }
            .accessibilityIdentifier("picker_video_mode")
            if viewModel.selectedMode == .reduceSize {
                Picker("Video codec", selection: $viewModel.encoding.codec) {
                    Text("Automatic codec").tag(EncodingSettings.Codec.automatic)
                    Text("HEVC (smaller)").tag(EncodingSettings.Codec.hevc)
                    Text("H.264 (compatible)").tag(EncodingSettings.Codec.h264)
                }
            }
            Picker("Frame rate limit", selection: $viewModel.encoding.fpsLimit) {
                Text("Original frame rate").tag(0)
                Text("30 FPS").tag(30)
                Text("24 FPS").tag(24)
            }
            if viewModel.isHDRVideo {
                Toggle("Convert HDR to SDR", isOn: Binding(
                    get: { !viewModel.canKeepHDR || viewModel.optionToneMapping },
                    set: { viewModel.optionToneMapping = $0 }
                ))
                .disabled(!viewModel.canKeepHDR)
                if !viewModel.canKeepHDR {
                    Text("HDR requires original resolution, HEVC and HLG or PQ.").font(.caption)
                }
            }
        }
    }

    // MARK: - Strength Selector Section
    
    private var strengthSelectorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Compression Strength")
                    .font(DesignSystem.Fonts.headline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                
                Spacer()
                
                Picker("Compression Strength", selection: $viewModel.selectedStrength) {
                    ForEach(CompressionStrength.allCases, id: \.self) { strength in
                        Text(LocalizedStringKey(strength.displayName)).tag(strength)
                    }
                }
                .pickerStyle(.menu)
                .tint(DesignSystem.Colors.accent)
                .accessibilityIdentifier("picker_video_strength")
            }
            
            Text("AAC \(viewModel.selectedStrength.audioRate / 1000) kbps")
                .font(.caption)
        }
        .padding(DesignSystem.Metrics.cardPadding)
        .liquidGlassCard()
    }
    
    // MARK: - Converting View
    
    private var convertingView: some View {
        VStack(spacing: 24) {
            VStack(spacing: 14) {
                ProgressView(value: viewModel.conversionProgress, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(DesignSystem.Colors.accent)
                
                HStack {
                    Text(viewModel.progressDescription)
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.primaryText)
                    
                    Spacer()
                    
                    Text("\(Int(viewModel.conversionProgress * 100))%")
                        .font(DesignSystem.Fonts.caption)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                }
            }
            .padding(DesignSystem.Metrics.cardPadding)
            .liquidGlassCard()
            
            Button("Cancel Conversion") {
                viewModel.cancelConversion()
            }
            .font(DesignSystem.Fonts.headline)
            .foregroundStyle(.red)
            .accessibilityIdentifier("button_cancel_video_conversion")
        }
        .padding(.vertical, 30)
    }
    
    // MARK: - Results View
    
    private var resultsView: some View {
        VStack(spacing: 20) {
            if let result = viewModel.conversionResult {
                if viewModel.optionCompress, let limit = viewModel.encoding.targetBytes, result.processedSize > limit {
                    Label("Target size missed", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if let size = result.displaySize {
                    Text("\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px")
                }
                ShareLink(item: result.processedURL) { Label("Export files", systemImage: "square.and.arrow.up") }
            }
            // Video Player
            if let player = viewModel.avPlayer {
                VideoPlayer(player: player)
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Metrics.cardCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.Metrics.cardCornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 1)
                    )
                    .accessibilityIdentifier("video_player_preview")
            }
            
            // Savings Card
            if let result = viewModel.conversionResult {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("CONVERSION COMPLETE")
                                .font(DesignSystem.Fonts.caption)
                                .fontWeight(.bold)
                                .foregroundStyle(DesignSystem.Colors.secondaryText)
                            
                            Text(Formatters.formatBytes(result.byteDelta))
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .foregroundStyle(result.isSizeIncreased ? DesignSystem.Colors.increaseWarning : DesignSystem.Colors.savingsGreen)
                        }
                        
                        Spacer()
                        
                        SavingsBadge(
                            reductionPercentage: result.reductionPercentage,
                            isSizeIncreased: result.isSizeIncreased,
                            style: .compact
                        )
                    }
                    
                    Divider().opacity(0.3)
                    
                    Text(Formatters.localizedSavings(
                        originalSize: result.originalSize,
                        compressedSize: result.processedSize
                    ))
                    .font(DesignSystem.Fonts.subheadline)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                }
                .padding(DesignSystem.Metrics.cardPadding)
                .liquidGlassCard()
                .accessibilityIdentifier("video_results_card")
            }
            
            // Action Buttons
            VStack(spacing: 12) {
                Button {
                    Task {
                        await viewModel.saveToPhotoLibrary()
                    }
                } label: {
                    HStack {
                        Image(systemName: viewModel.isSavedToLibrary ? "checkmark.circle.fill" : "square.and.arrow.down.fill")
                        Text(LocalizedStringKey(viewModel.isSavedToLibrary ? "Saved to Photos" : "Save Video to Photo Library"))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(DesignSystem.Metrics.paddingMedium)
                    .background(viewModel.isSavedToLibrary ? Color.green : DesignSystem.Colors.accent)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Metrics.buttonCornerRadius, style: .continuous))
                }
                .disabled(viewModel.isSavedToLibrary)
                .accessibilityIdentifier("button_save_video")
                
                queueControls
                Button("Convert Another Video") {
                    if viewModel.isSavedToLibrary { viewModel.resetSelection() }
                    else {
                        advance = false
                        confirmDiscard = true
                    }
                }
                .font(DesignSystem.Fonts.headline)
                .foregroundStyle(DesignSystem.Colors.accent)
                .padding(.top, 4)
                .accessibilityIdentifier("button_reset_video")
            }
        }
    }
}
