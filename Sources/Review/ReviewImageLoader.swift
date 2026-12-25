import CoreGraphics
import Foundation
import ImageIO

/// The cache contains only display previews. Full-size pixels live with the
/// current selection and are released when the user navigates away.
actor ReviewImageLoader {
    struct Frame: Sendable {
        let pixels: CGImage
        let size: CGSize
        var needsDetail: Bool {
            CGFloat(pixels.width) < size.width || CGFloat(pixels.height) < size.height
        }
    }

    private final class Entry {
        let frame: Frame
        init(_ frame: Frame) { self.frame = frame }
    }

    private let previews = NSCache<NSString, Entry>()
    private let previewLimit: Int

    init(previewLimit: Int = 2048) {
        self.previewLimit = previewLimit
        previews.countLimit = 8
        previews.totalCostLimit = 48 * 1024 * 1024
    }

    func load(_ url: URL?, detail: Bool = false) -> Frame? {
        guard !Task.isCancelled, let url, url.isFileURL else { return nil }
        return autoreleasepool {
            guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
            let key = "\(url.path):\(info.fileSize ?? 0):\(info.contentModificationDate?.timeIntervalSince1970 ?? 0)" as NSString
            if !detail, let hit = previews.object(forKey: key) { return hit.frame }

            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
            let swapped = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            let size = CGSize(width: swapped ? height : width, height: swapped ? width : height)
            let longest = max(width, height)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: detail ? longest : min(previewLimit, longest),
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), !Task.isCancelled else { return nil }
            let frame = Frame(pixels: image, size: size)
            if !detail {
                previews.setObject(Entry(frame), forKey: key, cost: image.bytesPerRow * image.height)
            }
            return frame
        }
    }
}
