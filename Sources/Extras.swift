import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

extension Project {
    // MARK: Freeze frame

    /// Holds a picture of one frame at that frame, moving everything after it along. Returns the new clip.
    mutating func freeze(_ id: UUID, at frame: Int, with item: MediaItem, frames: Int) -> UUID? {
        guard let track = track(of: id), let clip = clip(id), frame >= clip.start, frame < clip.end, !isInTransition(clip, at: frame) else { return nil }
        remember(item)
        var still = newClip(for: item)
        still.name = "Freeze: " + clip.name
        still.length = max(1, frames)
        // It should look exactly like the clip it comes from.
        still.crop = clip.crop; still.turns = clip.turns; still.fills = clip.fills; still.blursBehind = clip.blursBehind
        still.adjustment = clip.adjustment; still.greenScreen = clip.greenScreen
        still.layout = clip.layout; still.corner = clip.corner; still.pipSize = clip.pipSize; still.pipPlace = clip.pipPlace
        still.follows = clip.follows
        if track == .main {
            guard var index = main.firstIndex(where: { $0.id == id }) else { return nil }
            if frame > clip.start {
                let before = self
                cut(id, at: frame)
                tidy()
                follow(from: before)
                index += 1
            }
            let before = self
            insertMain(still, at: index)
            tidy()
            follow(from: before)
        } else {
            if frame > clip.start { cut(id, at: frame) }
            shift(Set(clips(on: track).filter { $0.start >= frame }.map(\.id)), by: still.length)
            insertFree(still, near: frame, on: track)
        }
        return still.id
    }

    // MARK: Markers

    /// Adds a marker, or takes away the one that is there.
    mutating func toggleMarker(at frame: Int) {
        if let i = markers.firstIndex(of: frame) { markers.remove(at: i) } else { markers = (markers + [frame]).sorted() }
    }

    var withoutMarkers: Project { var result = self; result.markers = []; return result }
}

/// How loud a clip sounds, for making clips similar.
enum Loudness {
    static let target = 0.5

    /// The level that the loud parts of a clip reach, leaving out silence. Nil if there is nothing to hear.
    static func level(of clip: Clip, in wave: Waveform, fps: Int) -> Double? {
        let seconds = Double(clip.length) / Double(fps) * clip.speed
        var levels: [Double] = []
        for i in 0..<max(1, Int(seconds * Waveform.rate)) {
            let time = clip.sourceStart + Double(i) / Waveform.rate
            let shape = clip.volumePoints.isEmpty || clip.volume == 0 ? 1 : clip.loudness(at: time) / clip.volume
            let level = wave.peak(from: time, to: time + 1 / Waveform.rate) * shape
            if level > 0.02 { levels.append(level) }
        }
        guard levels.count > 10 else { return nil }
        return levels.sorted()[levels.count * 9 / 10]
    }

    static func volume(for level: Double) -> Double { Clip.settled(min(Clip.loudest, max(0.2, target / level))) }
}

enum FreezeFrame {
    /// One frame of a clip's video at full size, with exactly the colours the preview shows, saved as a picture.
    static func make(_ clip: Clip, at frame: Int, in project: Project, folder: URL) async throws -> URL {
        guard let item = project.mediaItem(clip.mediaID), !item.isMissing else { throw SimpleCutError("The video file is missing.") }
        let info = try await SourceCache.shared.info(item.url)
        let shape = CGRect(origin: .zero, size: info.size).applying(info.transform).size
        var small = Project()
        small.fps = project.fps
        small.remember(item)
        var plain = Clip(kind: .video, mediaID: item.id, name: clip.name, length: 1,
                         sourceStart: min(clip.moment(atFrame: Double(frame), fps: project.fps), max(0, item.duration - 1.5 / Double(project.fps))))
        plain.audioDetached = true
        small.insertMain(plain, at: 0)
        let size = CGSize(width: max(2, (abs(shape.width) / 2).rounded() * 2), height: max(2, (abs(shape.height) / 2).rounded() * 2))
        let built = try await Builder.build(small, size: size, highQuality: true)
        // The values are kept as they are and only named sRGB, as every picture is, so nothing shifts between video and still.
        guard let image = await Builder.still(built, frame: 0)?.copy(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
            throw SimpleCutError("The frame could not be read from “\(clip.name)”.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = item.url.deletingPathExtension().lastPathComponent
        var url = folder.appendingPathComponent("\(base) freeze.png"), number = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(base) freeze \(number).png"); number += 1 }
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The picture could not be saved.")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The picture could not be saved.") }
        return url
    }
}

extension AppModel {
    /// The video under the playhead that a freeze frame would come from.
    private var freezable: Clip? {
        let now = transport.playhead
        func covers(_ clip: Clip) -> Bool { clip.kind == .video && clip.start <= now && clip.end > now }
        return selected.compactMap { project.clip($0) }.first(where: covers) ?? project.clips(on: .main).last(where: covers)
    }

    func freezeFrame() {
        guard let clip = freezable else { errorMessage = "Put the playhead on a video first, at the moment you want to hold."; return }
        let frame = transport.playhead
        guard !project.isInTransition(clip, at: frame) else {
            errorMessage = "The playhead is inside a transition. Move it a little, then try again."
            return
        }
        pause()
        let project = project
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("SimpleCut Freeze Frames")
        Task {
            do {
                let url = try await FreezeFrame.make(clip, at: frame, in: project, folder: folder)
                guard let item = await importFiles([url]).first else { return }
                var added: UUID?
                edit { added = $0.freeze(clip.id, at: frame, with: item, frames: 2 * $0.fps) }
                if let added { select([added]) }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Even volume

    /// The selected clips, or every video with sound when nothing is selected. Music is only changed when it is selected.
    private var evenable: [Clip] {
        let chosen = selected.compactMap { project.clip($0) }.filter(project.hasSound)
        return chosen.isEmpty ? (project.clips(on: .main) + project.extra).filter(project.hasSound) : chosen
    }

    func evenOutVolume() {
        let clips = evenable, fps = project.fps, media = project.media
        guard !clips.isEmpty else { errorMessage = "There are no clips with sound to even out."; return }
        isListening = true
        Task {
            defer { isListening = false }
            var volumes: [UUID: Double] = [:]
            for clip in clips {
                guard let item = media.first(where: { $0.id == clip.mediaID }), !item.isMissing,
                      let wave = try? await WaveformCache.shared.waveform(item.url),
                      let level = Loudness.level(of: clip, in: wave, fps: fps) else { continue }
                volumes[clip.id] = Loudness.volume(for: level)
            }
            guard !volumes.isEmpty else { errorMessage = "Those clips are silent, so there was nothing to even out."; return }
            edit { project in for (id, volume) in volumes { project.update(id) { $0.volume = volume } } }
        }
    }

    // MARK: Markers

    func toggleMarker() {
        let frame = transport.playhead
        edit { $0.toggleMarker(at: frame) }
    }

    // MARK: Blurred background

    private var blurrable: [Clip] { selected.compactMap { project.clip($0) }.filter { ($0.kind == .video || $0.kind == .picture) && $0.layout == .full } }
    var canBlur: Bool { !blurrable.isEmpty }
    var isBlurring: Bool { canBlur && blurrable.allSatisfy(\.blursBehind) }

    func toggleBlur() {
        let ids = blurrable.map(\.id), on = !isBlurring
        // Filling the frame leaves no bars, so the two cannot be used together.
        edit { project in ids.forEach { project.update($0) { $0.blursBehind = on; if on { $0.fills = false } } } }
    }

    // MARK: Export estimate

    /// Exports two short pieces to see how big, and how slow, the whole would be.
    func updateEstimate() {
        estimateTask?.cancel()
        estimate = nil
        guard showsExport, exportProgress == nil, exportKind != .frame, !project.isEmpty else { return }
        let project = project, quality = exportQuality, codec = codec, soundOnly = exportKind == .sound
        estimateTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let found = try? await Exporter.estimate(project, quality: quality, codec: codec, soundOnly: soundOnly)
            if !Task.isCancelled { estimate = found ?? ExportEstimate(bytes: 0, seconds: 0) }
        }
    }
}

struct ExportEstimate: Equatable {
    /// From exporting short pieces; 0 when it could not be worked out. macOS packs short pieces tightly, so a whole film is often larger.
    var bytes: Int64
    var seconds: Double
    /// What macOS expects at the most for this format and size, or 0.
    var most: Int64 = 0

    var text: String {
        guard bytes > 0 else { return "The size could not be estimated." }
        /// Two figures are plenty for an estimate: 21 MB, not 20.7 MB.
        func rough(_ bytes: Int64) -> String {
            let step = pow(10, floor(log10(Double(max(bytes, 1)))) - 1)
            return Collector.sizeText(Int64((Double(bytes) / step).rounded() * step))
        }
        let time = seconds < 60 ? "less than a minute" : "about \(Int((seconds / 60).rounded(.up))) minutes"
        let size = Double(most) > Double(bytes) * 1.3 ? "\(rough(bytes)) to \(rough(most))" : rough(bytes)
        return "About \(size). Takes \(time)."
    }
}

extension Exporter {
    static func estimate(_ project: Project, quality: ExportQuality, codec: ExportCodec = .h264, soundOnly: Bool) async throws -> ExportEstimate {
        // Without hardware for it HEVC is so slow that a full sample could take minutes, so a glimpse has to do.
        let isSlow = !soundOnly && codec == .hevc && !HEVCCheck.hasHardware
        let length = Double(project.total) / Double(project.fps), piece = min(isSlow ? 0.4 : 2, length)
        // Two different moments, because a still title and a busy scene need very different amounts.
        let starts = length <= 4 ? [0] : isSlow && quality == .uhd ? [length * 0.5] : [length * 0.25 - piece / 2, length * 0.7 - piece / 2].map { max(0, $0) }
        var bytes = 0.0, time = 0.0
        for start in starts {
            try Task.checkCancellation()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCut-estimate-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: url) }
            let job = Exporter(), begun = Date()
            try await withTaskCancellationHandler {
                try await job.export(project, quality: quality, codec: codec, soundOnly: soundOnly,
                                     part: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: piece, preferredTimescale: 600)),
                                     to: url) { _ in }
            } onCancel: { job.cancel() }
            time += Date().timeIntervalSince(begun)
            bytes += Double((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let share = length / (piece * Double(starts.count))
        let most = soundOnly ? 0 : await most(project, quality, codec), found = Int64(bytes * share)
        return ExportEstimate(bytes: most > 0 ? min(found, most) : found, seconds: time * share, most: most)
    }

    private static func most(_ project: Project, _ quality: ExportQuality, _ codec: ExportCodec) async -> Int64 {
        guard let built = try? await Builder.build(project, size: quality.size(project.shape), highQuality: true),
              let session = AVAssetExportSession(asset: built.composition, presetName: codec.preset(quality)) else { return 0 }
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.outputFileType = .mp4
        return (try? await session.estimatedOutputFileLengthInBytes) ?? 0
    }
}
