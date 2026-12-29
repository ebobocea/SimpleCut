import AVFoundation
import SwiftUI

/// The part of a library file to use, in seconds from its beginning.
struct Marks: Equatable {
    var start: Double?
    var end: Double?

    /// Never leaves an empty part: a mark on the wrong side of the other one replaces it.
    mutating func setStart(_ time: Double) { start = time; if let end, end <= time { self.end = nil } }
    mutating func setEnd(_ time: Double) { end = time; if let start, start >= time { self.start = nil } }
    func length(of duration: Double) -> Double { max(0, min(end ?? duration, duration) - (start ?? 0)) }
}

extension Project {
    /// A new clip with only the marked part of the file.
    func newClip(for item: MediaItem, marks: Marks?) -> Clip {
        var clip = newClip(for: item)
        guard let marks, item.kind != .picture else { return clip }
        clip.sourceStart = min(max(0, marks.start ?? 0), max(0, item.duration - 1 / Double(fps)))
        clip.length = max(1, Int((marks.length(of: item.duration) * Double(fps)).rounded()))
        if let limit = available(for: clip) { clip.length = min(clip.length, limit) }
        return clip
    }

    /// Puts clips on the main track exactly at a frame, cutting the clip that is there. Returns the frame after the last one.
    /// Inside a transition, which cannot be cut, they go to the nearest join.
    mutating func insertMain(_ new: [Clip], cuttingAt frame: Int) -> Int {
        var index = mainIndex(near: frame)
        if let under = clips(on: .main).first(where: { $0.start < frame && $0.end > frame }), let right = cut(under.id, at: frame) {
            tidy()
            index = main.firstIndex { $0.id == right } ?? index
        } else if frame >= mainLength { index = main.count }
        // Titles and sounds over the second half must move with it, so they are looked after before the cut is forgotten.
        let split = self
        for (i, clip) in new.enumerated() { insertMain(clip, at: index + i) }
        tidy()
        follow(from: split)
        return new.last.flatMap { self.clip($0.id)?.end } ?? frame
    }

    /// The first audio track that is free for the whole length, or the first one.
    func freeAudioTrack(at frame: Int, length: Int) -> TrackID {
        audio.indices.map { TrackID.audio($0) }.first { track in
            !clips(on: track).contains { $0.start < frame + length && $0.end > frame }
        } ?? .audio(0)
    }
}

/// Plays one library file by itself. The timeline has its own player, which this never touches.
@MainActor
final class FilePreview: ObservableObject {
    @Published private(set) var item: MediaItem?
    @Published private(set) var isReady = false       // a file can be seen
    @Published private(set) var playhead = 0
    @Published private(set) var isPlaying = false
    /// By path, kept until SimpleCut quits.
    @Published private(set) var marks: [String: Marks] = [:]
    private(set) var fps = 25
    private(set) var total = 1
    let player = AVPlayer()

    private var loading: Task<Void, Never>?
    private var observer: Any?
    private var isSeeking = false
    private var nextSeek: Int?
    private var hasStarted = false

    var current: Marks { item.flatMap { marks[$0.path] } ?? Marks() }
    private func frame(_ time: Double) -> Int { Int((time * Double(fps)).rounded()) }
    var startFrame: Int { min(total - 1, frame(current.start ?? 0)) }
    var endFrame: Int { current.end.map { min(total, max(1, frame($0))) } ?? total }

    func show(_ new: MediaItem, shape: FrameShape, usualRate: Int) {
        guard new.path != item?.path || !isReady else { return }
        loading?.cancel()
        stop()
        item = new
        fps = new.fps > 0 ? Project.frameRates.min { abs(Double($0) - new.fps) < abs(Double($1) - new.fps) }! : usualRate
        // Built like a timeline with one clip, so that its colours are exactly those it will have in the film.
        var project = Project()
        project.fps = fps
        project.shape = shape
        project.remember(new)
        let clip = project.newClip(for: new)
        if new.kind == .audio { project.insertFree(clip, near: 0, on: .audio(0)) } else { project.insertMain(clip, at: 0) }
        total = max(1, project.total)
        playhead = startFrame
        if observer == nil {
            player.actionAtItemEnd = .pause
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.moved(to: time) }
            }
        }
        loading = Task {
            guard let made = try? await Builder.build(project, size: shape.previewSize, highQuality: false), !Task.isCancelled else { return }
            let next = AVPlayerItem(asset: made.composition)
            next.videoComposition = made.videoComposition
            next.audioMix = made.audioMix
            isSeeking = false
            nextSeek = nil
            player.replaceCurrentItem(with: next)
            isReady = true
            if isPlaying { play() } else { seek(to: playhead) }
        }
    }

    func close() {
        guard item != nil else { return }
        loading?.cancel()
        stop()
        item = nil
        isReady = false
        player.replaceCurrentItem(with: nil)
    }

    private func stop() { isPlaying = false; hasStarted = false; player.pause() }

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard let item, item.kind != .picture else { return }
        // From the start of the marked part when at its end, or at the end of the file.
        if playhead >= total - 1 || playhead == endFrame { playhead = startFrame }
        isPlaying = true
        hasStarted = false
        guard isReady, let playing = player.currentItem else { return }
        nextSeek = nil
        player.seek(to: CMTime(value: CMTimeValue(playhead), timescale: CMTimeScale(fps)), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying, self.player.currentItem === playing else { return }
                self.player.play()
                self.hasStarted = true
            }
        }
    }

    func pause() {
        guard isPlaying else { return }
        stop()
        seek(to: playhead)
    }

    private func moved(to time: CMTime) {
        guard isPlaying, hasStarted else { return }
        let before = playhead, now = Int((time.seconds * Double(fps) + 0.01).rounded(.down))
        playhead = min(max(0, now), total)
        // Stops at the end mark, unless playing was started beyond it.
        if current.end != nil, before < endFrame, now >= endFrame { move(to: endFrame) }
        else if player.rate == 0, player.timeControlStatus == .paused { stop(); playhead = min(playhead, total) }
    }

    /// Goes to a frame and stays there.
    func move(to frame: Int) {
        if isPlaying { stop() }
        playhead = min(max(0, frame), total)
        seek(to: playhead)
    }

    private func seek(to frame: Int) {
        guard isReady, let playing = player.currentItem else { return }
        let shown = min(max(0, frame), total - 1)
        if isSeeking { nextSeek = shown; return }
        isSeeking = true
        let time = CMTime(value: CMTimeValue(shown * 2 + 1), timescale: CMTimeScale(fps * 2))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === playing else { return }
                self.isSeeking = false
                if let next = self.nextSeek { self.nextSeek = nil; self.seek(to: next) }
            }
        }
    }

    // MARK: Marks

    func markStart() {
        guard let item, item.kind != .picture else { return }
        marks[item.path, default: Marks()].setStart(Double(min(playhead, total - 1)) / Double(fps))
    }
    /// The frame being shown is the last one used.
    func markEnd() {
        guard let item, item.kind != .picture else { return }
        // Where playing stopped at the mark, the playhead already stands just after it.
        let frame = playhead == endFrame && current.end != nil ? playhead : min(playhead + 1, total)
        marks[item.path, default: Marks()].setEnd(Double(frame) / Double(fps))
        if isPlaying { move(to: endFrame) }
    }
    func forgetMarks() { marks = [:] }
    func clearMarks() { if let item { marks[item.path] = nil } }
}

// MARK: - Library or timeline

extension AppModel {
    /// Whether the viewer shows a library file. The keys then belong to the library.
    var isInLibrary: Bool { preview.item != nil }

    func watch(_ item: MediaItem?) {
        guard let item, !item.isMissing else { preview.close(); return }
        pause()
        preview.show(item, shape: project.shape, usualRate: project.fps)
    }

    func backToTimeline() { preview.close() }

    func viewerPlay() { isInLibrary ? preview.togglePlay() : togglePlay() }
    func viewerStep(by frames: Int) { isInLibrary ? preview.move(to: preview.playhead + frames) : scrub(to: transport.playhead + frames) }
    func viewerStart() { isInLibrary ? preview.move(to: 0) : movePlayhead(to: 0) }
    func viewerEnd() { isInLibrary ? preview.move(to: preview.total) : movePlayhead(to: project.total) }

    /// The files selected in the library, in the order shown there.
    var pickedFiles: [MediaItem] { shownLibrary.filter { librarySelection.contains($0.id) && !$0.isMissing } }

    /// Adds the marked part of the selected files and stays in the library, ready for the next one.
    func addPicked(atPlayhead: Bool) {
        let items = pickedFiles
        guard !items.isEmpty else { NSSound.beep(); return }
        keepsPreview = true
        defer { keepsPreview = false }
        guard atPlayhead, !project.isEmpty else {
            addToTimeline(items)
            if let selection, let clip = project.clip(selection) { movePlayhead(to: clip.end) }
            return
        }
        let moment = Double(transport.playhead) / Double(project.fps)
        var last: UUID?, end = transport.playhead
        edit { project in
            project.decideRate(from: items)
            let playhead = Int((moment * Double(project.fps)).rounded())
            end = playhead
            let pictures = items.filter { $0.kind != .audio }, sounds = items.filter { $0.kind == .audio }
            for item in items where project.mediaItem(item.id)?.isMissing != false { project.remember(item) }
            let clips = pictures.map { project.newClip(for: $0, marks: preview.marks[$0.path]) }
            if !clips.isEmpty { end = project.insertMain(clips, cuttingAt: playhead); last = clips.last?.id }
            var position = playhead
            for item in sounds {
                let clip = project.newClip(for: item, marks: preview.marks[item.path])
                project.insertFree(clip, near: position, on: project.freeAudioTrack(at: position, length: clip.length))
                position = project.clip(clip.id)?.end ?? position
                if clips.isEmpty { end = position; last = clip.id }
            }
        }
        selection = last
        movePlayhead(to: end)
    }

    /// Chosen by hand, a frame rate is kept even if the first video has another.
    func chooseFrameRate(_ rate: Int) {
        edit { $0.changeFrameRate(to: rate); $0.rateSource = .hand }
    }
}

// MARK: - Views

/// Lies over the viewer while it shows a library file.
struct PreviewOverlay: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preview: FilePreview

    var body: some View {
        if let item = preview.item {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                    Text("Library: " + item.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Back to Timeline") { model.backToTimeline() }.controlSize(.small).help("Shows your film again (esc). Clicking the timeline does the same.").fixedSize()
                }
                .padding(.horizontal, 10).frame(height: 30).background(Color.accentColor.opacity(0.85))
                if item.kind == .audio { Spacer(); Image(systemName: "music.note").font(.system(size: 64)).foregroundColor(.secondary) }
                Spacer(minLength: 0)
                VStack(spacing: 7) {
                    if item.kind != .picture { PreviewScrubber(preview: preview).frame(height: 22) }
                    HStack(spacing: 6) {
                        if item.kind != .picture {
                            button("Start", "I", "Use the file from here") { preview.markStart() }
                            button("End", "O", "Use the file up to here") { preview.markEnd() }
                            if preview.current != Marks() {
                                Button { preview.clearMarks() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                                    .help("Use the whole file again").accessibilityLabel("Clear start and end")
                            }
                            Text(String(format: "%.1f s", preview.current.length(of: item.duration))).monospacedDigit().foregroundColor(.white.opacity(0.8)).fixedSize()
                        }
                        Spacer(minLength: 0)
                        button("Insert", "W", "Inserts it at the timeline’s playhead, cutting the clip there") { model.addPicked(atPlayhead: true) }
                        button("Add to End", "E", "Adds it to the end of the timeline") { model.addPicked(atPlayhead: false) }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.vertical, 8).background(Color.black.opacity(0.7))
            }
            .foregroundColor(.white)
        }
    }

    private func button(_ name: String, _ key: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { HStack(spacing: 4) { Text(name); Text(key).font(.caption.bold()).foregroundColor(.secondary) } }
            .fixedSize().help("\(help) (\(key))").accessibilityLabel(name)
    }
}

/// The length of the file, with the chosen part in blue.
struct PreviewScrubber: View {
    @ObservedObject var preview: FilePreview

    var body: some View {
        GeometryReader { space in
            let width = space.size.width, scale = width / CGFloat(max(1, preview.total))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.22)).frame(height: 12)
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor)
                    .frame(width: max(2, CGFloat(preview.endFrame - preview.startFrame) * scale), height: 12).offset(x: CGFloat(preview.startFrame) * scale)
                Rectangle().fill(Color.red).frame(width: 2, height: 22).offset(x: min(width - 2, CGFloat(preview.playhead) * scale))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { preview.move(to: Int(($0.location.x / max(1, scale)).rounded(.down))) })
        }
        .accessibilityElement().accessibilityLabel("Place in the file").accessibilityValue(timecode(preview.playhead, fps: preview.fps))
        .accessibilityAdjustableAction { preview.move(to: preview.playhead + ($0 == .increment ? preview.fps : -preview.fps)) }
    }
}
