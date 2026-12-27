//
//  CompressionQuality.swift
//  MediaLite
//
//  Created for MediaLite Milestone 1.
//

import Foundation
import UniformTypeIdentifiers
import CoreGraphics

/// Defines the user-selectable compression intensity levels and their underlying scaling parameters.
public enum CompressionStrength: String, CaseIterable, Codable, Sendable {
    case low = "LOW"
    case medium = "MEDIUM"
    case high = "HIGH"
    
    /// Target lossy image compression quality factor (0.0 to 1.0).
    /// - low: 0.90 (minimal compression, highest fidelity)
    /// - medium: 0.75 (balanced compression and size)
    /// - high: 0.55 (aggressive compression, maximum size reduction)
    public var lossyQuality: CGFloat {
        switch self {
        case .low:
            return 0.90
        case .medium:
            return 0.75
        case .high:
            return 0.55
        }
    }
    
    /// Human-readable title for UI presentation.
    public var displayName: String {
        switch self {
        case .low:
            return "High Quality (Light)"
        case .medium:
            return "Standard (Recommended)"
        case .high:
            return "Ultra Light (Compact)"
        }
    }
    
    /// Detailed description of the photo compression trade-offs.
    public var localizedDescription: String {
        switch self {
        case .low:
            return "Keeps original resolution while lightly optimizing file size (~90% quality)."
        case .medium:
            return "Balances quality and file size (~75% quality). Recommended for everyday use."
        case .high:
            return "Maximizes size reduction (~55% quality). Great for LINE, email, and quick sharing."
        }
    }

    /// Detailed description for video compression preset including audio bitrate.
    public var videoLocalizedDescription: String {
        switch self {
        case .low:
            return "Keeps original resolution while optimizing bitrate (Audio: AAC 192 kbps)."
        case .medium:
            return "Balances quality and size. 4K videos auto-resize to Full HD (Audio: AAC 128 kbps)."
        case .high:
            return "For LINE & email sharing. Auto-resizes to HD for maximum savings (Audio: AAC 64 kbps)."
        }
    }

    /// Recommended automatic resolution cap for photo compression when not overridden manually.
    public var recommendedPhotoResolution: ResolutionLimit {
        switch self {
        case .low:
            return .original
        case .medium:
            return .original
        case .high:
            return .fullHD
        }
    }

    /// Recommended automatic resolution cap for video compression when not overridden manually.
    public var recommendedVideoResolution: ResolutionLimit {
        switch self {
        case .low:
            return .original
        case .medium:
            return .fullHD
        case .high:
            return .hd
        }
    }
    
    /// SF Symbol icon representation for the strength tier.
    public var iconName: String {
        switch self {
        case .low:
            return "gauge.with.dots.needle.33percent"
        case .medium:
            return "gauge.with.dots.needle.67percent"
        case .high:
            return "gauge.with.dots.needle.100percent"
        }
    }
}

/// Type alias for backward compatibility and semantic clarity across components.
public typealias CompressionQuality = CompressionStrength

public enum ResolutionLimit: Int, CaseIterable, Sendable {
    case original = 0, ultraHD = 3840, fullHD = 1920, hd = 1280, sd = 854, compact = 640

    /// Localization key describing the resolution and typical use case.
    public var labelKey: String {
        switch self {
        case .original:
            return "Original resolution"
        case .ultraHD:
            return "Long edge 3840 px (4K / Ultra HD)"
        case .fullHD:
            return "Long edge 1920 px (Full HD / Standard)"
        case .hd:
            return "Long edge 1280 px (SNS / LINE)"
        case .sd:
            return "Long edge 854 px (Email / Light)"
        case .compact:
            return "Long edge 640 px (Ultra Light)"
        }
    }

    public var label: String {
        Formatters.localized(labelKey)
    }

    func size(for source: CGSize, video: Bool = false) -> CGSize {
        let edge = max(source.width, source.height)
        let scale = self == .original || edge <= CGFloat(rawValue) ? 1 : CGFloat(rawValue) / edge
        func pixels(_ length: CGFloat) -> CGFloat {
            video ? max(2, floor(length * scale / 2) * 2) : max(1, (length * scale).rounded())
        }
        return CGSize(width: pixels(source.width), height: pixels(source.height))
    }
}

public struct EncodingSettings: Sendable {
    public enum PhotoFormat: Sendable, Hashable {
        case automatic, heic, jpeg, png

        func output(for input: UTType) -> UTType {
            switch self {
            case .heic: return .heic
            case .jpeg: return .jpeg
            case .png: return .png
            case .automatic:
                if input.conforms(to: .heif) || input == .heic { return .heic }
                return input == .jpeg ? .jpeg : .png
            }
        }
    }

    public var photoFormat: PhotoFormat = .automatic
    public var keepMetadata = true
    public var keepLocation = true
    public enum Codec: Sendable, Hashable { case automatic, h264, hevc }
    public var codec: Codec = .automatic
    public var toneMapHDR = true
    public var fpsLimit = 0
    public var targetBytes: Int64?

    static func minimumVideoBytes(seconds: Double, hasAudio: Bool) -> Int64? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let rate = 16_000.0 + (hasAudio ? 64_000 : 0)
        let bytes = ceil(seconds * rate / (8 * 0.92))
        return bytes < Double(Int64.max) ? Int64(bytes) : Int64.max
    }

    func audioBudget(seconds: Double, hasAudio: Bool, preferred: Int) throws -> Int {
        guard let targetBytes else { return hasAudio ? preferred : 0 }
        let available = Double(targetBytes) * 8 * 0.92 / seconds
        let rates = hasAudio ? [192_000, 128_000, 96_000, 64_000] : [0]
        guard seconds > 0, available.isFinite,
              let rate = rates.first(where: { $0 <= preferred && Double($0 + 16_000) <= available }) else {
            throw VideoProcessingError.transcodeFailed(String(localized: "Target too small. Increase the size or shorten the video."))
        }
        return rate
    }

    func videoBudget(seconds: Double, audio: Int) -> Int? {
        guard let targetBytes, seconds.isFinite, seconds > 0 else { return nil }
        let available = Double(targetBytes) * 8 * 0.92 / seconds - Double(audio)
        return Int(min(1_000_000_000, max(16_000, available)))
    }

    public var resolution: ResolutionLimit = .original
    public init() {}
}

enum QualitySearch {
    static func run(minimum: CGFloat = 0, closeEnough: () -> Bool = { false }, _ fits: (CGFloat) throws -> Bool) rethrows {
        var low = minimum
        var high: CGFloat = 1
        for _ in 0..<6 {
            let quality = (low + high) / 2
            if try fits(quality) {
                low = quality
                if closeEnough() { break }
            } else {
                high = quality
            }
        }
    }
}

extension CompressionStrength {
    var minimumQuality: CGFloat {
        switch self {
        case .low: return 0.80
        case .medium: return 0.60
        case .high: return 0.40
        }
    }

    var audioRate: Int {
        switch self {
        case .low: return 192_000
        case .medium: return 128_000
        case .high: return 64_000
        }
    }

    func videoRate(size: CGSize, fps: Double, hevc: Bool) -> Int {
        let bits: Double
        switch self {
        case .low: bits = 0.15
        case .medium: bits = 0.12
        case .high: bits = 0.10
        }
        let pixels = Double(size.width * size.height)
        return Int(min(1_000_000_000, pixels * fps * bits * (hevc ? 0.6 : 1)))
    }
}
