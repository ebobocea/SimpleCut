import AVFoundation
import CoreGraphics

/// Turns the decoder's own values (brightness plus two colour differences) into ordinary red, green and blue.
/// Doing this here, and not in macOS, means files without a colour label are never "corrected" by a wrong guess.
enum VideoValues {
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    static func isOriginal(_ buffer: CVPixelBuffer) -> Bool { CVPixelBufferGetPixelFormatType(buffer) == format }

    /// On the processor, sharing the rows between its cores.
    static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let light = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let tint = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let target = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let lightRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), tintRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let targetRow = canvas.bytesPerRow
        // Old standard-definition files mix their colours differently and are marked so. Whole numbers, 65536 = 1.
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let old = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let redV: Int32 = old ? 104_597 : 117_489, greenU: Int32 = old ? 25_675 : 13_975
        let greenV: Int32 = old ? 53_279 : 34_925, blueU: Int32 = old ? 132_201 : 138_438
        nonisolated(unsafe) let from = (light: light, tint: tint), to = target
        let strips = 8
        DispatchQueue.concurrentPerform(iterations: strips) { strip in
            for y in (height * strip / strips)..<(height * (strip + 1) / strips) {
                let lightLine = from.light + y * lightRow, tintLine = from.tint + (y / 2) * tintRow
                var pixel = to + y * targetRow
                for x in 0..<width {
                    let pair = x / 2 * 2
                    var u = Int32(tintLine[pair]), v = Int32(tintLine[pair + 1])
                    if x % 2 == 1 && pair + 3 < width {       // halfway to the next colour sample
                        u = (u + Int32(tintLine[pair + 2]) + 1) / 2
                        v = (v + Int32(tintLine[pair + 3]) + 1) / 2
                    }
                    u -= 128; v -= 128
                    let base: Int32 = (Int32(lightLine[x]) - 16) * 76_309 + 32_768
                    let red: Int32 = (base + redV * v) >> 16
                    let green: Int32 = (base - greenU * u - greenV * v) >> 16
                    let blue: Int32 = (base + blueU * u) >> 16
                    pixel[0] = UInt8(truncatingIfNeeded: max(0, min(255, blue)))
                    pixel[1] = UInt8(truncatingIfNeeded: max(0, min(255, green)))
                    pixel[2] = UInt8(truncatingIfNeeded: max(0, min(255, red)))
                    pixel[3] = 255
                    pixel += 4
                }
            }
        }
        return canvas.makeImage()
    }
}

/// Used when no video needs converting: receives frames exactly as decoded.
final class OriginalCompositor: Compositor, @unchecked Sendable {
    override var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(VideoValues.format),
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
}
