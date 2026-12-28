import AVFoundation
import AppKit
import ImageIO
import ImageIO

/// Small pictures for the timeline and library. Made one at a time in the background, never during playback or export.
/// If the app ever closes unexpectedly while making one, thumbnails are switched off at the next launch.
@MainActor
final class ThumbnailStore: ObservableObject {
    static let shared = ThumbnailStore()
    nonisolated static let height = 180

    @Published private(set) var posters: [String: CGImage] = [:]        // library, by path
    @Published var isOn: Bool {
        didSet {
            UserDefaults.standard.set(isOn, forKey: "showsThumbnails")
            changed()
        }
    }
    private(set) var stoppedAfterCrash = false
    var changed: () -> Void = {}
    var isBusy: () -> Bool = { false }

    private struct Request: Equatable { var url: URL; var kind: MediaKind; var time: Int; var tolerance: Double; var isPoster: Bool }
    private var images: [String: [Int: CGImage]] = [:]                  // by path, then thousandths of a second
    private var order: [(path: String, time: Int)] = []
    private var failed: Set<String> = []
    private var wanted: [Request] = []
    private var posterRequests: [Request] = []
    private var worker: Task<Void, Never>?
    private let marker = Storage.standard.folder.appendingPathComponent("Making thumbnails")

    init() {
        isOn = UserDefaults.standard.object(forKey: "showsThumbnails") as? Bool ?? true
        if FileManager.default.fileExists(atPath: marker.path) {
            try? FileManager.default.removeItem(at: marker)
            stoppedAfterCrash = isOn
            isOn = false
            UserDefaults.standard.set(false, forKey: "showsThumbnails")
        }
    }

    /// Call before drawing the timeline; only what is then asked for will be made.
    func beginDrawing() { wanted = [] }

    /// The picture nearest to a time, and a request for a better one if needed.
    func image(_ item: MediaItem, at seconds: Double, step: Double) -> CGImage? {
        guard isOn else { return nil }
        let time = item.kind == .picture ? 0 : Int(((seconds / step).rounded(.down) * step * 1000).rounded())
        let known = images[item.path] ?? [:]
        if let exact = known[time] { return exact }
        if !failed.contains("\(item.path) \(time)") {
            wanted.append(Request(url: item.url, kind: item.kind, time: time, tolerance: step / 2, isPoster: false))
            work()
        }
        return known.min { abs($0.key - time) < abs($1.key - time) }?.value
    }

    func requestPoster(_ item: MediaItem) {
        guard isOn, item.kind != .audio, posters[item.path] == nil, !failed.contains("poster \(item.path)"), !item.isMissing else { return }
        // A little way in, because many videos start black.
        let time = item.kind == .picture ? 0 : Int(min(1, item.duration / 4) * 1000)
        let request = Request(url: item.url, kind: item.kind, time: time, tolerance: 1, isPoster: true)
        if !posterRequests.contains(request) { posterRequests.append(request); work() }
    }

    /// One picture for the start screen, made with the same care.
    func single(_ item: MediaItem, at seconds: Double) async -> CGImage? {
        guard isOn else { return nil }
        while worker != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: marker) }
        return await Thumbnail.make(item.url, kind: item.kind, seconds: seconds, tolerance: 1)
    }

    private func work() {
        guard worker == nil else { return }
        worker = Task(priority: .utility) {
            try? Storage.standard.prepare()
            while isOn, let next = posterRequests.first ?? wanted.first {
                if isBusy() { try? await Task.sleep(nanoseconds: 400_000_000); continue }
                FileManager.default.createFile(atPath: marker.path, contents: nil)
                let image = await Thumbnail.make(next.url, kind: next.kind, seconds: Double(next.time) / 1000, tolerance: next.tolerance)
                try? FileManager.default.removeItem(at: marker)
                store(image, for: next)
            }
            worker = nil
        }
    }

    private func store(_ image: CGImage?, for request: Request) {
        posterRequests.removeAll { $0 == request }
        wanted.removeAll { $0 == request }
        let path = request.url.path
        guard let image else {
            failed.insert(request.isPoster ? "poster \(path)" : "\(path) \(request.time)")
            return
        }
        if request.isPoster { posters[path] = image; return }
        images[path, default: [:]][request.time] = image
        order.append((path, request.time))
        // About 90 MB at most.
        if order.count > 400 { let old = order.removeFirst(); images[old.path]?[old.time] = nil }
        changed()
    }

    /// An ordinary quit is not a crash.
    func quit() {
        wanted = []
        posterRequests = []
        try? FileManager.default.removeItem(at: marker)
    }
}

enum Thumbnail {
    static func make(_ url: URL, kind: MediaKind, seconds: Double, tolerance: Double) async -> CGImage? {
        if kind == .picture {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 360] as CFDictionary) else { return nil }
            return plain(image)
        }
        guard let info = try? await SourceCache.shared.info(url), info.video != nil else { return nil }
        let generator = AVAssetImageGenerator(asset: info.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: ThumbnailStore.height)
        // Nearby frames are much quicker to find than exact ones.
        generator.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
        let time = info.start + CMTime(seconds: min(seconds, max(0, info.duration - 0.05)), preferredTimescale: 90_000)
        guard let image = try? await generator.image(at: time).image else { return nil }
        return plain(image)
    }

    /// Copies into ordinary memory, so nothing holds on to video or graphics buffers.
    private static func plain(_ image: CGImage) -> CGImage? {
        let scale = min(1, CGFloat(ThumbnailStore.height) / CGFloat(image.height))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        canvas?.interpolationQuality = .medium
        canvas?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return canvas?.makeImage()
    }
}
