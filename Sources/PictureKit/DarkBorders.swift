import CoreGraphics

extension CGImage {
    /// The picture without the dark bars along its edges (the black borders many screenshots and videos are captured
    /// with), up to a fifth of it a side, so dark art itself isn't eaten. Clear edges aren't dark bars: a logo's
    /// transparent margins stay. Itself when there are none.
    public func trimmingDarkBorders() -> CGImage {
        let (w, h) = (width, height)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard w > 8, h > 8, w <= Pictures.largestPixels / h else { return self }

        let stripW = w / 5
        let stripH = h / 5

        // Render only one 20% border strip at a time instead of allocating a full w * h * 4 RGBA bitmap.
        func renderStrip(_ rect: CGRect, body: (UnsafePointer<UInt8>, Int, Int) -> Void) {
            let sw = Int(rect.width), sh = Int(rect.height)
            guard sw > 0, sh > 0,
                  let cropped = cropping(to: rect),
                  let context = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data else { return }
            context.clear(CGRect(x: 0, y: 0, width: sw, height: sh))
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            body(data.bindMemory(to: UInt8.self, capacity: sw * sh * 4), sw, sh)
        }

        // Rows are top first in the bitmap.
        // A clear pixel is (0, 0, 0, 0) here, black to look at but not a bar: it must be mostly opaque, and its
        // color is compared before premultiplying.
        @inline(__always)
        func isDark(_ pixels: UnsafePointer<UInt8>, _ width: Int, _ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            let alpha = Int(pixels[i + 3])
            guard alpha >= 128 else { return false }
            return Int(pixels[i]) * 255 < 28 * alpha
                && Int(pixels[i + 1]) * 255 < 28 * alpha
                && Int(pixels[i + 2]) * 255 < 28 * alpha
        }

        // A line counts as a bar when nearly all of it is dark, allowing a stray pixel or two of noise;
        // bail as soon as too many pixels aren't dark.
        let maxBrightInColumn = h - (h * 98 / 100)
        func columnIsBar(_ pixels: UnsafePointer<UInt8>, _ sw: Int, _ x: Int) -> Bool {
            var bright = 0
            for y in 0..<h where !isDark(pixels, sw, x, y) {
                bright += 1
                if bright > maxBrightInColumn { return false }
            }
            return true
        }

        let maxBrightInRow = w - (w * 98 / 100)
        func rowIsBar(_ pixels: UnsafePointer<UInt8>, _ sw: Int, _ y: Int) -> Bool {
            var bright = 0
            for x in 0..<w where !isDark(pixels, sw, x, y) {
                bright += 1
                if bright > maxBrightInRow { return false }
            }
            return true
        }

        var (left, right, top, bottom) = (0, w - 1, 0, h - 1)

        renderStrip(CGRect(x: 0, y: 0, width: stripW, height: h)) { pixels, sw, _ in
            while left < sw, columnIsBar(pixels, sw, left) { left += 1 }
        }
        renderStrip(CGRect(x: w - stripW, y: 0, width: stripW, height: h)) { pixels, sw, _ in
            var x = sw - 1
            while x >= 0, columnIsBar(pixels, sw, x) {
                right -= 1
                x -= 1
            }
        }
        renderStrip(CGRect(x: 0, y: 0, width: w, height: stripH)) { pixels, sw, sh in
            while top < sh, rowIsBar(pixels, sw, top) { top += 1 }
        }
        renderStrip(CGRect(x: 0, y: h - stripH, width: w, height: stripH)) { pixels, sw, sh in
            var y = sh - 1
            while y >= 0, rowIsBar(pixels, sw, y) {
                bottom -= 1
                y -= 1
            }
        }

        guard left > 0 || top > 0 || right < w - 1 || bottom < h - 1 else { return self }
        return cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)) ?? self
    }
}
