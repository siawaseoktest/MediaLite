import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum MediaFileImporter {
    enum Failure: LocalizedError {
        case unsupported, image, movie, animated

        var errorDescription: String? {
            switch self {
            case .unsupported: return String(localized: "Unsupported file type")
            case .image: return String(localized: "Unreadable image")
            case .movie: return String(localized: "No decodable video track")
            case .animated: return String(localized: "Animated images are unsupported")
            }
        }
    }

    static func validatePhoto(_ inputType: UTType, imageCount: Int) throws {
        if imageCount > 1 && (inputType == .gif || inputType == .webP || inputType == .png) {
            throw MediaFileImporter.Failure.animated
        }
        guard inputType.conforms(to: .jpeg) || inputType.conforms(to: .png) ||
              inputType.conforms(to: .heic) || inputType.conforms(to: .heif) else {
            throw PhotoCompressionError.unsupportedFormat(inputType.identifier)
        }
    }

    static func type(for suffix: String, photo: Bool) throws -> UTType {
        let ext = suffix.lowercased()
        guard !["m3u8", "m3u"].contains(ext),
              let type = UTType(filenameExtension: ext),
              photo ? type.conforms(to: .image) : type.conforms(to: .movie) else {
            throw Failure.unsupported
        }
        return type
    }

    private static func copy(_ url: URL, to destination: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unsupported }
        try FileManager.default.copyItem(at: url, to: destination)
    }

    static func load(_ url: URL, photo: Bool, files: TempFileManager) async throws -> MediaItem {
        let type: UTType = photo ? .image : (try Self.type(for: url.pathExtension, photo: false))
        let local = files.reserve(extension: url.pathExtension)
        do {
            try copy(url, to: local)
            try Task.checkCancellation()
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: local.path)
            let bytes = try local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if photo {
                guard let source = CGImageSourceCreateWithURL(local as CFURL, nil),
                      let identifier = CGImageSourceGetType(source),
                      let actual = UTType(identifier as String),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
                      let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { throw Failure.image }
                try validatePhoto(actual, imageCount: CGImageSourceGetCount(source))
                var item = MediaItem(url: local, format: actual, originalDimensions: CGSize(width: width, height: height),
                                 byteSize: Int64(bytes), state: .queued)
                item.originalFileName = url.lastPathComponent
                return item
            }
            if !FFmpegVideoTranscoder.requiresFFmpeg(local) {
                let asset = AVURLAsset(url: local)
                guard try await asset.load(.isPlayable) else { throw Failure.movie }
            }
            let info = try await VideoProcessorService().inspectVideo(at: local)
            var item = MediaItem(url: local, format: type, originalDimensions: info.naturalSize,
                             duration: info.duration, byteSize: Int64(bytes), state: .queued)
            item.originalFileName = url.lastPathComponent
            return item
        } catch {
            try? files.cleanupTempFile(at: local)
            throw error
        }
    }
}
