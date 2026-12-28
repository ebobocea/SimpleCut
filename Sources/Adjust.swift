import CoreGraphics
import CoreImage
import Foundation

/// Picture settings, each from -1 to 1 with 0 meaning unchanged.
struct Adjustment: Codable, Hashable {
    var brightness = 0.0, contrast = 0.0, colour = 0.0, warmth = 0.0
    var isPlain: Bool { self == Adjustment() }

    /// One 3×3 matrix and an offset, used in exactly the same way by both kinds of drawing.
    var matrix: (rows: [SIMD3<Float>], offset: Float) {
        let c = contrast >= 0 ? 1 + contrast : 1 + contrast * 0.8
        let s = max(0, 1 + colour)
        let grey = [0.2126, 0.7152, 0.0722], warm = [1 + 0.25 * warmth, 1, 1 - 0.25 * warmth]
        var rows: [SIMD3<Float>] = []
        for row in 0..<3 {
            var values = SIMD3<Float>()
            for column in 0..<3 {
                let mixed: Double = (1 - s) * grey[column] + (row == column ? s : 0)
                values[column] = Float(c * warm[row] * mixed)
            }
            rows.append(values)
        }
        return (rows, Float(0.5 - 0.5 * c + brightness * 0.4))
    }
}

/// Makes one colour see-through. Works on the hue, so light and dark parts of an uneven screen both go.
struct GreenScreen: Codable, Hashable {
    var red = 0.1, green = 0.75, blue = 0.2
    var strength = 0.5            // how much counts as the screen colour
    var softness = 0.3            // how gently edges fade
    static let greenDefault = GreenScreen()
    static let blueDefault = GreenScreen(red: 0.1, green: 0.25, blue: 0.85)

    private static func chroma(_ c: SIMD3<Float>) -> (y: Float, c: SIMD2<Float>) {
        let y = 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
        return (y, SIMD2((c.z - y) * 0.564, (c.x - y) * 0.713))
    }

    struct Key {
        var direction: SIMD2<Float>
        var low: Float, high: Float

        /// The colour with the screen's tint removed, and how solid it is.
        @inline(__always) func apply(_ c: SIMD3<Float>) -> (SIMD3<Float>, Float) {
            let (y, chroma) = GreenScreen.chroma(c)
            let along = chroma.x * direction.x + chroma.y * direction.y
            guard along > 0 else { return (c, 1) }
            let across = abs(chroma.x * direction.y - chroma.y * direction.x)
            let amount = (along - across) / max(0.15, max(c.x, max(c.y, c.z)))
            let t = min(1, max(0, (amount - low) / (high - low)))
            let clean = chroma - direction * along
            let r = y + clean.y / 0.713, b = y + clean.x / 0.564
            let g = (y - 0.299 * r - 0.114 * b) / 0.587
            return (SIMD3(min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b))), 1 - t * t * (3 - 2 * t))
        }
    }
    var key: Key {
        let c = GreenScreen.chroma(SIMD3(Float(red), Float(green), Float(blue))).c
        let length = max(0.001, (c.x * c.x + c.y * c.y).squareRoot())
        let low = Float(0.35 - 0.3 * min(1, max(0, strength)))
        return Key(direction: c / length, low: low, high: low + 0.02 + 0.2 * Float(min(1, max(0, softness))))
    }

    /// The same rule as a table for Core Image's built-in colour cube.
    var cube: Data {
        let size = 32, key = key
        var values = [Float]()
        values.reserveCapacity(size * size * size * 4)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let (c, alpha) = key.apply(SIMD3(Float(r), Float(g), Float(b)) / Float(size - 1))
            values += [c.x * alpha, c.y * alpha, c.z * alpha, alpha]
        } } }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Colour changes for one drawn item.
struct Filter {
    var adjustment: Adjustment?
    var key: GreenScreen?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cubes: [GreenScreen: Data] = [:]

    func onGPU(_ image: CIImage) -> CIImage {
        var result = image
        if let key {
            let data = Filter.lock.withLock { () -> Data in
                if let known = Filter.cubes[key] { return known }
                if Filter.cubes.count > 20 { Filter.cubes = [:] }
                let made = key.cube
                Filter.cubes[key] = made
                return made
            }
            result = result.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": 32, "inputCubeData": data])
        }
        if let adjustment {
            let (rows, offset) = adjustment.matrix
            func vector(_ row: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(row.x), y: CGFloat(row.y), z: CGFloat(row.z), w: 0) }
            result = result.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": vector(rows[0]), "inputGVector": vector(rows[1]), "inputBVector": vector(rows[2]),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: CGFloat(offset), y: CGFloat(offset), z: CGFloat(offset), w: 0)])
                .applyingFilter("CIColorClamp")
        }
        return result
    }

    /// Changes 32-bit pixels in place, sharing the rows between the processor's cores.
    func onProcessor(_ base: UnsafeMutablePointer<UInt8>, width: Int, height: Int, rowBytes: Int) {
        let key = key?.key, matrix = adjustment?.matrix
        nonisolated(unsafe) let base = base
        let strips = 8
        DispatchQueue.concurrentPerform(iterations: strips) { strip in
            for y in (height * strip / strips)..<(height * (strip + 1) / strips) {
                var pixel = base + y * rowBytes
                for _ in 0..<width {
                    let a = Float(pixel[3])
                    if a > 0 {
                        var colour = SIMD3<Float>(Float(pixel[2]), Float(pixel[1]), Float(pixel[0]))
                        colour = simdClamp(colour / a)
                        var alpha = a / 255
                        if let key {
                            let (clean, solid) = key.apply(colour)
                            colour = clean
                            alpha *= solid
                        }
                        if let matrix {
                            let r: Float = (matrix.rows[0] * colour).sum() + matrix.offset
                            let g: Float = (matrix.rows[1] * colour).sum() + matrix.offset
                            let b: Float = (matrix.rows[2] * colour).sum() + matrix.offset
                            colour = simdClamp(SIMD3<Float>(r, g, b))
                        }
                        let full: Float = alpha * 255
                        let out: SIMD3<Float> = colour * full
                        pixel[0] = UInt8(min(255, out.z + 0.5))
                        pixel[1] = UInt8(min(255, out.y + 0.5))
                        pixel[2] = UInt8(min(255, out.x + 0.5))
                        pixel[3] = UInt8(min(255, full + 0.5))
                    }
                    pixel += 4
                }
            }
        }
    }
}

@inline(__always) private func simdClamp(_ c: SIMD3<Float>) -> SIMD3<Float> {
    c.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
}

extension CGImage {
    /// Average colour of part of the image, given as shares from the top left.
    func averageColour(_ part: CGRect) -> (Double, Double, Double)? {
        let area = CGRect(x: part.minX * CGFloat(width), y: part.minY * CGFloat(height),
                          width: max(1, part.width * CGFloat(width)), height: max(1, part.height * CGFloat(height)))
        guard let piece = cropping(to: area),
              let canvas = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        canvas.interpolationQuality = .high
        canvas.draw(piece, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        guard let data = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var sum = (0.0, 0.0, 0.0)
        for i in 0..<64 {
            sum.0 += Double(data[i * 4]); sum.1 += Double(data[i * 4 + 1]); sum.2 += Double(data[i * 4 + 2])
        }
        return (sum.0 / 64 / 255, sum.1 / 64 / 255, sum.2 / 64 / 255)
    }

    /// Turned clockwise by quarter turns.
    func turned(_ turns: Int) -> CGImage {
        let turns = ((turns % 4) + 4) % 4
        guard turns != 0 else { return self }
        let w = turns % 2 == 0 ? width : height, h = turns % 2 == 0 ? height : width
        guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return self }
        canvas.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        canvas.rotate(by: -CGFloat(turns) * .pi / 2)
        canvas.draw(self, in: CGRect(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2, width: CGFloat(width), height: CGFloat(height)))
        return canvas.makeImage() ?? self
    }
}
