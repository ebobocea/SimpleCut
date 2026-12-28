import AVFoundation

/// Lowers music while someone speaks. "Speech" is any clear sound on clips that are not themselves set to be lowered.
struct Ducking {
    static let level = 0.18       // how loud the music stays
    var ranges: [Range<Int>]      // project frames with speech, in order, far enough apart for the ramps below
    let attack: Int, release: Int

    init(_ project: Project, waves: [String: Waveform]) {
        let fps = Double(project.fps)
        attack = max(1, Int(fps * 0.3)); release = max(1, Int(fps * 0.5))
        ranges = []
        guard project.audio.joined().contains(where: \.lowers) || (project.main + project.extra).contains(where: \.lowers) else { return }
        var spoken = [Bool](repeating: false, count: project.total)
        for clip in project.trackIDs.flatMap({ project.clips(on: $0) }) where project.hasSound(clip) && !clip.lowers && clip.volume > 0 {
            guard let item = project.mediaItem(clip.mediaID), let wave = waves[item.path] else { continue }
            let levels = (0..<clip.length).map { frame -> Double in
                let from = clip.sourceStart + Double(frame) / fps * clip.speed
                return wave.peak(from: from, to: from + clip.speed / fps) * clip.loudness(at: from)
            }
            // Compared with the clip's own loud parts, so quiet recordings work and steady background noise does not count.
            let loud = levels.sorted()[min(levels.count - 1, levels.count * 9 / 10)]
            let threshold = max(0.05, loud * 0.3)
            for (i, level) in levels.enumerated() where level > threshold { spoken[clip.start + i] = true }
        }
        var found: [Range<Int>] = []
        var start: Int?
        for i in 0...spoken.count {
            if i < spoken.count, spoken[i] { start = start ?? i } else if let begun = start { found.append(begun..<i); start = nil }
        }
        // Join words into sentences, then ignore clicks and knocks.
        var joined: [Range<Int>] = []
        for range in found {
            if let last = joined.last, range.lowerBound - last.upperBound < attack + release + 1 {
                joined[joined.count - 1] = last.lowerBound..<range.upperBound
            } else { joined.append(range) }
        }
        ranges = joined.filter { Double($0.count) >= fps * 0.15 }
    }

    func gain(at frame: Int) -> Double {
        for range in ranges {
            if frame < range.lowerBound - attack { return 1 }
            if frame < range.lowerBound { return 1 - (1 - Ducking.level) * Double(frame - range.lowerBound + attack) / Double(attack) }
            if frame <= range.upperBound { return Ducking.level }
            if frame < range.upperBound + release { return Ducking.level + (1 - Ducking.level) * Double(frame - range.upperBound) / Double(release) }
        }
        return 1
    }
    var corners: [Int] { ranges.flatMap { [$0.lowerBound - attack, $0.lowerBound, $0.upperBound, $0.upperBound + release] } }
}

/// How loud a clip is over time: its volume line, its fades and any lowering, as straight lines between points.
struct Envelope {
    var points: [(frame: Int, gain: Double)]

    init(_ clip: Clip, ducking: Ducking?, fps: Int) {
        let fade = Clip.fitted(clip.soundFadeIn, clip.soundFadeOut, length: clip.length)
        let ducking = clip.lowers ? ducking : nil
        func gain(_ frame: Int) -> Double {
            var gain = clip.loudness(at: clip.moment(atFrame: Double(frame), fps: fps)) * (ducking?.gain(at: frame) ?? 1)
            if fade.in > 0 { gain *= min(1, Double(frame - clip.start) / Double(fade.in)) }
            if fade.out > 0 { gain *= min(1, Double(clip.end - frame) / Double(fade.out)) }
            return max(0, gain)
        }
        var frames: Set<Int> = [clip.start, clip.end]
        if fade.in > 0 { frames.insert(clip.start + fade.in) }
        if fade.out > 0 { frames.insert(clip.end - fade.out) }
        for corner in ducking?.corners ?? [] where corner > clip.start && corner < clip.end { frames.insert(corner) }
        for point in clip.volumePoints {
            let frame = Int(clip.frame(of: point.time, fps: fps).rounded())
            if frame > clip.start && frame < clip.end { frames.insert(frame) }
        }
        points = frames.sorted().map { ($0, gain($0)) }
    }
}

/// Measures each file's sound once, however many parts of the app ask for it, and keeps the result on disk.
actor WaveformCache {
    static let shared = WaveformCache()
    private var tasks: [String: Task<Waveform, Error>] = [:]

    func waveform(_ url: URL, progress: @escaping @Sendable (Waveform) async -> Void = { _ in }) async throws -> Waveform {
        let saved = WaveformCache.file(for: url)
        let key = saved?.path ?? url.path
        if let known = tasks[key] { return try await known.value }
        let previous = tasks.values
        let task = Task.detached(priority: .utility) { () throws -> Waveform in
            if let saved, let data = try? Data(contentsOf: saved) { return Waveform(peaks: [UInt8](data)) }
            // One file at a time, so an old Mac stays responsive.
            for other in previous { _ = try? await other.value }
            let made = try await Waveform.measure(url, progress: progress)
            if let saved {
                try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(made.peaks).write(to: saved, options: .atomic)
            }
            return made
        }
        tasks[key] = task
        do { return try await task.value } catch { tasks[key] = nil; throw error }
    }

    /// Named after the file's path, size and date, so a changed file is measured again.
    private static func file(for url: URL) -> URL? {
        guard let facts = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = facts[.size] as? Int, let date = facts[.modificationDate] as? Date else { return nil }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(url.path)|\(size)|\(date.timeIntervalSince1970)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return Storage.standard.folder.appendingPathComponent("Waveforms").appendingPathComponent(String(hash, radix: 16) + ".peaks")
    }
}

/// Records the microphone to a file in Movies › SimpleCut Recordings.
@MainActor
final class VoiceRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    private var recorder: AVAudioRecorder?
    private(set) var startFrame = 0
    /// Seconds recorded before the picture really began to move; skipped so the voice stays in time.
    private(set) var lead: Double?

    static func allowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(at frame: Int) throws {
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("SimpleCut Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = folder.appendingPathComponent("Voice-over \(format.string(from: Date())).m4a")
        let recorder = try AVAudioRecorder(url: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
        guard recorder.record() else { throw SimpleCutError("Recording could not start. Check that a microphone is connected.") }
        self.recorder = recorder
        startFrame = frame
        lead = nil
        isRecording = true
    }

    /// Called while the picture plays: `played` is how far it has moved since the start.
    func pictureMoved(_ played: Double) {
        if isRecording, lead == nil, played > 0, let recorder { lead = max(0, recorder.currentTime - played) }
    }

    func stop() -> URL? {
        guard let recorder else { return nil }
        recorder.stop()
        self.recorder = nil
        isRecording = false
        return recorder.url
    }
}
