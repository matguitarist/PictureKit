import CoreGraphics
import Foundation
import Testing
@testable import PictureKit

/// A one-page PDF with a scan drawn in at full resolution, as a scanner writes it.
private func scannedPDF(_ url: URL, pixels: Int, userPassword: String? = nil, ownerPassword: String? = nil) {
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    var info: [CFString: Any] = [:]
    if let userPassword { info[kCGPDFContextUserPassword] = userPassword }
    if let ownerPassword { info[kCGPDFContextOwnerPassword] = ownerPassword }
    let context = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary)!
    context.beginPage(mediaBox: &box)
    context.draw(Samples.photo(width: pixels, height: pixels * 792 / 612), in: box)
    context.endPage()
    context.closePDF()
}

@Test func aHeavyScanIsShrunkOnceAndALightOneIsLeftAlone() throws {
    let folder = Samples.folder()
    let heavy = folder.appending(path: "manual.pdf")
    scannedPDF(heavy, pixels: 2400)
    #expect(ScannedPDF.isWorthShrinking(heavy))
    #expect(ScannedPDF.shrink(heavy, original: .delete))
    #expect(!ScannedPDF.isWorthShrinking(heavy))
    #expect(CGPDFDocument(heavy as CFURL)?.numberOfPages == 1)

    let light = folder.appending(path: "note.pdf")
    scannedPDF(light, pixels: 120)
    #expect(!ScannedPDF.isWorthShrinking(light))
}

@Test func aShrunkScanKeepsItsCreationDate() throws {
    let heavy = Samples.folder().appending(path: "manual.pdf")
    scannedPDF(heavy, pixels: 2400)
    let created = Date(timeIntervalSince1970: 1_000_000_000)
    try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: heavy.path)
    #expect(ScannedPDF.shrink(heavy, original: .delete))
    let after = try FileManager.default.attributesOfItem(atPath: heavy.path)[.creationDate] as? Date
    #expect(after == created)
}

@Test func aShrunkScanKeptAsItWasSitsBesideIt() throws {
    let folder = Samples.folder()
    let heavy = folder.appending(path: "manual.pdf")
    scannedPDF(heavy, pixels: 2400)
    let before = try Data(contentsOf: heavy)
    #expect(ScannedPDF.shrink(heavy, original: .keep))
    #expect(try Data(contentsOf: folder.appending(path: "manual.original.pdf")) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["manual.original.pdf", "manual.pdf"])
}

@Test func aPasswordProtectedPDFIsNeverRedrawnAsWhitePages() throws {
    let folder = Samples.folder()
    for (name, user, owner) in [("locked.pdf", "secret", "owner"), ("restricted.pdf", "", "owner")] {
        let pdf = folder.appending(path: name)
        scannedPDF(pdf, pixels: 2400, userPassword: user, ownerPassword: owner)
        let before = try Data(contentsOf: pdf)
        #expect(!ScannedPDF.isWorthShrinking(pdf), "\(name)")
        #expect(!ScannedPDF.shrink(pdf, original: .delete), "\(name)")
        #expect(try Data(contentsOf: pdf) == before, "\(name)")
        #expect(PictureFile.hasAttribute(ScannedPDF.checkedAttribute, pdf), "\(name)")
    }
}

@Test func aPDFThatCannotBeReadIsMarkedSoItIsNotRetried() throws {
    let broken = Samples.folder().appending(path: "broken.pdf")
    try Data(repeating: 0x25, count: 4096).write(to: broken)
    #expect(!ScannedPDF.shrink(broken, original: .delete))
    #expect(PictureFile.hasAttribute(ScannedPDF.checkedAttribute, broken))
}


/// A PDF written by hand, for structures CGContext doesn't write: resources on the page tree, fonts in forms.
private func handWrittenPDF(_ url: URL, _ objects: [String]) throws {
    var pdf = "%PDF-1.4\n"
    var offsets: [Int] = []
    for (index, object) in objects.enumerated() {
        offsets.append(pdf.utf8.count)
        pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
    }
    let xref = pdf.utf8.count
    pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for offset in offsets { pdf += String(format: "%010d 00000 n \n", offset) }
    pdf += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
    try Data(pdf.utf8).write(to: url)
}

private func stream(_ dictionary: String, _ content: String) -> String {
    "<< \(dictionary) /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
}

private let helvetica = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"

@Test func aFontInheritedFromThePageTreeIsText() throws {
    let url = Samples.folder().appending(path: "inherited.pdf")
    try handWrittenPDF(url, [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << /Font << /F1 4 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R >>",
        helvetica,
        stream("", "BT /F1 24 Tf 72 700 Td (U2 PMIC) Tj ET"),
    ])
    #expect(CGPDFDocument(url as CFURL)?.numberOfPages == 1)
    #expect(ScannedPDF.hasText(url))
}

@Test func aFontInsideAFormIsText() throws {
    let url = Samples.folder().appending(path: "form.pdf")
    try handWrittenPDF(url, [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /X1 6 0 R >> >> /Contents 5 0 R >>",
        helvetica,
        stream("", "/X1 Do"),
        stream("/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /XObject << /X2 7 0 R >> >>", "/X2 Do"),
        stream("/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >>", "BT /F1 24 Tf 72 700 Td (U2) Tj ET"),
    ])
    #expect(CGPDFDocument(url as CFURL)?.numberOfPages == 1)
    #expect(ScannedPDF.hasText(url))
}

@Test func aFormThatDrawsItselfIsNotTextAndEnds() throws {
    let url = Samples.folder().appending(path: "loop.pdf")
    try handWrittenPDF(url, [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /X1 5 0 R >> >> /Contents 4 0 R >>",
        stream("", "/X1 Do"),
        stream("/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /XObject << /X1 5 0 R >> >>", "0 0 m 1 1 l S"),
    ])
    #expect(CGPDFDocument(url as CFURL)?.numberOfPages == 1)
    #expect(!ScannedPDF.hasText(url))
}

@Test func everyPageOfALongScanIsRedrawnAtItsOwnSize() throws {
    let url = Samples.folder().appending(path: "manual.pdf")
    let sizes = [CGSize(width: 612, height: 792), CGSize(width: 842, height: 595), CGSize(width: 612, height: 792)]
    let context = CGContext(url as CFURL, mediaBox: nil, nil)!
    for size in sizes {
        var box = CGRect(origin: .zero, size: size)
        context.beginPage(mediaBox: &box)
        context.draw(Samples.photo(width: Int(size.width) * 3, height: Int(size.height) * 3), in: box)
        context.endPage()
    }
    context.closePDF()
    #expect(ScannedPDF.shrink(url, original: .delete))
    let document = try #require(CGPDFDocument(url as CFURL))
    #expect(document.numberOfPages == sizes.count)
    for (index, size) in sizes.enumerated() {
        #expect(document.page(at: index + 1)?.getBoxRect(.mediaBox).size == size)
    }
}
