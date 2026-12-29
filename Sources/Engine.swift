import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// The useful facts about a source file, loaded once.
struct SourceInfo: @unchecked Sendable {
    var asset: AVURLAsset
    var video: AVAssetTrack?
    var audio: AVAssetTrack?
    var videoRange = CMTimeRange.zero
    var audioRange = CMTimeRange.zero
    var size = CGSize.zero
    var transform = CGAffineTransform.identity
    var fps = 0.0
    /// True for HDR, wide-colour and old standard-definition videos, which say so in their label.
    var needsConversion = false

    /// What the file says about its colours. Many screen recordings and older files say nothing.
    static func label(_ track: AVAssetTrack) async throws -> (transfer: String?, primaries: String?) {
        guard let format = try await track.load(.formatDescriptions).first else { return (nil, nil) }
        func text(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(format, extensionKey: key) as? String }
        return (text(kCMFormatDescriptionExtension_TransferFunction), text(kCMFormatDescriptionExtension_ColorPrimaries))
    }

    var start: CMTime { video != nil ? videoRange.start : audioRange.start }
    var duration: Double { (video != nil ? videoRange : audioRange).duration.seconds }
}

actor SourceCache {
    static let shared = SourceCache()
    private var known: [String: SourceInfo] = [:]

    func info(_ url: URL) async throws -> SourceInfo {
        if let found = known[url.path] { return found }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var info = SourceInfo(asset: asset)
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let (range, size, transform, fps) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .nominalFrameRate)
            info.video = track; info.videoRange = range; info.size = size
            info.transform = transform; info.fps = Double(fps)
            let label = try await SourceInfo.label(track)
            info.needsConversion = (label.transfer ?? AVVideoTransferFunction_ITU_R_709_2) != AVVideoTransferFunction_ITU_R_709_2
                || (label.primaries ?? AVVideoColorPrimaries_ITU_R_709_2) != AVVideoColorPrimaries_ITU_R_709_2
        }
        if let track = try await asset.loadTracks(withMediaType: .audio).first {
            info.audio = track
            info.audioRange = try await track.load(.timeRange)
        }
        known[url.path] = info
        return info
    }
}

enum Importer {
    /// A moving GIF becomes a video, kept in `converted`, unless `asPicture` asks for its first frame.
    static func item(for url: URL, asPicture: Bool = false, converted: URL = AnimatedGIF.usualFolder) async throws -> MediaItem {
        if !asPicture, let moving = AnimatedGIF.source(url) {
            do {
                var item = try await item(for: try await AnimatedGIF.video(for: url, moving, in: converted))
                item.name = url.lastPathComponent        // the name people know
                item.fromGIF = true
                return item
            } catch { throw SimpleCutError("The moving GIF “\(url.lastPathComponent)” could not be turned into a video.\n\(error.localizedDescription)") }
        }
        let bookmark = try? url.bookmarkData()
        let name = url.lastPathComponent
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if type?.conforms(to: .image) == true {
            guard Renderer.shared.picture(url, maxPixels: 64) != nil else {
                throw SimpleCutError("“\(name)” is not a picture SimpleCut can read.")
            }
            return MediaItem(name: name, path: url.path, bookmark: bookmark, kind: .picture)
        }
        let info: SourceInfo
        do { info = try await SourceCache.shared.info(url) } catch {
            throw SimpleCutError("“\(name)” could not be opened. macOS may not support this format.")
        }
        guard info.video != nil || info.audio != nil, info.duration.isFinite, info.duration > 0 else {
            throw SimpleCutError("“\(name)” has no video or sound that macOS can read.")
        }
        return MediaItem(name: name, path: url.path, bookmark: bookmark, kind: info.video != nil ? .video : .audio,
                         duration: info.duration, fps: info.fps, hasAudio: info.audio != nil)
    }
}

// MARK: - Filler

/// A tiny black video that gives pictures and black clips something to play against.
enum Filler {
    static func url() async throws -> URL {
        try Storage.standard.prepare()
        let url = Storage.standard.folder.appendingPathComponent("Filler.mov")
        if FileManager.default.fileExists(atPath: url.path) {
            if let info = try? await SourceCache.shared.info(url), info.video != nil { return url }
            try FileManager.default.removeItem(at: url)
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent("Filler-\(UUID().uuidString).mov")
        try await writeVideo(to: temporary, size: CGSize(width: 128, height: 72), fps: 30, frames: 60) { _ in 0 }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        return url
    }

    /// Writes a plain grey video; `shade` gives the brightness of each frame.
    static func writeVideo(to url: URL, size: CGSize, fps: Int, frames: Int, transform: CGAffineTransform = .identity,
                           labelled: Bool = true,
                           shade: @escaping (Int) -> UInt8) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)]
        if labelled {       // as cameras do; without it each version of macOS guesses differently
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? SimpleCutError("Video could not be written.") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer else { throw SimpleCutError("There was not enough memory to write video.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(shade(frame)),
                   CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
            else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SimpleCutError("Video could not be written.") }
    }
}

// MARK: - Building something playable

struct Built: @unchecked Sendable {
    var composition: AVMutableComposition
    var videoComposition: AVMutableVideoComposition
    var audioMix: AVMutableAudioMix
    var layers: [UUID: Layer]
    var filler: CMPersistentTrackID
    var highQuality: Bool
    var converts: Bool
    var lanes: [(track: CMPersistentTrackID, clips: [UUID])]     // which clips each sound track plays
    var waves: [String: Waveform]
    var total: Int
}

enum Builder {
    static func build(_ project: Project, size: CGSize, highQuality: Bool) async throws -> Built {
        let fps = project.fps
        let total = project.total
        guard total > 0 else { throw SimpleCutError("The timeline is empty.") }
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)) }
        let everything = CMTimeRange(start: .zero, duration: time(total))
        let composition = AVMutableComposition()

        func newTrack(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw SimpleCutError("The timeline could not be prepared for playback.") }
            return track
        }

        let filler = try newTrack(.video)
        let fillerInfo = try await SourceCache.shared.info(try await Filler.url())
        try filler.insertTimeRange(fillerInfo.videoRange, of: fillerInfo.video!, at: .zero)
        filler.scaleTimeRange(CMTimeRange(start: .zero, duration: fillerInfo.videoRange.duration), toDuration: everything.duration)

        var layersByClip: [UUID: Layer] = [:]
        func addLayer(_ clip: Clip, _ source: Layer.Source) { layersByClip[clip.id] = layer(for: clip, source, in: project) }

        /// One media track can only play one clip at a time, so overlapping clips get a second one.
        final class Lane {
            let track: AVMutableCompositionTrack
            var clips: [Clip] = []
            init(_ track: AVMutableCompositionTrack) { self.track = track }
        }
        func lane(for clip: Clip, in lanes: inout [Lane], _ type: AVMediaType, silence: Int = 0) throws -> Lane {
            if let free = lanes.first(where: { lane in lane.clips.last.map { $0.end + silence <= clip.start } ?? true }) { return free }
            let lane = Lane(try newTrack(type))
            lanes.append(lane)
            return lane
        }

        // Listening to every sound is only needed when some music has to give way.
        var waves: [String: Waveform] = [:]
        let sounding = project.trackIDs.flatMap { project.clips(on: $0) }.filter(project.hasSound)
        if sounding.contains(where: \.lowers) {
            for clip in sounding where !clip.lowers {
                if let item = project.mediaItem(clip.mediaID), !item.isMissing, waves[item.path] == nil {
                    waves[item.path] = try await WaveformCache.shared.waveform(item.url)
                }
            }
        }
        var soundLanes: [(track: CMPersistentTrackID, clips: [UUID])] = []
        var converts = false

        func insert(_ clip: Clip, _ source: AVAssetTrack, _ range: CMTimeRange, origin: CMTime,
                    into track: AVMutableCompositionTrack) throws {
            let from = origin + CMTime(seconds: clip.sourceStart, preferredTimescale: 90_000)
            func stretched(_ time: CMTime, by factor: Double) -> CMTime {
                factor == 1 ? time : CMTime(seconds: time.seconds * factor, preferredTimescale: 90_000)
            }
            let wanted = CMTimeRange(start: from, duration: stretched(time(clip.length), by: clip.speed))
            let usable = wanted.intersection(range)
            guard usable.duration > .zero else { return }
            let place = time(clip.start) + stretched(usable.start - from, by: 1 / clip.speed)
            try track.insertTimeRange(usable, of: source, at: place)
            if clip.speed != 1 {
                let length = usable == wanted ? time(clip.length) : stretched(usable.duration, by: 1 / clip.speed)
                track.scaleTimeRange(CMTimeRange(start: place, duration: usable.duration), toDuration: length)
            }
        }

        for trackID in project.trackIDs {
            var videoLanes: [Lane] = [], audioLanes: [Lane] = []
            for clip in project.clips(on: trackID) {
                if let title = clip.title { addLayer(clip, .title(title)); continue }
                guard let item = project.mediaItem(clip.mediaID), !item.isMissing else { continue }
                if clip.kind == .picture { addLayer(clip, .picture(item.url)); continue }
                guard clip.kind == .video || clip.kind == .audio else { continue }
                let info = try await SourceCache.shared.info(item.url)
                if clip.kind == .video, let video = info.video {
                    let lane = try lane(for: clip, in: &videoLanes, .video)
                    try insert(clip, video, info.videoRange, origin: info.start, into: lane.track)
                    converts = converts || info.needsConversion
                    lane.clips.append(clip)
                    addLayer(clip, .track(lane.track.trackID, transform: info.transform, size: info.size))
                }
                if let audio = info.audio, clip.kind == .audio || !clip.audioDetached {
                    // A fade in needs a little silence before it on its track.
                    let lane = try lane(for: clip, in: &audioLanes, .audio, silence: heard(clip, in: project).soundFadeIn > 0 ? max(1, fps / 5) : 0)
                    try insert(clip, audio, info.audioRange, origin: info.start, into: lane.track)
                    lane.clips.append(clip)
                }
            }
            for lane in audioLanes {
                // An audio track that ended up empty makes exports fail.
                if lane.track.segments.isEmpty { composition.removeTrack(lane.track) } else {
                    soundLanes.append((lane.track.trackID, lane.clips.map(\.id)))
                }
            }
        }

        let video = instructions(for: project, layers: layersByClip, filler: filler.trackID, size: size, highQuality: highQuality, converts: converts)
        let mix = soundMix(for: project, composition: composition, lanes: soundLanes, waves: waves)
        return Built(composition: composition, videoComposition: video, audioMix: mix, layers: layersByClip, filler: filler.trackID,
                     highQuality: highQuality, converts: converts, lanes: soundLanes, waves: waves, total: total)
    }

    /// A clip with the fades it really gets: sound crossfades wherever the pictures do.
    private static func heard(_ clip: Clip, in project: Project) -> Clip {
        let shared = project.shared(clip.id)
        var heard = clip
        heard.soundFadeIn = max(clip.soundFadeIn, shared.before)
        heard.soundFadeOut = max(clip.soundFadeOut, shared.after)
        return heard
    }

    /// Every volume, fade and lowering. Without a mix, an export keeps each sound track separate and most players play only the first.
    private static func soundMix(for project: Project, composition: AVMutableComposition,
                                 lanes: [(track: CMPersistentTrackID, clips: [UUID])], waves: [String: Waveform]) -> AVMutableAudioMix {
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(project.fps)) }
        let ducking = waves.isEmpty ? nil : Ducking(project, waves: waves)
        let mix = AVMutableAudioMix()
        mix.inputParameters = lanes.compactMap { lane -> AVMutableAudioMixInputParameters? in
            guard let track = composition.track(withTrackID: lane.track) else { return nil }
            let levels = AVMutableAudioMixInputParameters(track: track)
            var previousEnd = 0
            for clip in lane.clips.compactMap({ project.clip($0) }).map({ heard($0, in: project) }) {
                // The volume takes a moment to drop, so bring it down in the silence before a fade in; otherwise it clicks.
                if clip.soundFadeIn > 0, clip.start > previousEnd { levels.setVolume(0, at: time(previousEnd)) }
                previousEnd = clip.end
                let points = Envelope(clip, ducking: ducking, fps: project.fps).points
                for (from, to) in zip(points, points.dropFirst()) {
                    if from.gain == to.gain { levels.setVolume(Float(from.gain), at: time(from.frame)) } else {
                        levels.setVolumeRamp(fromStartVolume: Float(from.gain), toEndVolume: Float(to.gain),
                                             timeRange: CMTimeRange(start: time(from.frame), end: time(to.frame)))
                    }
                }
            }
            return levels
        }
        return mix
    }

    static func layer(for clip: Clip, _ source: Layer.Source, in project: Project) -> Layer {
        var layer = Layer(source: source, clip: clip)
        layer.fps = project.fps
        if let slide = clip.slideIn { layer.enter = .init(kind: .slide(slide.edge), frames: min(slide.frames, clip.length)) }
        if let slide = clip.slideOut { layer.exit = .init(kind: .slide(slide.edge), frames: min(slide.frames, clip.length)) }
        // Transitions with the neighbouring clips replace the clip's own slides.
        let shared = project.shared(clip.id)
        if shared.before > 0, let kind = clip.transition?.kind {
            layer.enter = .init(kind: kind.arrival, frames: shared.before)
        }
        if shared.after > 0, let i = project.main.firstIndex(where: { $0.id == clip.id }),
           let kind = project.main[i + 1].transition?.kind {
            layer.exit = .init(kind: kind.departure, frames: shared.after)
        }
        return layer
    }

    /// New drawing instructions and volumes, for changes that affect nothing else. Takes no time, unlike building everything again.
    static func redraw(_ built: Built, for project: Project) -> Built {
        var result = built
        for clip in project.clips(on: .main) + project.extra + project.titles {
            guard let old = built.layers[clip.id] else { continue }
            result.layers[clip.id] = layer(for: clip, clip.title.map { .title($0) } ?? old.source, in: project)
        }
        result.videoComposition = instructions(for: project, layers: result.layers, filler: built.filler,
                                               size: built.videoComposition.renderSize, highQuality: built.highQuality, converts: built.converts)
        result.audioMix = soundMix(for: project, composition: built.composition, lanes: built.lanes, waves: built.waves)
        return result
    }

    private static func instructions(for project: Project, layers: [UUID: Layer], filler: CMPersistentTrackID, size: CGSize,
                                     highQuality: Bool, converts: Bool) -> AVMutableVideoComposition {
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(project.fps)) }
        // One drawing instruction for every stretch in which the same clips are visible.
        let visible = project.clips(on: .main) + project.clips(on: .extra) + project.titles     // bottom first
        let edges = Set([0, project.total] + visible.flatMap { [$0.start, $0.end] }).sorted()
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = converts ? Compositor.self : OriginalCompositor.self
        video.renderSize = size
        video.frameDuration = time(1)
        video.instructions = zip(edges, edges.dropFirst()).map { from, to in
            Instruction(timeRange: CMTimeRange(start: time(from), end: time(to)),
                        layers: visible.filter { $0.start <= from && $0.end >= to }.compactMap { layers[$0.id] },
                        fps: project.fps, filler: filler, highQuality: highQuality)
        }
        // HDR and the like need macOS to convert them. Asking when it is not needed makes macOS 15 guess at files without a colour label,
        // which turns their dark greys almost black. The compositor labels its own frames either way.
        if converts {
            video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }
        return video
    }

    static func still(_ built: Built, frame: Int) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let step = built.videoComposition.frameDuration
        let shown = min(max(0, frame), built.total - 1)
        return try? await generator.image(at: CMTime(value: CMTimeValue(shown * 2 + 1), timescale: step.timescale * 2)).image
    }
}

// MARK: - Export

enum ExportQuality: String, CaseIterable, Identifiable {
    case hd, uhd
    var id: String { rawValue }
    var label: String { self == .hd ? "1080p" : "4K" }
    func size(_ shape: FrameShape) -> CGSize { shape.size(self == .hd ? 1080 : 2160) }
}

enum ExportKind: String, CaseIterable, Identifiable {
    case video, sound, frame
    var id: String { rawValue }
    var label: String {
        switch self {
        case .video: return "Video"
        case .sound: return "Sound only"
        case .frame: return "One picture"
        }
    }
}

final class Exporter: @unchecked Sendable {
    private let lock = NSLock()
    private var session: AVAssetExportSession?
    private var fast: FastExport?
    private var cancelled = false

    func cancel() {
        let running = lock.withLock { cancelled = true; return (session, fast) }
        running.0?.cancelExport()
        running.1?.cancel()
    }

    /// Saves one frame as a PNG picture.
    static func exportFrame(_ project: Project, frame: Int, quality: ExportQuality, to url: URL) async throws {
        let built = try await Builder.build(project, size: quality.size(project.shape), highQuality: true)
        guard let image = await Builder.still(built, frame: frame),
              let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The picture could not be made.")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The picture could not be saved.") }
    }

    /// Writes to a temporary file first, so a failed export never damages an existing video.
    func export(_ project: Project, quality: ExportQuality, codec: ExportCodec = .h264, soundOnly: Bool = false, part: CMTimeRange? = nil,
                allowsFast: Bool = true, to url: URL,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        let missing = project.media.filter(\.isMissing).map(\.name)
        guard missing.isEmpty else {
            throw SimpleCutError("These files are missing, so the export was not started:\n" + missing.joined(separator: "\n"))
        }
        let built = try await Builder.build(project, size: quality.size(project.shape), highQuality: true)
        if soundOnly {
            guard !built.composition.tracks(withMediaType: .audio).isEmpty else { throw SimpleCutError("There is no sound on the timeline.") }
            built.composition.tracks(withMediaType: .video).forEach(built.composition.removeTrack)
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".SimpleCut-\(UUID().uuidString).\(soundOnly ? "m4a" : "mp4")")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Exporting a video")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        if !soundOnly, allowsFast, FastExport.suits(codec) {
            do {
                let job = try FastExport(built, fps: project.fps, quality: quality, part: part, to: temporary)
                guard lock.withLock({ if !cancelled { fast = job }; return !cancelled }) else { throw CancellationError() }
                try await job.run(progress: progress)
                return try Exporter.move(temporary, to: url)
            } catch {
                if error is CancellationError || lock.withLock({ cancelled }) { throw CancellationError() }
                // Carry on with the ready-made exporter below.
                try? FileManager.default.removeItem(at: temporary)
                lock.withLock { fast = nil }
            }
        }
        guard let session = AVAssetExportSession(asset: built.composition, presetName: soundOnly ? AVAssetExportPresetAppleM4A : codec.preset(quality)) else {
            throw SimpleCutError("This Mac cannot export in \(soundOnly ? "this sound format" : "\(quality.label) \(codec.label)").")
        }
        if !soundOnly { session.videoComposition = built.videoComposition }
        session.audioTimePitchAlgorithm = .spectral      // natural voices at other speeds
        session.audioMix = built.audioMix
        session.outputURL = temporary
        session.outputFileType = soundOnly ? .m4a : .mp4
        session.shouldOptimizeForNetworkUse = true
        if let part { session.timeRange = part }
        guard lock.withLock({ if !cancelled { self.session = session }; return !cancelled }) else { throw CancellationError() }

        let watcher = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }
        watcher.cancel()
        if lock.withLock({ cancelled }) { throw CancellationError() }
        guard session.status == .completed else {
            throw session.error ?? SimpleCutError("The export did not finish.")
        }
        try Exporter.move(temporary, to: url)
    }

    private static func move(_ temporary: URL, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}
