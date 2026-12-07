import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Pictures kept for ARCs. A photo from the library can be 10 MB or more,
/// so what is kept is a downsized copy (long side 2048 pixels) plus a small
/// thumbnail for lists, both JPEG. Works the same on iPhone and Mac because
/// it only uses ImageIO.
enum TrackerPictures {
    static let fullSize = 2048
    static let thumbnailSize = 360

    static func fullURL(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id.uuidString).jpg")
    }

    static func thumbnailURL(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id.uuidString)-thumb.jpg")
    }

    /// Writes both sizes. Slow for big photos: call it off the main thread.
    static func store(_ bytes: Data, id: UUID, in folder: URL) -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let full = downsized(source, to: fullSize),
              let thumbnail = downsized(source, to: thumbnailSize),
              let fullJPEG = jpeg(full, quality: 0.85),
              let thumbnailJPEG = jpeg(thumbnail, quality: 0.8)
        else { return false }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try fullJPEG.write(to: fullURL(id, in: folder), options: .atomic)
            try thumbnailJPEG.write(to: thumbnailURL(id, in: folder), options: .atomic)
            return true
        } catch {
            remove(id, in: folder)
            return false
        }
    }

    /// True for bytes that are a picture ImageIO can read: a downloaded
    /// cover can turn out to be a web page saying "not found".
    static func canRead(_ bytes: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0 && CGImageSourceGetType(source) != nil
    }

    /// A small decoded copy for showing a picture that is not kept yet.
    /// Call it off the main thread.
    static func preview(_ bytes: Data, size: Int = thumbnailSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        return downsized(source, to: size)
    }

    static func remove(_ id: UUID, in folder: URL) {
        try? FileManager.default.removeItem(at: fullURL(id, in: folder))
        try? FileManager.default.removeItem(at: thumbnailURL(id, in: folder))
    }

    /// The picture at most `size` pixels on its long side, turned the way
    /// the camera meant.
    private static func downsized(_ source: CGImageSource, to size: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Reads a stored picture, decoded and ready to draw.
    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// Decoded thumbnails, so scrolling the list does not decode them again.
@MainActor
final class PictureCache {
    static let shared = PictureCache()

    private final class Box {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        // Thumbnails are small; a full picture is up to 16 MB decoded.
        cache.totalCostLimit = 80 * 1024 * 1024
        return cache
    }()

    func cached(_ url: URL) -> CGImage? {
        cache.object(forKey: url as NSURL)?.image
    }

    /// The picture, decoded off the main thread the first time.
    func image(_ url: URL) async -> CGImage? {
        if let hit = cached(url) { return hit }
        let decoded = await Task.detached(priority: .userInitiated) { () -> SendableImage? in
            TrackerPictures.load(url).map(SendableImage.init)
        }.value
        guard let image = decoded?.image else { return nil }
        cache.setObject(Box(image), forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    func forget(_ url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }
}

/// A decoded picture is never changed after it is made, so handing it
/// across threads is safe.
private struct SendableImage: @unchecked Sendable {
    let image: CGImage
}

/// A stored picture, filling its frame. Shows a soft placeholder while it
/// loads, which for a thumbnail is a few milliseconds.
struct StoredPicture: View {
    let url: URL
    var contentMode: ContentMode = .fill

    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image = image ?? PictureCache.shared.cached(url) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) {
            image = await PictureCache.shared.image(url)
        }
    }
}
