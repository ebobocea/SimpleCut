import AVFoundation

/// `SimpleCut --colour-check` shows how greys come through on this Mac, for videos with and without a colour label,
/// and at each step on the way. It takes a few seconds and touches nothing of the user's.
enum ColourCheck {
    static let greys: [UInt8] = [20, 27, 60, 100, 150, 210]

    /// Hands back source frames without converting them, to see what the video decoder itself delivers.
    private final class Probe: NSObject, AVVideoCompositing, @unchecked Sendable {
        nonisolated(unsafe) static var seen: [Int] = []
        nonisolated(unsafe) static var label = "none"
        var sourcePixelBufferAttributes: [String: Any]? {
            [kCVPixelBufferPixelFormatTypeKey as String: [Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)]]
        }
        var requiredPixelBufferAttributesForRenderContext: [String: Any] { [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)] }
        func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            for id in request.sourceTrackIDs {
                guard let buffer = request.sourceFrame(byTrackID: id.int32Value), CVPixelBufferGetWidth(buffer) >= 640 else { continue }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) {
                    let y = Int(base[CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + CVPixelBufferGetWidth(buffer) / 2])
                    Probe.seen.append(Int((Double(y - 16) * 255 / 219).rounded()))
                }
                CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
                Probe.label = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String ?? "none"
            }
            if let blank = request.renderContext.newPixelBuffer() { request.finish(withComposedVideoFrame: blank) }
            else { request.finish(with: SimpleCutError("No memory")) }
        }
    }

    static func write(_ url: URL, labelled: Bool) async throws {
        try await Filler.writeVideo(to: url, size: CGSize(width: 640, height: 360), fps: 25, frames: greys.count * 10, labelled: labelled) { greys[$0 / 10] }
    }

    private static func project(_ url: URL) async throws -> Project {
        let item = try await Importer.item(for: url)
        var project = Project()
        project.fps = 25
        project.remember(item)
        project.insertMain(project.newClip(for: item), at: 0)
        return project
    }

    static func read(_ asset: AVAsset, _ composition: AVVideoComposition?) async throws -> [Int] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Int] = []
        for i in greys.indices {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(i * 20 + 11), timescale: 50)).image
            guard let canvas = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                         space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            result.append(Int(canvas.data!.assumingMemoryBound(to: UInt8.self)[132]))
        }
        return result
    }

    /// Greys as the preview shows them. `oldWay` asks for a conversion whether or not it is needed, as versions before 0.8.3 did.
    static func preview(_ url: URL, oldWay: Bool = false) async throws -> [Int] {
        let built = try await Builder.build(try await project(url), size: CGSize(width: 1280, height: 720), highQuality: false)
        if oldWay {
            target(built.videoComposition)
            built.videoComposition.customVideoCompositorClass = Compositor.self
        }
        return try await read(built.composition, built.videoComposition)
    }

    private static func target(_ video: AVMutableVideoComposition) {
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    }

    /// Exports and reads back the greys and the label.
    static func export(_ url: URL, codec: ExportCodec = .h264, to output: URL) async throws -> (greys: [Int], label: String?) {
        try await Exporter().export(try await project(url), quality: .hd, codec: codec, to: output) { _ in }
        let asset = AVURLAsset(url: output)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return ([], nil) }
        return (try await read(asset, nil), try await SourceInfo.label(track).transfer)
    }

    static func run() async -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCutColour-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            print("COLOUR CHECK, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
            print("  Wanted                      \(greys.map(Int.init))")
            for labelled in [true, false] {
                let url = folder.appendingPathComponent(labelled ? "labelled.mov" : "plain.mov")
                try await write(url, labelled: labelled)
                print(labelled ? "Video with a colour label, like most cameras" : "Video without a label")
                print("  In the file                 \(try await read(AVURLAsset(url: url), nil))")
                let built = try await Builder.build(try await project(url), size: CGSize(width: 1280, height: 720), highQuality: false)
                for hasTarget in [true, false] {
                    let probe = built.videoComposition.mutableCopy() as! AVMutableVideoComposition
                    probe.customVideoCompositorClass = Probe.self
                    if hasTarget { target(probe) }
                    Probe.seen = []
                    _ = try await read(built.composition, probe)
                    print("  Decoder, \(hasTarget ? "target set  " : "no target   ")       \(Probe.seen.prefix(greys.count).map { $0 }) (\(Probe.label))")
                }
                print("  Preview, old way            \(try await preview(url, oldWay: true))")
                print("  Preview now                 \(try await preview(url))")
                let made = try await export(url, to: folder.appendingPathComponent(labelled ? "labelled.mp4" : "plain.mp4"))
                print("  Exported                    \(made.greys) (\(made.label ?? "no label"))")
            }
            return true
        } catch { print("The colour check stopped: \(error)"); return false }
    }
}
