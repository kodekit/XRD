import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#else
import CTurboJPEG
#endif

enum JPEGDecoder {
    /// BGRX pixels, or nil if the data is not a JPEG of exactly this size.
    static func decode(_ data: [UInt8], width: Int, height: Int) -> [UInt8]? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(Data(data) as CFData, [kCGImageSourceTypeIdentifierHint: "public.jpeg"] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.width == width, image.height == height else { return nil }
        // Drawing into the image's own colour space keeps the bytes as they are.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        var out = [UInt8](repeating: 255, count: width * height * 4)
        let ok = out.withUnsafeMutableBytes { p -> Bool in
            guard let context = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? out : nil
        #else
        guard let h = tjInitDecompress() else { return nil }
        defer { tjDestroy(h) }
        var w: Int32 = 0, hgt: Int32 = 0, sub: Int32 = 0, cs: Int32 = 0
        guard tjDecompressHeader3(h, data, UInt(data.count), &w, &hgt, &sub, &cs) == 0, w == width, hgt == height else { return nil }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        guard tjDecompress2(h, data, UInt(data.count), &out, w, 0, hgt, Int32(TJPF_BGRX.rawValue), 0) == 0 else { return nil }
        return out
        #endif
    }
}
