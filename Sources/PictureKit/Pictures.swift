import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum PictureError: Error, Equatable, Sendable {
    /// Not a picture ImageIO can read, or one it couldn't write.
    case unreadable
    /// Bigger than `Pictures.largestFile` or `Pictures.largestPixels`: refused before it's decoded.
    case tooLarge
}

/// What a picture is, read from its header without decoding it.
public struct PictureInfo: Sendable, Hashable {
    public var width: Int
    public var height: Int
    /// "public.heic", "public.png"…
    public var type: UTType?
    /// EXIF orientation, 1 when upright.
    public var orientation: Int
    public var hasAlpha: Bool

    public var longSide: Int { max(width, height) }
    public var isUpright: Bool { orientation == 1 }
    /// Width after applying EXIF orientation (EXIF 5–8 swap width and height).
    public var uprightWidth: Int { (5...8).contains(orientation) ? height : width }
    /// Height after applying EXIF orientation (EXIF 5–8 swap width and height).
    public var uprightHeight: Int { (5...8).contains(orientation) ? width : height }
}

/// A picture after `Pictures.convert`.
public struct ConvertedPicture: Sendable, Equatable {
    public var data: Data
    public var width: Int
    public var height: Int
    public var type: UTType
    /// False when the original bytes were kept: already in the style, or smaller as they were.
    public var converted: Bool

    /// "heic", "png", "jpg"… for the file it's written to.
    public var fileExtension: String {
        if type.conforms(to: .jpeg) { return "jpg" }
        return type.preferredFilenameExtension ?? "png"
    }
}

/// Reads, converts and scales pictures with ImageIO, which never holds the full bitmap when it only needs a smaller one.
/// Every function here is safe to call from any thread; call them off the main thread for anything bigger than an icon.
public enum Pictures {
    /// Past this, a file is refused before it's read: no photo or artwork comes near it.
    public static let largestFile = 200 * 1024 * 1024
    /// 20,000 by 20,000. A bigger picture would take too much memory to scale.
    public static let largestPixels = 400_000_000

    // MARK: Reading

    public static func info(_ data: Data) -> PictureInfo? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap(info)
    }

    public static func info(at url: URL) -> PictureInfo? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary).flatMap(info)
    }

    static func info(_ source: CGImageSource) -> PictureInfo? {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return PictureInfo(width: width, height: height,
                           type: CGImageSourceGetType(source).flatMap { UTType($0 as String) },
                           orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                           hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false)
    }

    /// Whether a picture has several animation frames (an animated GIF, APNG, WebP or HEIC sequence; multi-size icons
    /// and multi-page TIFFs are not animations). `convert` keeps animations as they are.
    public static func isAnimated(_ data: Data) -> Bool {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary).map(isAnimated) ?? false
    }

    public static func isAnimated(at url: URL) -> Bool {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary).map(isAnimated) ?? false
    }

    static func isAnimated(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 1 else { return false }
        guard let id = CGImageSourceGetType(source) as String?, let type = UTType(id) else { return true }
        // Multi-size icon containers (.ico, .icns) and multi-page TIFFs have count > 1 without being animated.
        return !type.conforms(to: .ico) && !type.conforms(to: .icns) && !type.conforms(to: .tiff)
    }

    // MARK: Thumbnails

    /// The picture decoded at most `maxPixels` on its longest side, turned upright. Nil when it can't be read
    /// or exceeds `largestFile` / `largestPixels`.
    public static func thumbnail(at url: URL, maxPixels: Int) -> CGImage? {
        guard maxPixels > 0, fileSizeWithinLimit(url) else { return nil }
        return CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail($0, maxPixels: maxPixels) }
    }

    public static func thumbnail(of data: Data, maxPixels: Int) -> CGImage? {
        guard maxPixels > 0, data.count <= largestFile else { return nil }
        return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail($0, maxPixels: maxPixels) }
    }

    /// The picture decoded just big enough to fill `width` × `height` pixels when cropped, as a cell drawn with
    /// `.fill` needs: a wide picture in a square tile is decoded by its short side, so the crop stays sharp.
    public static func thumbnail(at url: URL, filling width: Int, _ height: Int) -> CGImage? {
        guard width > 0, height > 0, fileSizeWithinLimit(url) else { return nil }
        return CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail($0, filling: width, height) }
    }

    public static func thumbnail(of data: Data, filling width: Int, _ height: Int) -> CGImage? {
        guard width > 0, height > 0, data.count <= largestFile else { return nil }
        return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail($0, filling: width, height) }
    }

    public static func thumbnail(_ source: CGImageSource, filling width: Int, _ height: Int) -> CGImage? {
        guard width > 0, height > 0, let info = info(source), info.width <= largestPixels / info.height else { return nil }
        let (w, h) = (info.uprightWidth, info.uprightHeight)
        let scale = min(1, max(Double(width) / Double(w), Double(height) / Double(h)))
        return thumbnail(source, maxPixels: max(1, Int((Double(max(w, h)) * scale).rounded(.up))))
    }

    /// Whether a picture is empty: every pixel clear (a logo that failed to render, an empty frame). Nil when it
    /// can't be read or exceeds `largestFile` / `largestPixels`.
    public static func isBlank(_ data: Data) -> Bool? {
        guard data.count <= largestFile,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return isBlank(source)
    }

    public static func isBlank(at url: URL) -> Bool? {
        guard fileSizeWithinLimit(url),
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return isBlank(source)
    }

    private static func isBlank(_ source: CGImageSource) -> Bool? {
        guard let info = info(source), info.width <= largestPixels / info.height else { return nil }
        if !info.hasAlpha { return false }
        // Lossy alpha (HEIC, WebP) can leave alpha 1–8 on a clear image; lossless formats are strictly 0.
        let isLossyAlpha = info.type.map { $0.conforms(to: .heic) || $0.conforms(to: .webP) } ?? false
        let threshold: UInt8 = isLossyAlpha ? 8 : 0
        // Sample at up to 512 px so small opaque details on large transparent canvases aren't averaged away.
        return thumbnail(source, maxPixels: min(info.longSide, 512)).map { isBlank($0, threshold: threshold) }
    }

    static func isBlank(_ image: CGImage, threshold: UInt8 = 8) -> Bool {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) { return false }
        let (w, h) = (image.width, image.height)
        guard w > 0, h > 0, w <= largestPixels / h,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return false }
        context.clear(CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for index in stride(from: 3, to: w * h * 4, by: 4) {
            if pixels[index] > threshold { return false }
        }
        return true
    }

    public static func thumbnail(_ source: CGImageSource, maxPixels: Int) -> CGImage? {
        guard maxPixels > 0, let info = info(source), info.width <= largestPixels / info.height else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func fileSizeWithinLimit(_ url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return true }
        return size <= largestFile
    }

    // MARK: Converting

    /// The picture in `style`: scaled down to its long side, turned upright, encoded in its format. The original bytes
    /// come back unchanged when they already match the style, or, with `onlyWhenSmaller`, when converting wouldn't
    /// make them smaller, as long as their type has a file extension (a Windows cursor is always converted). Throws
    /// for data that isn't a picture, an invalid `longSide <= 0`, or one too big to decode safely.
    public static func convert(_ data: Data, to style: PictureStyle) throws -> ConvertedPicture {
        try convert(data, to: style, checkCancellation: {})
    }

    /// Async version of `convert(_:to:)` that runs off the caller's actor and checks for task cancellation.
    public static func convertAsync(_ data: Data, to style: PictureStyle) async throws -> ConvertedPicture {
        try Task.checkCancellation()
        return try convert(data, to: style, checkCancellation: { try Task.checkCancellation() })
    }

    private static func convert(_ data: Data, to style: PictureStyle, checkCancellation: () throws -> Void) throws -> ConvertedPicture {
        if let longSide = style.longSide, longSide <= 0 { throw PictureError.unreadable }
        guard data.count <= largestFile else { throw PictureError.tooLarge }
        try checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = info(source) else { throw PictureError.unreadable }
        guard info.width <= largestPixels / info.height else { throw PictureError.tooLarge }
        let fits = info.isUpright && style.longSide.map { info.longSide <= $0 } ?? true
        // Bytes of a type with no file extension are always converted: kept, they would be named as another type.
        let original = info.type.flatMap { hasFileExtension($0) ? $0 : nil }.map {
            ConvertedPicture(data: data, width: info.width, height: info.height, type: $0, converted: false)
        }
        if fits, isAlready(info, source: source, data: data, in: style), let original { return original }
        // Converting keeps one frame: a moving GIF or PNG stays as it is.
        if isAnimated(source), let original { return original }

        try checkCancellation()
        let side = min(style.longSide ?? info.longSide, info.longSide)
        guard let decoded = thumbnail(source, maxPixels: side) else { throw PictureError.unreadable }
        try checkCancellation()
        guard let prepared = prepare(decoded, for: style.format) else { throw PictureError.unreadable }
        try checkCancellation()
        guard let encoded = encode(prepared, as: style.format, quality: style.quality, recordQuality: true) else {
            throw PictureError.unreadable
        }
        try checkCancellation()
        if style.onlyWhenSmaller, fits, encoded.count >= data.count, let original { return original }
        return ConvertedPicture(data: encoded, width: prepared.width, height: prepared.height, type: style.format.type, converted: true)
    }

    /// Whether a type has a file extension to name a file of it: not a Windows cursor, which ImageIO reads but
    /// UTType doesn't know.
    static func hasFileExtension(_ type: UTType) -> Bool { type.preferredFilenameExtension != nil }

    private static let metadataNamespace = "https://matguitarist.com/picturekit/1.0/"
    private static let metadataPrefix = "picturekit"
    private static let qualityPath = "picturekit:quality"

    private static func encodedQuality(of source: CGImageSource) -> Double? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let raw = CGImageMetadataCopyStringValueWithPath(metadata, nil, qualityPath as CFString) as String? else {
            return nil
        }
        return Double(raw)
    }

    /// Already in the style's format, and, for a lossy one, either already encoded at the same quality or
    /// (when `onlyWhenSmaller`) light enough to have been compressed: it isn't done twice.
    private static func isAlready(_ info: PictureInfo, source: CGImageSource, data: Data, in style: PictureStyle) -> Bool {
        guard info.type?.conforms(to: style.format.type) == true else { return false }
        guard style.format.isLossy else { return true }
        if let recorded = encodedQuality(of: source), abs(recorded - style.quality) < 0.005 {
            return true
        }
        guard style.onlyWhenSmaller else { return false }
        // A compressed photo is well under a byte a pixel (plus a few KB of container overhead for tiny pictures);
        // a HEIC saved at full quality isn't.
        return Double(data.count) <= Double(info.width) * Double(info.height) * 0.5 + 4096
    }

    /// A picture already decoded (from the camera, the pasteboard, a drawing) in `style`. `orientation` is its EXIF
    /// orientation, 1 when it's upright already: a camera's picture is often stored sideways.
    /// Always converted: there are no original bytes to keep. Drawn once into a bitmap of the final size, turned and
    /// scaled on the way, then encoded.
    public static func convert(_ image: CGImage, orientation: Int = 1, to style: PictureStyle) throws -> ConvertedPicture {
        try convert(image, orientation: orientation, to: style, checkCancellation: {})
    }

    /// Async version of `convert(_:orientation:to:)` that runs off the caller's actor and checks for task cancellation.
    public static func convertAsync(_ image: CGImage, orientation: Int = 1, to style: PictureStyle) async throws -> ConvertedPicture {
        try Task.checkCancellation()
        return try convert(image, orientation: orientation, to: style, checkCancellation: { try Task.checkCancellation() })
    }

    private static func convert(_ image: CGImage, orientation: Int, to style: PictureStyle, checkCancellation: () throws -> Void) throws -> ConvertedPicture {
        if let longSide = style.longSide, longSide <= 0 { throw PictureError.unreadable }
        let (w, h) = (image.width, image.height)
        guard w > 0, h > 0 else { throw PictureError.unreadable }
        guard w <= largestPixels / h else { throw PictureError.tooLarge }
        try checkCancellation()
        let orientation = (1...8).contains(orientation) ? orientation : 1
        // Upright size: EXIF 5 to 8 swap the sides.
        let (uprightWidth, uprightHeight) = orientation >= 5 ? (h, w) : (w, h)
        let longSide = max(w, h)
        let scale = Double(min(style.longSide ?? longSide, longSide)) / Double(longSide)
        let width = max(1, Int((Double(uprightWidth) * scale).rounded()))
        let height = max(1, Int((Double(uprightHeight) * scale).rounded()))

        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) || style.format == .jpeg
        guard let context = makeRGBContext(width: width, height: height, colorSpace: image.colorSpace, opaque: opaque) else {
            throw PictureError.unreadable
        }
        if style.format == .jpeg && ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.interpolationQuality = .high
        context.scaleBy(x: CGFloat(width) / CGFloat(uprightWidth), y: CGFloat(height) / CGFloat(uprightHeight))
        context.concatenate(upright(orientation, width: CGFloat(w), height: CGFloat(h)))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        try checkCancellation()
        guard let drawn = context.makeImage(),
              let encoded = encode(drawn, as: style.format, quality: style.quality, recordQuality: true) else {
            throw PictureError.unreadable
        }
        try checkCancellation()
        return ConvertedPicture(data: encoded, width: width, height: height, type: style.format.type, converted: true)
    }

    /// What turns a `width` × `height` picture stored with an EXIF orientation upright, in Core Graphics' coordinates
    /// (origin at the bottom left).
    static func upright(_ orientation: Int, width w: CGFloat, height h: CGFloat) -> CGAffineTransform {
        switch orientation {
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)     // mirrored
        case 3: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)    // upside down
        case 4: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)     // mirrored upside down
        case 5: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)    // transposed
        case 6: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)     // turned a quarter clockwise
        case 7: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)      // transversed
        case 8: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)     // turned a quarter counterclockwise
        default: .identity
        }
    }

    /// Encodes a decoded picture. Nil when ImageIO can't write it.
    public static func encode(_ image: CGImage, as format: PictureStyle.Format, quality: Double = 0.8) -> Data? {
        encode(image, as: format, quality: quality, recordQuality: false)
    }

    static func encode(_ image: CGImage, as format: PictureStyle.Format, quality: Double, recordQuality: Bool) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, format.type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = format.isLossy ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
        if recordQuality && format.isLossy, let metadata = qualityMetadata(quality) {
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, options as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func qualityMetadata(_ quality: Double) -> CGImageMetadata? {
        let metadata = CGImageMetadataCreateMutable()
        guard CGImageMetadataRegisterNamespaceForPrefix(metadata, metadataNamespace as CFString, metadataPrefix as CFString, nil) else { return nil }
        let formatted = String(format: "%.3f", quality) as CFString
        guard CGImageMetadataSetValueWithPath(metadata, nil, qualityPath as CFString, formatted) else { return nil }
        return metadata
    }

    /// Whether a color space uses extended range, HDR transfer function, or linear gamma —
    /// none of which should be passed directly to an 8-bpc integer CGContext.
    static func isLinearOrExtended(_ space: CGColorSpace) -> Bool {
        if CGColorSpaceUsesExtendedRange(space) || CGColorSpaceUsesITUR_2100TF(space) { return true }
        guard let name = space.name else { return false }
        return name == CGColorSpace.linearSRGB
            || name == CGColorSpace.linearDisplayP3
            || name == CGColorSpace.genericRGBLinear
    }

    /// An 8-bpc-safe RGB color space matching `colorSpace`'s gamut (Display P3 for wide-gamut RGB,
    /// preserving standard RGB spaces like sRGB/Display P3, sRGB for non-RGB or fallback).
    static func outputColorSpace(for colorSpace: CGColorSpace?) -> CGColorSpace {
        if let space = colorSpace, space.model == .rgb {
            if isLinearOrExtended(space) {
                if space.isWideGamutRGB, let p3 = CGColorSpace(name: CGColorSpace.displayP3) { return p3 }
                if let sRGB = CGColorSpace(name: CGColorSpace.sRGB) { return sRGB }
            }
            return space
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Creates an 8-bpc integer RGB CGContext for `colorSpace`, falling back to Display P3 / sRGB
    /// if CoreGraphics refuses an exotic RGB profile.
    static func makeRGBContext(width: Int, height: Int, colorSpace: CGColorSpace?, opaque: Bool) -> CGContext? {
        let bitmapInfo = (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        let primary = outputColorSpace(for: colorSpace)
        if let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: primary, bitmapInfo: bitmapInfo) {
            return context
        }
        if colorSpace?.isWideGamutRGB == true,
           let p3 = CGColorSpace(name: CGColorSpace.displayP3),
           let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: p3, bitmapInfo: bitmapInfo) {
            return context
        }
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: sRGB, bitmapInfo: bitmapInfo)
    }

    /// Prepares a decoded picture for `format`: non-RGB color spaces (grayscale, CMYK, indexed, Lab, …)
    /// and extended/linear/HDR or >8-bpc/float RGB are redrawn into an 8-bpc RGB context (HEIC fails on CMYK
    /// and writes gray with transparency all clear, as with Steam's Hollow Knight logo in Attic), and
    /// transparency is flattened onto white for JPEG.
    static func prepare(_ image: CGImage, for format: PictureStyle.Format) -> CGImage? {
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let flatten = format == .jpeg && hasAlpha
        let nonRGB = image.colorSpace?.model != .rgb
        let needsBitOrSpaceConversion = (image.colorSpace.map(isLinearOrExtended) ?? false)
            || image.bitsPerComponent > 8
            || image.bitmapInfo.contains(.floatComponents)
        guard flatten || nonRGB || needsBitOrSpaceConversion else { return image }
        let opaque = !hasAlpha || flatten
        guard let context = makeRGBContext(width: image.width, height: image.height, colorSpace: image.colorSpace, opaque: opaque) else {
            return nil
        }
        if flatten {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
