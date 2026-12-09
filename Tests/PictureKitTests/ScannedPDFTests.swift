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
