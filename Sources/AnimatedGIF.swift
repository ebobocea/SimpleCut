import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Turns a moving GIF into a video when it is imported, because the timeline can only play videos.
/// The video is kept in SimpleCut's own folder, so saved projects find it again. Its name includes a mark made from
/// the contents of the GIF: the same GIF is converted only once, and different ones never overwrite each other.
enum AnimatedGIF {
    static let shortest = 300                 // hundredths of a second; shorter GIFs are repeated until they last this long
    static let folderName = "Converted GIFs"
    static var usualFolder: URL { Storage.standard.folder.appendingPathComponent(folderName) }

    /// The GIF at a place, if it has more than one frame. Goes by what the file is, not by its name.
    static func source(_ url: URL) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier, CGImageSourceGetCount(source) > 1 else { return nil }
        return source
    }

    /// How long each frame stays, in hundredths of a second, which is how GIFs store it.
    /// Web browsers show frames that ask for 0 or 1 for 10 instead, and GIFs are made to look right there.
    static func delays(_ source: CGImageSource) -> [Int] {
        (0..<CGImageSourceGetCount(source)).map { i in
            let facts = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any], gif = facts?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let seconds = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
            let delay = Int((seconds * 100).rounded())
            return delay <= 1 ? 10 : delay
        }
    }

    /// Always whole repeats, so that it ends where it began.
    static func repeats(_ length: Int) -> Int { max(1, (shortest + length - 1) / max(1, length)) }

    /// Video needs even sides, and encoders refuse very small or very large pictures.
    /// Small ones are enlarged by a whole number, which keeps their pixels sharp.
    static func videoSize(_ width: Int, _ height: Int) -> (width: Int, height: Int, scale: Double) {
        var scale = 1.0
        if width < 128 || height < 72 {
            let wanted = max((127 + width) / width, (71 + height) / height)
            scale = Double(max(1, min(wanted, 4096 / max(width, height))))
        }
        scale = min(scale, 4096 / Double(max(width, height)), 2304 / Double(min(width, height)))
        func even(_ side: Int) -> Int { max(2, (Int((Double(side) * scale).rounded()) + 1) / 2 * 2) }
        return (even(width), even(height), scale)
    }

    /// The video for a GIF, made now unless it already exists.
    static func video(for url: URL, _ source: CGImageSource, in folder: URL) async throws -> URL {
        let mark = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(80))
        let target = folder.appendingPathComponent("\(name) \(mark).mov"), manager = FileManager.default
        if manager.fileExists(atPath: target.path) {
            if let tracks = try? await AVURLAsset(url: target).loadTracks(withMediaType: .video), !tracks.isEmpty { return target }
            try manager.removeItem(at: target)       // damaged, so make it again
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        // Written under another name first, so that a half-made video is never taken for a finished one.
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).mov")
        defer { try? manager.removeItem(at: temporary) }
        try await write(source, to: temporary)
        if !manager.fileExists(atPath: target.path) { try manager.moveItem(at: temporary, to: target) }
        return target
    }

    private static func write(_ source: CGImageSource, to url: URL) async throws {
        let delays = delays(source), length = delays.reduce(0, +)
        guard let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw SimpleCutError("Its first frame could not be read.") }
        let size = videoSize(first.width, first.height), area = CGRect(x: 0, y: 0, width: (Double(first.width) * size.scale).rounded(), height: (Double(first.height) * size.scale).rounded())
        let rate = Double(size.width * size.height) * min(30, Double(delays.count * 100) / Double(length)) * 0.4

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(min(40_000_000, max(2_000_000, rate))), AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 1, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = 600         // holds hundredths of a second exactly
        writer.movieTimeScale = 600
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        guard writer.canAdd(input) else { throw SimpleCutError("macOS cannot make a video of this size.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        writer.startSession(atSourceTime: .zero)
        do {
            var time = 0
            for _ in 0..<repeats(length) {
                for (i, delay) in delays.enumerated() {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? SimpleCutError("Video could not be written.") }
                        try await Task.sleep(nanoseconds: 2_000_000)
                    }
                    try autoreleasepool {
                        guard let pool = adaptor.pixelBufferPool, let frame = CGImageSourceCreateImageAtIndex(source, i, nil) else {
                            throw SimpleCutError("Frame \(i + 1) could not be read.")
                        }
                        var made: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                        guard let buffer = made else { throw SimpleCutError("There was not enough memory to write video.") }
                        try draw(frame, in: area, into: buffer, sharp: size.scale > 1)
                        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(time), timescale: 100)) else {
                            throw writer.error ?? SimpleCutError("Video could not be written.")
                        }
                    }
                    time += delay
                }
            }
            input.markAsFinished()
            // Gives the last frame its full time.
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(time), timescale: 100))
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SimpleCutError("Video could not be written.") }
    }

    /// Draws a frame over white. Where the sides had to be made even, the last row and column are repeated.
    private static func draw(_ frame: CGImage, in area: CGRect, into buffer: CVPixelBuffer, sharp: Bool) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let canvas = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row, space: Renderer.space, bitmapInfo: Renderer.layout) else {
            throw SimpleCutError("There was not enough memory to draw a frame.")
        }
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.interpolationQuality = sharp ? .none : .high
        // The spare row is at the bottom, so the picture starts above it.
        canvas.draw(frame, in: area.offsetBy(dx: 0, dy: CGFloat(height) - area.height))
        canvas.flush()
        if Int(area.width) < width {
            for y in 0..<height { memcpy(base + y * row + (width - 1) * 4, base + y * row + (width - 2) * 4, 4) }
        }
        if Int(area.height) < height { memcpy(base + (height - 1) * row, base + (height - 2) * row, width * 4) }
    }
}
