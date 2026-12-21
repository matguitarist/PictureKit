import CoreGraphics

extension CGImage {
    /// The picture without the dark bars along its edges (the black borders many screenshots and videos are captured
    /// with), up to a fifth of it a side, so dark art itself isn't eaten. Clear edges aren't dark bars: a logo's
    /// transparent margins stay. Itself when there are none.
    public func trimmingDarkBorders() -> CGImage {
        let (w, h) = (width, height)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard w > 8, h > 8,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return self }
        context.draw(self, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        // Rows are top first in the bitmap.
        // A clear pixel is (0, 0, 0, 0) here, black to look at but not a bar: it must be mostly opaque, and its
        // color is compared before premultiplying.
        func isDark(_ x: Int, _ y: Int) -> Bool {
            let i = (y * w + x) * 4
            let alpha = Int(pixels[i + 3])
            guard alpha >= 128 else { return false }
            return (0..<3).allSatisfy { Int(pixels[i + $0]) * 255 < 28 * alpha }
        }
        // A line counts as a bar when nearly all of it is dark, allowing a stray pixel or two of noise;
        // bail as soon as too many pixels aren't dark.
        let maxBrightInColumn = h - (h * 98 / 100)
        func columnIsBar(_ x: Int) -> Bool {
            var bright = 0
            for y in 0..<h where !isDark(x, y) {
                bright += 1
                if bright > maxBrightInColumn { return false }
            }
            return true
        }
        let maxBrightInRow = w - (w * 98 / 100)
        func rowIsBar(_ y: Int) -> Bool {
            var bright = 0
            for x in 0..<w where !isDark(x, y) {
                bright += 1
                if bright > maxBrightInRow { return false }
            }
            return true
        }

        var (left, right, top, bottom) = (0, w - 1, 0, h - 1)
        while left < w / 5, columnIsBar(left) { left += 1 }
        while right > w - 1 - w / 5, columnIsBar(right) { right -= 1 }
        while top < h / 5, rowIsBar(top) { top += 1 }
        while bottom > h - 1 - h / 5, rowIsBar(bottom) { bottom -= 1 }
        guard left > 0 || top > 0 || right < w - 1 || bottom < h - 1 else { return self }
        return cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)) ?? self
    }
}
