import AppKit
import CoreGraphics
import Foundation
import GitKit
import ImageIO
import UniformTypeIdentifiers

/// 解码好的位图。`CGImage` 本身不可变，包一层给它 `Sendable`，好从后台加载交回主线程。
nonisolated final class DiffImage: @unchecked Sendable {
    let cgImage: CGImage

    init(_ cgImage: CGImage) {
        self.cgImage = cgImage
    }
}

/// 图片 diff 的一侧。
nonisolated struct DiffImageSide: Sendable {
    /// 降采样后的位图；解码失败为 `nil`。
    var image: DiffImage?
    /// 原图像素尺寸（降采样前，已按 EXIF 方向转正）；解码失败为 0。
    var pixelWidth: Int
    var pixelHeight: Int
    var byteCount: Int

    var decoded: Bool { image != nil }
}

/// 图片 diff：旧 / 新两侧（新增文件没有旧侧，删除文件没有新侧）。
nonisolated struct DiffImagePair: Sendable {
    let id = UUID()
    var path: String
    var old: DiffImageSide?
    var new: DiffImageSide?

    /// 字节数变化（两侧都在时）。
    var byteDelta: Int? {
        guard let old, let new else { return nil }
        return new.byteCount - old.byteCount
    }
}

nonisolated enum DiffImageFormat {
    /// 位图（及 PDF 首页），二进制 diff 时按图片显示。
    static let rasterExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff", "ico", "icns", "avif", "pdf",
    ]
    /// 文本格式的矢量图：默认按文本 diff，工具栏可切成按图片看。
    static let textExtensions: Set<String> = ["svg"]

    static func pathExtension(_ path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    static func isRaster(_ path: String) -> Bool { rasterExtensions.contains(pathExtension(path)) }
    static func canShowAsImage(_ path: String) -> Bool { textExtensions.contains(pathExtension(path)) }
}

/// 解码与降采样：位图走 ImageIO 的缩略图（不解整张大图），PDF / SVG 走 `NSImage` 再画到限定尺寸。
/// 都在后台跑，结果只有 `CGImage`。
nonisolated enum DiffImageDecoder {
    /// 降采样后长边的像素上限（显示区远小于它，大图解码只付这么多内存）。
    static let maxPixelSize = 2048

    static func decode(_ data: Data, path: String, maxPixelSize: Int = maxPixelSize) -> DiffImageSide {
        let failed = DiffImageSide(image: nil, pixelWidth: 0, pixelHeight: 0, byteCount: data.count)
        let ext = DiffImageFormat.pathExtension(path)
        if ext == "pdf" || ext == "svg" {
            return decodeVector(data, maxPixelSize: maxPixelSize) ?? failed
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0
        else { return decodeVector(data, maxPixelSize: maxPixelSize) ?? failed }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        // EXIF 方向 5–8 是转了 90°：显示尺寸宽高对调。
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
            swap(&width, &height)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return failed }
        if width == 0 || height == 0 {
            width = image.width
            height = image.height
        }
        return DiffImageSide(image: DiffImage(image), pixelWidth: width, pixelHeight: height, byteCount: data.count)
    }

    /// PDF（首页）/ SVG：`NSImage` 认得的矢量格式，画到长边不超过上限的位图里。
    private static func decodeVector(_ data: Data, maxPixelSize: Int) -> DiffImageSide? {
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let size = image.size
        let scale = min(1, CGFloat(maxPixelSize) / max(size.width, size.height)) * (max(size.width, size.height) < 512 ? 2 : 1)
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        return DiffImageSide(image: DiffImage(cgImage), pixelWidth: Int(size.width.rounded()), pixelHeight: Int(size.height.rounded()),
                             byteCount: data.count)
    }
}

/// 图片文件：二进制位图 / PDF，以及请求里要求按图片看的 SVG。新旧两侧按比较对象读字节
/// （`DiffBlobSource.sides`），后台降采样。只改模式 / 只改名（没有内容改动）不接管，留给默认占位。
nonisolated struct DiffImageClassifier: DiffContentClassifier {
    func content(for file: GitFileDiff, context: DiffClassifierContext) async throws -> DiffContent? {
        let path = file.path
        let isRaster = DiffImageFormat.isRaster(path)
        let isVector = DiffImageFormat.canShowAsImage(path) && context.request.preferImage
        guard isRaster || isVector else { return nil }
        guard file.isBinary || !file.hunks.isEmpty || file.change == .added || file.change == .deleted else { return nil }
        let sides = DiffBlobSource.sides(for: context.request.target, file: file)
        let repository = context.request.repository
        let client = context.client
        async let oldData = sides.old?.read(repository: repository, client: client)
        async let newData = sides.new?.read(repository: repository, client: client)
        let (old, new) = try await (oldData, newData)
        try Task.checkCancellation()
        guard old != nil || new != nil else { return nil }
        return .image(DiffImagePair(
            path: path,
            old: old.map { DiffImageDecoder.decode($0, path: file.oldPath ?? path) },
            new: new.map { DiffImageDecoder.decode($0, path: path) }
        ))
    }
}
