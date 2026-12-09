import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PictureKit

/// Four colored quarters on a wide picture, to see where each corner lands.
private func quarters(width: Int = 64, height: Int = 32) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let (w, h) = (CGFloat(width) / 2, CGFloat(height) / 2)
    for (x, y, color) in [(0.0, 1.0, CGColor(red: 1, green: 0, blue: 0, alpha: 1)), (1, 1, CGColor(red: 0, green: 1, blue: 0, alpha: 1)),
                          (0, 0, CGColor(red: 0, green: 0, blue: 1, alpha: 1)), (1, 0, CGColor(red: 1, green: 1, blue: 1, alpha: 1))] {
        context.setFillColor(color)
        context.fill(CGRect(x: x * w, y: y * h, width: w, height: h))
    }
    return context.makeImage()!
}

/// The color at the middle of each quarter, top left first, each channel rounded to 0 or 1.
private func corners(_ image: CGImage) -> [[Int]] {
    let (w, h) = (image.width, image.height)
    let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
    return [(w / 4, h / 4), (w * 3 / 4, h / 4), (w / 4, h * 3 / 4), (w * 3 / 4, h * 3 / 4)].map { x, y in
        let i = (y * w + x) * 4
        return (0..<3).map { pixels[i + $0] > 127 ? 1 : 0 }
    }
}

@Test(arguments: 1...8)
func aDecodedPictureIsTurnedUprightLikeImageIOTurnsAFile(orientation: Int) throws {
    let image = quarters()
    let lossless = PictureStyle(format: .png, onlyWhenSmaller: false)
    let converted = try Pictures.convert(image, orientation: orientation, to: lossless)
    let result = try #require(Pictures.thumbnail(of: converted.data, maxPixels: 1000))
    let file = Samples.encode(image, .png, orientation: orientation)
    let expected = try #require(Pictures.thumbnail(of: file, maxPixels: 1000))
    #expect(converted.converted && converted.type == .png)
    #expect(result.width == expected.width && result.height == expected.height)
    #expect(converted.width == expected.width && converted.height == expected.height)
    #expect(corners(result) == corners(expected))
}

@Test func aDecodedPictureIsScaledDownButNeverUp() throws {
    let big = try Pictures.convert(Samples.photo(width: 3200, height: 1600), to: .photo)
    #expect(big.width == 1600 && big.height == 800)
    #expect(Pictures.info(big.data)?.width == 1600)
    let small = try Pictures.convert(Samples.photo(width: 300, height: 200), to: .photo)
    #expect(small.width == 300 && small.height == 200 && small.type == .heic)
    let sideways = try Pictures.convert(Samples.photo(width: 3200, height: 1600), orientation: 8, to: .photo)
    #expect(sideways.width == 800 && sideways.height == 1600)
}

@Test func aDecodedPictureKeepsItsTransparency() throws {
    let png = try Pictures.convert(Samples.photo(width: 200, height: 100, alpha: true), to: PictureStyle(format: .png))
    #expect(Pictures.info(png.data)?.hasAlpha == true)
    #expect(Pictures.isBlank(png.data) == false)
    // Gray with transparency, which HEIC used to write all clear.
    let heic = try Pictures.convert(Samples.grayWithAlpha(width: 200, height: 200), to: .artwork)
    #expect(heic.type == .heic && Pictures.isBlank(heic.data) == false)
    // An opaque picture stays opaque.
    let opaque = try Pictures.convert(Samples.photo(width: 200, height: 100), to: PictureStyle(format: .png))
    #expect(Pictures.info(opaque.data)?.hasAlpha == false)
}

@Test func aDecodedPictureIsAlwaysConvertedEvenWhenStyledOnlyWhenSmaller() throws {
    let result = try Pictures.convert(Samples.flat(width: 16, height: 16), to: .artwork)
    #expect(result.converted && result.type == .heic)
}
