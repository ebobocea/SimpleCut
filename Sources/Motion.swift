import CoreGraphics
import Foundation

/// The soft copy of a picture that fills black bars.
enum Backdrop {
    static let softness = 5.0, light: CGFloat = 0.72

    /// Small enough to be quick: about 120 pixels on the shorter side.
    static func reduction(_ size: CGSize) -> CGFloat { min(1, 120 / max(1, min(size.width, size.height))) }

    /// The processor's way: shrink, blur with plain averages, enlarge.
    static func draw(_ item: Drawing, _ transform: CGAffineTransform, _ window: CGRect, in canvas: CGContext) throws {
        let small = reduction(window.size)
        let width = max(2, Int((window.width * small).rounded())), height = max(2, Int((window.height * small).rounded()))
        guard let tiny = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: Renderer.space, bitmapInfo: Renderer.layout), let data = tiny.data else {
            throw SimpleCutError("There was not enough memory to draw the frame.")
        }
        tiny.interpolationQuality = .medium
        tiny.scaleBy(x: CGFloat(width) / window.width, y: CGFloat(height) / window.height)
        tiny.translateBy(x: -window.minX, y: -window.minY)
        var copy = item
        copy.transform = transform
        copy.window = nil
        try Renderer.place(copy, in: tiny)
        soften(data.assumingMemoryBound(to: UInt8.self), width, height, tiny.bytesPerRow)
        guard let image = tiny.makeImage() else { return }
        canvas.saveGState()
        canvas.clip(to: window)
        canvas.interpolationQuality = .high
        // A little larger, so the soft outer edge of the enlargement stays out of sight.
        canvas.draw(image, in: window.insetBy(dx: -1 / small, dy: -1 / small))
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1 - light)
        canvas.fill(window)
        canvas.restoreGState()
    }

    /// Three passes of averaging come very close to a true blur.
    private static func soften(_ base: UnsafeMutablePointer<UInt8>, _ width: Int, _ height: Int, _ row: Int) {
        let reach = 5
        var line = [Int](repeating: 0, count: max(width, height))
        func pass(_ count: Int, _ step: Int, _ start: Int) {
            for i in 0..<count { line[i] = Int(base[start + i * step]) }
            var sum = 0
            for i in -reach...reach { sum += line[min(count - 1, max(0, i))] }
            for i in 0..<count {
                base[start + i * step] = UInt8(sum / (reach * 2 + 1))
                sum += line[min(count - 1, i + reach + 1)] - line[max(0, i - reach)]
            }
        }
        for _ in 0..<3 {
            for channel in 0..<4 {
                for y in 0..<height { pass(width, 4, y * row + channel) }
                for x in 0..<width { pass(height, row, x * 4 + channel) }
            }
        }
    }
}

extension Title {
    /// The part of the text that comes after a number of words, or nil if all of it shows.
    static func hidden(in text: String, after words: Int) -> NSRange? {
        var seen = 0, inWord = false, i = text.startIndex
        while i < text.endIndex {
            let space = text[i].isWhitespace
            if !space && !inWord {
                if seen == words { return NSRange(i..<text.endIndex, in: text) }
                seen += 1
            }
            inWord = !space
            i = text.index(after: i)
        }
        return nil
    }

    /// How many words have appeared so far, or nil for titles that show everything at once.
    func wordsShown(after frame: Int, length: Int, fps: Int) -> Int? {
        guard motion == .words else { return nil }
        let count = text.split(whereSeparator: \.isWhitespace).count
        guard count > 1 else { return nil }
        // A comfortable pace, but always finished well before the title leaves.
        let pace = min(Double(fps) * 0.35, Double(length) * 0.6 / Double(count))
        let shown = 1 + Int(Double(max(0, frame)) / max(1, pace))
        return shown >= count ? nil : shown
    }
}

extension Drawing {
    /// Moves a title as it arrives.
    mutating func move(_ motion: Title.Motion, after frame: Int, fps: Int, in size: CGSize) {
        guard motion == .grow || motion == .rise else { return }
        let time = Double(frame + 1) / (Double(fps) * 0.7)
        guard time < 1 else { return }
        let left = pow(1 - max(0, time), 3)          // quick at first, then settling gently
        if motion == .rise {
            transform = transform.concatenating(CGAffineTransform(translationX: 0, y: -size.height * 0.16 * left))
        } else {
            let box = CGRect(origin: .zero, size: self.size).applying(transform), scale = 1 - 0.65 * left
            transform = transform.concatenating(CGAffineTransform(translationX: -box.midX, y: -box.midY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale)).concatenating(CGAffineTransform(translationX: box.midX, y: box.midY))
        }
    }
}
