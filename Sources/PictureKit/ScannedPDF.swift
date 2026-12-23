import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shrinks heavy scanned PDFs (game manuals, invoices, schematics) by redrawing each page as a JPEG, which keeps
/// scanned text sharp at full screen. Text PDFs are left alone: they are light already.
public enum ScannedPDF {
    /// Written as the PDF's Creator, so a file is never redone.
    public static let creator = "PictureKit"
    /// Set on a PDF that didn't get smaller, for the same reason.
    public static let checkedAttribute = "com.matguitarist.picturekit.pdf-checked"
    /// Scans heavier than this per page are worth redoing: a cartridge-era manual is 50–80 KB a page.
    public static let heavyBytesPerPage = 150_000

    /// Whether a PDF is a heavy scan not tried yet. A PDF with a password (to open it, or only to limit printing and
    /// copying) isn't: redrawn, a locked one would come out as white pages and a restricted one would lose its
    /// limits. A PDF with text in it (fonts on any page: a schematic, a datasheet,
    /// a scan with a searchable text layer) isn't, since redrawing it as pictures would lose that text; pass
    /// `allowText` to shrink those too. `alsoChecked` and `alsoCreators` take an app's own older marks.
    public static func isWorthShrinking(_ url: URL, allowText: Bool = false, alsoChecked: [String] = [], alsoCreators: [String] = []) -> Bool {
        guard url.pathExtension.lowercased() == "pdf",
              !([checkedAttribute] + alsoChecked).contains(where: { PictureFile.hasAttribute($0, url) }),
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              let document = CGPDFDocument(url as CFURL), !document.isEncrypted, document.numberOfPages > 0,
              !([creator] + alsoCreators).contains(Self.creator(of: document) ?? ""),
              size / document.numberOfPages > heavyBytesPerPage else { return false }
        return allowText || !hasText(document)
    }

    /// Whether any page uses a font, the sign of text a reader can select and search: in its own resources, those it
    /// inherits from the page tree, or those of a form it draws.
    public static func hasText(_ url: URL) -> Bool {
        CGPDFDocument(url as CFURL).map(hasText) ?? false
    }

    static func hasText(_ document: CGPDFDocument) -> Bool {
        guard document.numberOfPages > 0 else { return false }
        for number in 1...document.numberOfPages {
            guard let page = document.page(at: number)?.dictionary, let resources = resources(of: page) else { continue }
            var seen = Set<CGPDFDictionaryRef>()
            if usesFont(resources, seen: &seen) { return true }
        }
        return false
    }

    /// A page's resources: its own, or, when it has none, those of the nearest Pages node above it, which it inherits.
    static func resources(of page: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var node = page
        // A page tree is never this deep; a broken one that loops ends here.
        for _ in 0..<64 {
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(node, "Resources", &resources), let resources { return resources }
            var parent: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(node, "Parent", &parent), let parent else { return nil }
            node = parent
        }
        return nil
    }

    /// Whether resources name a font, themselves or in a form (a Form XObject, which has resources of its own)
    /// they draw. `seen` keeps a form that draws itself from looping.
    static func usesFont(_ resources: CGPDFDictionaryRef, seen: inout Set<CGPDFDictionaryRef>) -> Bool {
        guard seen.insert(resources).inserted, seen.count < 1000 else { return false }
        var fonts: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts, CGPDFDictionaryGetCount(fonts) > 0 { return true }
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return false }
        var forms: [CGPDFDictionaryRef] = []
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            var stream: CGPDFStreamRef?
            var subtype: UnsafePointer<CChar>?
            var formResources: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream, let dictionary = CGPDFStreamGetDictionary(stream),
               CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype, String(cString: subtype) == "Form",
               CGPDFDictionaryGetDictionary(dictionary, "Resources", &formResources), let formResources {
                forms.append(formResources)
            }
            return true
        }, nil)
        return forms.contains { usesFont($0, seen: &seen) }
    }

    /// Redraws each page at `dpi` as a JPEG. The new file replaces the old one (which goes per `original`; `.keep`
    /// keeps it beside as `<name>.original.pdf`) only when it's at most `keepBelow` of its size; otherwise, and for a
    /// PDF that can't be read or has a password, the PDF is marked as tried. Returns whether it was replaced.
    @discardableResult
    public static func shrink(_ url: URL, dpi: Double = 150, quality: Double = 0.7, keepBelow: Double = 0.6,
                              original: Disposal = .trash) -> Bool {
        (try? shrinkImpl(url, dpi: dpi, quality: quality, keepBelow: keepBelow, original: original,
                         progress: nil, checkCancellation: {})) ?? false
    }

    /// Async, cancellable version of `shrink`: checks `Task.checkCancellation()` before each page and reports
    /// `(completedPages, totalPages)` to `progress` as pages are redrawn. Throws `CancellationError` if cancelled,
    /// leaving the original PDF untouched and unmarked.
    @discardableResult
    public static func shrinkAsync(_ url: URL, dpi: Double = 150, quality: Double = 0.7, keepBelow: Double = 0.6,
                                   original: Disposal = .trash,
                                   progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Bool {
        try Task.checkCancellation()
        return try shrinkImpl(url, dpi: dpi, quality: quality, keepBelow: keepBelow, original: original,
                              progress: progress, checkCancellation: { try Task.checkCancellation() })
    }

    private static func shrinkImpl(_ url: URL, dpi: Double, quality: Double, keepBelow: Double,
                                   original: Disposal, progress: (@Sendable (Int, Int) -> Void)?,
                                   checkCancellation: () throws -> Void) throws -> Bool {
        try checkCancellation()
        let fileManager = FileManager.default
        guard let document = CGPDFDocument(url as CFURL), !document.isEncrypted, document.numberOfPages > 0,
              let before = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            if fileManager.fileExists(atPath: url.path) { PictureFile.mark(url, attribute: checkedAttribute) }
            return false
        }
        let kept = url.deletingPathExtension().appendingPathExtension("original.pdf")
        if original == .keep && fileManager.fileExists(atPath: kept.path) {
            return false
        }
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).pdf")
        defer { try? fileManager.removeItem(at: temporary) }
        guard try redraw(document, to: temporary, dpi: dpi, quality: quality,
                         progress: progress, checkCancellation: checkCancellation),
              let after = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              Double(after) <= Double(before) * keepBelow else {
            PictureFile.mark(url, attribute: checkedAttribute)
            return false
        }
        try checkCancellation()
        // Swapped in whole: the original is let go only once the new file is in its place.
        let replaced: Bool
        if original == .keep {
            if fileManager.fileExists(atPath: kept.path) {
                return false
            }
            replaced = (try? fileManager.replaceItemAt(url, withItemAt: temporary, backupItemName: kept.lastPathComponent,
                                                       options: .withoutDeletingBackupItem)) != nil
        } else {
            replaced = (try? original.replace(url, with: temporary)) != nil
        }
        // A folder that can't take the new file would refuse it every time.
        if !replaced { PictureFile.mark(url, attribute: checkedAttribute) }
        return replaced
    }

    static func redraw(_ document: CGPDFDocument, to destination: URL, dpi: Double, quality: Double,
                       progress: (@Sendable (Int, Int) -> Void)? = nil,
                       checkCancellation: () throws -> Void = {}) throws -> Bool {
        var info: [CFString: Any] = [kCGPDFContextCreator: creator]
        if let title = infoString("Title", of: document) { info[kCGPDFContextTitle] = title }
        if let author = infoString("Author", of: document) { info[kCGPDFContextAuthor] = author }
        if let subject = infoString("Subject", of: document) { info[kCGPDFContextSubject] = subject }
        guard let output = CGContext(destination as CFURL, mediaBox: nil, info as CFDictionary),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        defer { output.closePDF() }
        let scale = dpi / 72
        let total = document.numberOfPages
        for number in 1...total {
            try checkCancellation()
            // Each page's bitmap, JPEG and image let go before the next: a long manual otherwise piles them all up.
            let drawn = autoreleasepool { drawPage(number, of: document, into: output, scale: scale, space: sRGB, quality: quality) }
            guard drawn else { return false }
            progress?(number, total)
        }
        return true
    }

    private static func drawPage(_ number: Int, of document: CGPDFDocument, into output: CGContext, scale: Double,
                                 space sRGB: CGColorSpace, quality: Double) -> Bool {
        guard let page = document.page(at: number) else { return false }
        let crop = page.getBoxRect(.cropBox)
        let media = page.getBoxRect(.mediaBox)
        let (pdfBox, box): (CGPDFBox, CGRect) = (crop.width > 0 && crop.height > 0) ? (.cropBox, crop) : (.mediaBox, media)
        let angle = ((page.rotationAngle % 360) + 360) % 360
        let pageSize = (angle == 90 || angle == 270) ? CGSize(width: box.height, height: box.width) : box.size
        let (width, height) = (Int((pageSize.width * scale).rounded()), Int((pageSize.height * scale).rounded()))
        guard width > 0, height > 0, width <= Pictures.largestPixels / height,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.concatenate(page.getDrawingTransform(pdfBox, rect: CGRect(x: 0, y: 0, width: width, height: height),
                                                    rotate: 0, preserveAspectRatio: true))
        bitmap.drawPDFPage(page)
        guard let rendered = bitmap.makeImage(),
              let jpeg = Pictures.encode(rendered, as: .jpeg, quality: quality),
              let provider = CGDataProvider(data: jpeg as CFData),
              let image = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return false }
        var pageBox = CGRect(origin: .zero, size: pageSize)
        output.beginPage(mediaBox: &pageBox)
        output.draw(image, in: pageBox)
        output.endPage()
        return true
    }

    static func creator(of document: CGPDFDocument) -> String? { infoString("Creator", of: document) }

    private static func infoString(_ key: String, of document: CGPDFDocument) -> String? {
        var value: CGPDFStringRef?
        guard let info = document.info, CGPDFDictionaryGetString(info, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }
}
