import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let simpleCutProject = UTType(exportedAs: "app.simplecut.project", conformingTo: .json)
}

/// Kept apart from AppModel because it changes many times a second during playback.
@MainActor
final class Transport: ObservableObject {
    @Published var playhead = 0
    @Published var isPlaying = false
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var project = Project()
    @Published private(set) var library: [MediaItem] = []
    @Published private(set) var fileURL: URL?
    @Published private(set) var hasUnsavedChanges = false
    @Published private(set) var history = History()
    @Published var fadeSeconds = 1.0
    @Published var panelTab = PanelTab.transitions
    @Published var pictureSeconds = 4.0
    @Published var pictureMovement = "mixed"
    @Published var cropEditor: CropEditor?
    @Published var recents: [RecentProject] = []
    /// The start screen is showing in place of the editor.
    @Published var showsStart = UserDefaults.standard.object(forKey: "startsWithStart") as? Bool ?? true
    @Published var startsWithStart = UserDefaults.standard.object(forKey: "startsWithStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(startsWithStart, forKey: "startsWithStart") }
    }
    @Published var snaps = UserDefaults.standard.object(forKey: "snaps") as? Bool ?? true {
        didSet { UserDefaults.standard.set(snaps, forKey: "snaps") }
    }
    @Published var showsEffects = UserDefaults.standard.object(forKey: "showsEffects") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsEffects, forKey: "showsEffects") }
    }
    /// Selected timeline clips, in the order they were clicked.
    @Published private(set) var selected: [UUID] = [] {
        didSet { if selected != oldValue, let used = usedItem { infoItem = used } }
    }
    /// The clip clicked last. Setting it selects that clip alone.
    var selection: UUID? {
        get { selected.last }
        set { selected = newValue.map { [$0] } ?? [] }
    }
    @Published var librarySelection: Set<UUID> = []
    var libraryAnchor: UUID?      // where a ⇧-click starts from
    @Published var libraryFilter = LibraryFilter.all      // not remembered, so that no file seems to be gone at the next launch
    @Published var libraryLayout = LibraryLayout(rawValue: UserDefaults.standard.string(forKey: "libraryLayout") ?? "") ?? .list {
        didSet { UserDefaults.standard.set(libraryLayout.rawValue, forKey: "libraryLayout") }
    }
    /// The file the Info tab describes.
    @Published var infoItem: MediaItem?
    @Published var pixelsPerFrame = 4.0
    /// How tall the tracks are; 1 fits them all into the space.
    @Published var rowScale = min(max(UserDefaults.standard.object(forKey: "rowScale") as? Double ?? 1, Zoom.lowest), Zoom.tallest) {
        didSet { UserDefaults.standard.set(rowScale, forKey: "rowScale") }
    }
    @Published var errorMessage: String?
    @Published var isImporting = false
    @Published var showsExport = false
    @Published var showsZoom = false
    @Published var copying: CopyProgress?
    var copyStopper: Stopper?
    @Published var isListening = false
    @Published var estimate: ExportEstimate?
    var estimateTask: Task<Void, Never>?
    @Published var exportQuality = ExportQuality.hd
    @Published var exportKind = ExportKind.video
    @Published var exportCodec = ExportCodec.h264
    /// What this Mac can do in HEVC; nil until it has been tried.
    @Published var hevc: HEVCSupport?
    @Published var isCheckingHEVC = false
    @Published var exportProgress: Double?
    @Published var exportedURL: URL?
    static let usualDrawing = "Drawing: graphics chip"
    @Published var drawingMode = "Checking graphics…"
    /// Raised to ask the timeline to show the whole project.
    @Published var fitRequest = 0

    let transport = Transport()
    let preview = FilePreview()
    var keepsPreview = false      // while a library file is added without leaving the library
    let player = AVPlayer()
    let recorder = VoiceRecorder()
    let scrubSound = ScrubSound()
    /// Whether sound is heard while the playhead is dragged or stepped.
    @Published var scrubsSound = UserDefaults.standard.object(forKey: "scrubsSound") as? Bool ?? true {
        didSet { UserDefaults.standard.set(scrubsSound, forKey: "scrubsSound") }
    }
    let storage: Storage
    let clipboard: NSPasteboard

    /// The self-test uses a model of its own, with another folder and clipboard. So does a test copy of the app, with SIMPLECUT_CLIPBOARD.
    init(storage: Storage = .standard, clipboard: NSPasteboard = ProcessInfo.processInfo.environment["SIMPLECUT_CLIPBOARD"]
        .map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general) {
        self.storage = storage
        self.clipboard = clipboard
    }

    /// Pastes that are still importing.
    var pasting: Task<Void, Never>?
    var pastesWaiting = 0
    var playheadOfLastPaste = 0

    private var exporter: Exporter?
    private var buildTask: Task<Void, Never>?
    private var autosaveTask: Task<Void, Never>?
    private var lastWorkingBackup = Date.distantPast
    private var recoveryBlocked = false
    private var builtTotal = 0
    private var built: (project: Project, result: Built)?      // what the player is playing now
    private var isSeeking = false
    private var nextSeek: Int?
    private var started = false
    private var hasStartedPlaying = false
    private var savedProject: Project? = Project()     // nil when the project has never matched a file
    private var savedLibrary: [MediaItem] = []
    private(set) var libraryNumber = 0                      // goes up when another project brings its own library
    var showStill: (CGImage?) -> Void = { _ in }

    var projectName: String { fileURL?.deletingPathExtension().lastPathComponent ?? "Untitled" }
    /// The selected clip, when there is exactly one.
    var selectedClip: Clip? { selected.count == 1 ? project.clip(selection) : nil }

    /// ⌘-click: adds a clip to the selection or takes it off again.
    func toggleSelection(_ id: UUID) {
        if let i = selected.firstIndex(of: id) { selected.remove(at: i) } else { selected.append(id) }
    }
    func select(_ ids: [UUID]) { selected = ids.filter { project.clip($0) != nil } }
    func selectAll() { selected = project.trackIDs.flatMap { project.clips(on: $0) }.map(\.id) }

    // MARK: Starting up

    func start() {
        guard !started else { return }
        started = true
        player.actionAtItemEnd = .pause
        player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.playerMoved(to: time) }
        }
        loadRecents()
        var problems: [String] = []
        do { library = try storage.loadLibrary() ?? [] } catch { problems.append(error.localizedDescription) }
        for i in library.indices { library[i].refreshLocation() }
        savedLibrary = library
        // A project opened from Finder may already be loaded by now.
        if project.isEmpty && fileURL == nil {
            do {
                if let recovery = try storage.loadRecovery() {
                    project = recovery.project
                    for i in project.media.indices { project.media[i].refreshLocation() }
                    fileURL = recovery.filePath.map { URL(fileURLWithPath: $0) }
                    hasUnsavedChanges = recovery.hasUnsavedChanges
                    savedProject = hasUnsavedChanges ? nil : project
                }
            } catch {
                problems.append(error.localizedDescription)
                // If it could not even be moved aside, leave it alone.
                recoveryBlocked = FileManager.default.fileExists(atPath: storage.recoveryURL.path)
            }
        }
        ThumbnailStore.shared.isBusy = { [weak self] in self?.transport.isPlaying == true || self?.preview.isPlaying == true || self?.exportProgress != nil }
        if ThumbnailStore.shared.stoppedAfterCrash {
            problems.append("SimpleCut closed unexpectedly while making thumbnails, so they have been switched off. You can try them again with Timeline > Show Thumbnails.")
        }
        if recents.isEmpty, let fileURL, !project.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) { noteRecent(fileURL) }
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n\n") }
        rebuild()
        fitRequest += 1
        checkGraphics(force: false)
    }

    func checkGraphics(force: Bool) {
        let defaults = UserDefaults.standard
        let version = ProcessInfo.processInfo.operatingSystemVersionString + " / check 3" + (Chip.isNative ? " / arm64" : "")
        if !force, defaults.string(forKey: "graphicsCheckVersion") == version {
            let result = GraphicsCheck.Result(rawValue: Int32(defaults.integer(forKey: "graphicsCheckResult"))) ?? .failed
            useGraphics(result != .failed, readingOnProcessor: result == .readsOnProcessor)
            return
        }
        if force {
            // The answer about HEVC may have changed too; it is tried again when the Export window opens.
            defaults.removeObject(forKey: "hevcCheckVersion")
            hevc = nil
        }
        drawingMode = "Checking graphics…"
        Task {
            let result = await GraphicsCheck.runSeparately()
            defaults.set(version, forKey: "graphicsCheckVersion")
            defaults.set(Int(result.rawValue), forKey: "graphicsCheckResult")
            useGraphics(result != .failed, readingOnProcessor: result == .readsOnProcessor)
        }
    }

    func useGraphics(_ on: Bool, readingOnProcessor: Bool = false) {
        built = nil      // draw everything again
        Renderer.shared.setGPU(on, readingOnProcessor: readingOnProcessor)
        drawingMode = on ? AppModel.usualDrawing : "Drawing: processor"
        rebuild()
    }

    // MARK: Editing

    /// Every change to the project goes through here. Changes in quick succession with the same `key` undo together.
    func edit(key: String? = nil, _ change: (inout Project) throws -> Void) {
        var copy = project
        do { try change(&copy) } catch { errorMessage = error.localizedDescription; return }
        copy.tidy()
        copy.follow(from: project)
        guard copy != project else { seek(to: transport.playhead); return }
        showsStart = false
        if !keepsPreview { backToTimeline() }
        history.record(project, key: key)
        replaceProject(with: copy, delay: key == nil ? 0 : 0.25)
    }

    /// Anything on the timeline or in the library.
    var hasWork: Bool { !project.isEmpty || !library.isEmpty }

    private func noteChanges() { hasUnsavedChanges = project != savedProject || library != savedLibrary }

    /// The project as it is written to a file, with its library.
    var wholeProject: Project {
        var whole = project
        whole.library = library
        return whole
    }

    private func replaceProject(with new: Project, delay: Double = 0) {
        // The playhead stays at the same moment when the frame rate changes.
        if new.fps != project.fps { transport.playhead = Int((Double(transport.playhead) * Double(new.fps) / Double(project.fps)).rounded()) }
        // Markers change nothing that is seen or heard, so they can be set while playing without a hitch.
        if new.withoutMarkers == project.withoutMarkers {
            project = new
            noteChanges()
            scheduleAutosave()
            return
        }
        // Volume can be changed by ear while playing; anything else stops playback.
        let onlyLoudness = new.withoutLoudness == project.withoutLoudness
        if !onlyLoudness { pause() }
        project = new
        noteChanges()
        selected = selected.filter { project.clip($0) != nil }
        transport.playhead = min(transport.playhead, project.total)
        rebuild(after: delay, onlyLoudness: onlyLoudness)
        scheduleAutosave()
    }

    func undo() {
        guard let previous = history.undo(from: project) else { NSSound.beep(); return }
        replaceProject(with: previous)
    }

    func redo() {
        guard let next = history.redo(from: project) else { NSSound.beep(); return }
        replaceProject(with: next)
    }

    /// How a clip is drawn right now, once the player has it.
    func layer(for clip: Clip) -> Layer? {
        guard let old = built?.result.layers[clip.id] else { return nil }
        return Builder.layer(for: clip, clip.title.map { .title($0) } ?? old.source, in: project)
    }

    // MARK: Effects

    private var fadeFrames: Int { max(1, Int((fadeSeconds * Double(project.fps)).rounded())) }

    func canUse(_ effect: Effect) -> Bool {
        effect.titlePosition != nil || selected.contains {
            project.canApply(effect, to: $0) || (effect.isTransition && project.canApply(effect, to: $0, atStart: true))
        }
    }

    /// A click on a tile: titles go in at the playhead, fades go on the selected clip.
    func use(_ effect: Effect) {
        if effect.titlePosition != nil { addTitle(effect, at: transport.playhead) }
        // Transitions go at the end of the clip, or at its start if it is the last one.
        else if selected.count > 1 { applyToSelection(effect) }
        else if let selection { apply(effect, to: selection, atStart: !project.canApply(effect, to: selection)) }
    }

    func apply(_ effect: Effect, to id: UUID, atStart: Bool = false) {
        let frames = fadeFrames
        edit { $0.apply(effect, to: id, frames: frames, atStart: atStart) }
        selection = id
        if effect.isTransition, let clip = project.clip(id) {
            // Show the middle of the change.
            let shared = project.shared(id)
            movePlayhead(to: atStart ? clip.start + shared.before / 2 : clip.end - shared.after / 2)
        }
    }

    /// ⌘D: at the selected clips if that is possible, otherwise at the join nearest the playhead.
    func addDissolve() {
        if canUse(.dissolve) { use(.dissolve); return }
        let playhead = transport.playhead
        let incoming = project.clips(on: .main).dropFirst().min { abs($0.start - playhead) < abs($1.start - playhead) }
        guard let incoming else {
            errorMessage = "A dissolve needs two clips next to each other on the main track."
            return
        }
        apply(.dissolve, to: incoming.id, atStart: true)
    }

    /// Uses an effect on every selected clip it suits, as one step to undo.
    func applyToSelection(_ effect: Effect) {
        let frames = fadeFrames
        var targets = selected.filter { project.canApply(effect, to: $0) }
        if effect.isTransition {
            // With neighbours selected, the joins between them are what is meant.
            let between = targets.filter { id in project.clipAfter(id).map(selected.contains) ?? false }
            if !between.isEmpty { targets = between }
        }
        guard !targets.isEmpty else { NSSound.beep(); return }
        edit { project in targets.forEach { project.apply(effect, to: $0, frames: frames) } }
    }

    private var fillable: [Clip] { selected.compactMap { project.clip($0) }.filter { $0.kind == .video || $0.kind == .picture } }
    var canFill: Bool { !fillable.isEmpty }
    var isFilling: Bool { canFill && fillable.allSatisfy(\.fills) }

    /// Makes the selected clips cover the whole frame, or fit inside it again.
    func toggleFill() {
        let ids = fillable.map(\.id), on = !isFilling
        edit { project in ids.forEach { project.update($0) { $0.fills = on } } }
    }

    // MARK: Adjusting

    static let speeds = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4]
    static func speedLabel(_ speed: Double) -> String {
        let number = speed == speed.rounded() ? String(Int(speed)) : String(format: "%g", speed)
        return speed == 1 ? "Normal" : number + "×" + (speed < 1 ? " slower" : " faster")
    }

    /// Selected clips that have anything to adjust.
    var adjustable: [Clip] {
        selected.compactMap { project.clip($0) }.filter { [.video, .picture, .audio].contains($0.kind) }
    }

    func adjust(key: String? = nil, _ change: @escaping (inout Clip) -> Void) {
        let ids = adjustable.map(\.id)
        edit(key: key.map { "\($0) \(ids)" }) { project in ids.forEach { project.update($0, change) } }
    }

    func setSpeed(_ speed: Double) {
        let ids = adjustable.map(\.id)
        edit { project in
            // Later clips first, so earlier ones have room to grow only where there really is room.
            for id in ids.sorted(by: { (project.clip($0)?.start ?? 0) > (project.clip($1)?.start ?? 0) }) { try project.setSpeed(id, to: speed) }
        }
    }

    func turnSelection() {
        let ids = adjustable.filter { $0.kind != .audio }.map(\.id)
        edit { project in ids.forEach { project.turn($0) } }
    }

    func setScreenColour(_ colour: GreenScreen) {
        adjust { clip in
            guard let old = clip.greenScreen else { return }
            clip.greenScreen = GreenScreen(red: colour.red, green: colour.green, blue: colour.blue, strength: old.strength, softness: old.softness)
        }
    }

    func screenColourFromCorner() {
        guard let clip = adjustable.last else { return }
        Task {
            guard let image = await sourceImage(clip), let colour = image.averageColour(CGRect(x: 0.02, y: 0.02, width: 0.06, height: 0.06)) else {
                errorMessage = "The colour could not be read from this clip."
                return
            }
            setScreenColour(GreenScreen(red: colour.0, green: colour.1, blue: colour.2))
        }
    }

    /// The clip's own picture at the playhead, turned but not cropped.
    func sourceImage(_ clip: Clip) async -> CGImage? {
        guard let item = project.mediaItem(clip.mediaID) else { return nil }
        if clip.kind == .picture { return Renderer.shared.picture(item.url, maxPixels: 1400)?.bitmap.turned(clip.turns) }
        guard let info = try? await SourceCache.shared.info(item.url) else { return nil }
        let inside = min(max(0, transport.playhead - clip.start), clip.length - 1)
        let seconds = clip.sourceStart + Double(inside) / Double(project.fps) * clip.speed
        let generator = AVAssetImageGenerator(asset: info.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1400, height: 1400)
        return try? await generator.image(at: info.start + CMTime(seconds: seconds, preferredTimescale: 90_000)).image.turned(clip.turns)
    }

    // MARK: Voice-over

    func toggleRecording() { recorder.isRecording ? finishRecording() : startRecording() }

    private func startRecording() {
        backToTimeline()
        guard exportProgress == nil else { return }
        pause()
        Task {
            guard await VoiceRecorder.allowed() else {
                errorMessage = "SimpleCut may not use the microphone. Allow it in System Settings > Privacy & Security > Microphone, then try again."
                return
            }
            do {
                try recorder.start(at: transport.playhead)
                // Silent, so the speakers are not recorded as well.
                player.isMuted = true
                if transport.playhead < builtTotal { play() }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func finishRecording() {
        let frame = recorder.startFrame, lead = recorder.lead ?? 0
        guard let url = recorder.stop() else { return }
        player.isMuted = false
        pause()
        Task { await placeRecording(url, at: frame, lead: lead) }
    }

    /// Adds a finished recording to the library and to the first audio track with room at exactly that place.
    func placeRecording(_ url: URL, at frame: Int, lead: Double) async {
        guard let item = await importFiles([url]).first else { return }
        edit { project in
            project.remember(item)
            var clip = project.newClip(for: item)
            clip.sourceStart = min(lead, max(0, item.duration - 0.1))
            clip.length = project.available(for: clip) ?? clip.length
            let tracks = project.audio.indices.map { TrackID.audio($0) }
            let free = tracks.first { project.freeStart(near: frame, length: clip.length, on: $0) == frame }
            guard let free else {
                throw SimpleCutError("The recording is in the library, but no audio track has room for it at this point.")
            }
            project.insertFree(clip, near: frame, on: free)
            selected = [clip.id]
        }
    }

    func removeEffectsFromSelection() {
        let ids = selected
        edit { project in ids.forEach { project.removeEffects($0) } }
    }

    func applyToAllPictures() {
        let frames = Int((pictureSeconds * Double(project.fps)).rounded())
        let movements: [Movement]
        switch pictureMovement {
        case "mixed": movements = [.zoomIn, .left, .zoomOut, .right]
        case "none": movements = []
        default: movements = Movement(rawValue: pictureMovement).map { [$0] } ?? []
        }
        edit { $0.setAllPictures(frames: frames, movements: movements) }
    }

    func addTitle(_ effect: Effect, at frame: Int) {
        guard let position = effect.titlePosition else { return }
        let clip = project.newTitle(position)
        edit { $0.insertFree(clip, near: frame, on: .titles) }
        selection = clip.id
        // Show the finished title, not the first, still invisible frame of its fade.
        if let placed = project.clip(clip.id) { movePlayhead(to: placed.start + clip.fadeIn) }
    }

    func cutAtPlayhead() {
        let frame = transport.playhead
        func covers(_ clip: Clip) -> Bool { clip.start < frame && clip.end > frame }
        // The selected clips under the playhead, or else the main clip there.
        var targets = selected.compactMap { project.clip($0) }.filter(covers)
        if targets.isEmpty { targets = project.clips(on: .main).filter(covers) }
        guard !targets.isEmpty else { NSSound.beep(); return }
        guard !targets.contains(where: { project.isInTransition($0, at: frame) }) else {
            errorMessage = "The playhead is inside a transition, which cannot be cut. Move the playhead, or remove the transition first."
            return
        }
        var right: [UUID] = []
        edit { project in right = targets.compactMap { project.cut($0.id, at: frame) } }
        selected = right
    }

    func deleteSelection() {
        guard !selected.isEmpty else { NSSound.beep(); return }
        let ids = selected
        edit { project in ids.forEach { project.remove($0) } }
    }

    func splitAudio() {
        guard let selection else { return }
        edit { try $0.splitAudio(selection) }
    }

    func addBlank() {
        let playhead = transport.playhead
        let clip = Clip(kind: .blank, name: "Black", length: 2 * project.fps)
        edit { $0.insertMain(clip, at: $0.mainIndex(near: playhead)) }
        selection = clip.id
    }

    func setLength(_ id: UUID, seconds: Double) {
        guard seconds.isFinite, seconds > 0, let clip = project.clip(id) else { return }
        let frames = max(1, Int((min(seconds, 36_000) * Double(project.fps)).rounded()))
        edit { $0.trim(id, edge: .right, by: frames - clip.length) }
    }

    func clearTimeline() {
        guard !project.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Clear the whole timeline?"
        alert.informativeText = "All clips are removed from the timeline. Your library and original files are not touched."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Clear Timeline").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        try? storage.backUpWorkingCopy(project, name: projectName)
        edit { $0.removeAllClips() }
        transport.playhead = 0
    }

    // MARK: Library

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .audio, .image]
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }
        showsStart = false
        Task { await importFiles(panel.urls) }
    }

    /// Returns the items for all files that could be used, including those already in the library.
    @discardableResult
    func importFiles(_ urls: [URL]) async -> [MediaItem] {
        isImporting = true
        defer { isImporting = false }
        var items: [MediaItem] = []
        var problems: [String] = []
        let number = libraryNumber
        for url in urls where url.isFileURL {
            // A GIF from an earlier version may be here as a still picture; importing it again brings in the moving one.
            if let known = library.first(where: { $0.path == url.path }), known.kind != .picture || AnimatedGIF.source(url) == nil { items.append(known); continue }
            do {
                let item = try await Importer.item(for: url, converted: storage.folder.appendingPathComponent(AnimatedGIF.folderName))
                guard number == libraryNumber else { return [] }      // another project was opened meanwhile
                // The same GIF always leads to the same video.
                if let known = library.first(where: { $0.path == item.path }) { items.append(known); continue }
                library.append(item)
                items.append(item)
            } catch { problems.append(error.localizedDescription) }
        }
        saveLibrary()
        // New files must not arrive out of sight.
        if !items.allSatisfy(libraryFilter.shows) { libraryFilter = .all }
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        return items
    }

    func removeFromLibrary(_ ids: Set<UUID>) {
        library.removeAll { ids.contains($0.id) }
        librarySelection.subtract(ids)
        if let shown = infoItem, ids.contains(shown.id) { infoItem = usedItem }
        if let shown = preview.item, ids.contains(shown.id) { backToTimeline() }
        saveLibrary()
    }

    /// Points a missing item at its new location, in the library and in the project.
    func locate(_ item: MediaItem) {
        let panel = NSOpenPanel()
        panel.message = "Find “\(item.name)”"
        panel.allowedContentTypes = [.movie, .audio, .image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                // A clip that has always been a still picture stays one.
                var found = try await Importer.item(for: url, asPicture: item.kind == .picture)
                guard found.kind == item.kind, found.duration >= item.duration - 0.1 else {
                    throw SimpleCutError("“\(found.name)” is a different type or shorter than the original.")
                }
                found.id = item.id
                if let i = library.firstIndex(where: { $0.id == item.id }) { library[i] = found; saveLibrary() }
                history.updateMedia(found)
                if infoItem?.id == found.id { infoItem = found; watch(found) }
                if project.mediaItem(item.id) != nil { edit { $0.remember(found) } }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func saveLibrary() {
        do { try storage.saveLibrary(library) } catch {
            errorMessage = "The library could not be saved.\n\(error.localizedDescription)"
        }
        noteChanges()
        scheduleAutosave()
    }

    /// `track` nil means the natural place: the main track for pictures and video, the first audio track for sound.
    func addToTimeline(_ items: [MediaItem], track: TrackID? = nil, at frame: Int? = nil) {
        guard !items.isEmpty else { return }
        var last: UUID?
        edit { project in
            let seconds = frame.map { Double($0) / Double(project.fps) }
            project.decideRate(from: items)
            let before = project, frame = seconds.map { Int(($0 * Double(project.fps)).rounded()) }
            var index = frame.map { project.mainIndex(near: $0) } ?? project.main.count
            var position = frame
            for item in items {
                // A project saved with its files keeps using its own copies.
                if project.mediaItem(item.id)?.isMissing != false { project.remember(item) }
                let clip = project.newClip(for: item, marks: preview.marks[item.path])
                last = clip.id
                if item.kind == .audio {
                    let target: TrackID = track?.isAudio == true ? track! : .audio(0)
                    let end = project.clips(on: target).last?.end ?? 0
                    project.insertFree(clip, near: position ?? end, on: target)
                    if position != nil { position! += clip.length }
                } else if track == .extra {
                    project.insertFree(clip, near: position ?? 0, on: .extra)
                    if position != nil { position! += clip.length }
                } else {
                    project.insertMain(clip, at: index)
                    index += 1
                }
            }
            project.tidy()
            project.follow(from: before)
        }
        selection = last
    }

    // MARK: Playback

    private func rebuild(after delay: Double = 0, onlyLoudness: Bool = false) {
        buildTask?.cancel()
        let project = project
        // Moving a title, or changing a colour or volume, needs no new player item, only new drawing instructions.
        if let built, let item = player.currentItem, project.total > 0, built.project.withoutLooks == project.withoutLooks {
            let changed = Builder.redraw(built.result, for: project)
            self.built = (project, changed)
            scrubSound.use(changed)
            item.audioMix = changed.audioMix
            if !onlyLoudness { item.videoComposition = changed.videoComposition }
            return
        }
        guard project.total > 0 else {
            builtTotal = 0
            built = nil
            scrubSound.use(nil)
            player.replaceCurrentItem(with: nil)
            showStill(nil)
            return
        }
        buildTask = Task {
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
                let made = try await Builder.build(project, size: project.shape.previewSize, highQuality: false)
                guard !Task.isCancelled else { return }
                let still = await Builder.still(made, frame: transport.playhead)
                guard !Task.isCancelled else { return }
                showStill(still)
                let item = AVPlayerItem(asset: made.composition)
                item.videoComposition = made.videoComposition
                item.audioMix = made.audioMix
                item.audioTimePitchAlgorithm = .timeDomain      // voices keep their pitch at other speeds
                isSeeking = false
                nextSeek = nil
                player.pause()
                player.replaceCurrentItem(with: item)
                builtTotal = made.total
                built = (project, made)
                scrubSound.use(made)
                objectWillChange.send()      // the viewer can now show boxes for new clips
                if transport.isPlaying { play() } else { seek(to: transport.playhead) }
            } catch {
                if !Task.isCancelled { errorMessage = "The preview could not be prepared.\n\(error.localizedDescription)" }
            }
        }
    }

    private func playerMoved(to time: CMTime) {
        guard transport.isPlaying, hasStartedPlaying else { return }
        let frame = Int((time.seconds * Double(project.fps) + 0.01).rounded(.down))
        transport.playhead = min(max(0, frame), project.total)
        recorder.pictureMoved(time.seconds - Double(recorder.startFrame) / Double(project.fps))
        if hasStartedPlaying && player.rate == 0 && player.timeControlStatus == .paused {
            transport.isPlaying = false
            if frame >= builtTotal - 1 { transport.playhead = project.total }
        }
    }

    func togglePlay() { transport.isPlaying ? pause() : play() }

    func play() {
        backToTimeline()
        guard builtTotal > 0, let item = player.currentItem else { return }
        if transport.playhead >= builtTotal { transport.playhead = 0 }
        nextSeek = nil
        let time = CMTime(value: CMTimeValue(transport.playhead), timescale: CMTimeScale(project.fps))
        transport.isPlaying = true
        hasStartedPlaying = false     // the player still reports “paused” while it seeks
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.transport.isPlaying, self.player.currentItem === item else { return }
                self.player.play()
                self.hasStartedPlaying = true
            }
        }
    }

    func pause() {
        if recorder.isRecording { finishRecording(); return }
        guard transport.isPlaying else { return }
        transport.isPlaying = false
        player.pause()
        seek(to: transport.playhead)
    }

    /// Moves the playhead as when dragging or stepping it, with a short piece of sound from the new place.
    func scrub(to frame: Int) {
        let before = transport.playhead
        movePlayhead(to: frame)
        guard scrubsSound, transport.playhead != before, transport.playhead < builtTotal else { return }
        scrubSound.play(at: Double(transport.playhead) / Double(project.fps))
    }

    func movePlayhead(to frame: Int) {
        if !keepsPreview { backToTimeline() }
        if recorder.isRecording { finishRecording() }
        if transport.isPlaying { transport.isPlaying = false; player.pause() }
        transport.playhead = min(max(0, frame), project.total)
        seek(to: transport.playhead)
    }

    /// Shows a frame in the viewer. While one seek is running, only the newest request is kept.
    func seek(to frame: Int) {
        guard let item = player.currentItem, builtTotal > 0 else { return }
        let shown = min(max(0, frame), builtTotal - 1)
        if isSeeking { nextSeek = shown; return }
        isSeeking = true
        // Aim at the middle of the frame so rounding can never show its neighbour.
        let time = CMTime(value: CMTimeValue(shown * 2 + 1), timescale: CMTimeScale(project.fps * 2))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.isSeeking = false
                if let next = self.nextSeek { self.nextSeek = nil; self.seek(to: next) }
            }
        }
    }

    // MARK: Projects

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled { autosaveNow() }
        }
    }

    func autosaveNow() {
        guard started, !recoveryBlocked else { return }
        do {
            try storage.saveRecovery(Recovery(project: project, filePath: fileURL?.path, hasUnsavedChanges: hasUnsavedChanges))
            if hasUnsavedChanges, hasWork, Date().timeIntervalSince(lastWorkingBackup) > 300 {
                try storage.backUpWorkingCopy(wholeProject, name: projectName)
                lastWorkingBackup = Date()
            }
        } catch { errorMessage = "Autosave failed.\n\(error.localizedDescription)" }
    }

    /// Asks about unsaved work. Returns false if the user cancels or saving fails.
    private func mayReplaceProject() -> Bool {
        guard hasUnsavedChanges, hasWork else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(projectName)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    /// Every project has its own library, so opening one replaces both.
    private func show(_ new: Project, url: URL?, unsaved: Bool) {
        var new = new
        pause()
        backToTimeline()
        preview.forgetMarks()
        librarySelection = []
        libraryAnchor = nil
        libraryFilter = .all
        infoItem = nil
        library = new.takeLibrary()
        libraryNumber += 1
        savedLibrary = library
        project = new
        fileURL = url
        hasUnsavedChanges = unsaved
        savedProject = unsaved ? nil : new
        showsStart = false
        history = History()
        selection = nil
        transport.playhead = 0
        lastWorkingBackup = .distantPast
        rebuild()
        fitRequest += 1
        do { try storage.saveLibrary(library) } catch { errorMessage = "The library could not be saved.\n\(error.localizedDescription)" }
        autosaveNow()
    }

    /// Leaves an empty project, without asking, and shows the start screen.
    func closeProject() {
        show(Project(), url: nil, unsaved: false)
        showsStart = true
    }

    func newProject() {
        guard mayReplaceProject() else { return }
        show(Project(), url: nil, unsaved: false)
    }

    func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.simpleCutProject]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// Loads completely before touching the current project, so a bad file changes nothing.
    func open(_ url: URL) {
        start()
        do {
            let loaded = try storage.loadProject(url)
            guard mayReplaceProject() else { return }
            let backup = storage.isBackup(url)
            show(loaded, url: backup ? nil : url, unsaved: backup)
            if !backup { noteRecent(url) }
            let missing = loaded.media.filter(\.isMissing).map(\.name)
            if !missing.isEmpty {
                errorMessage = "These files could not be found:\n\(missing.joined(separator: "\n"))\n\nTheir clips are kept. Right-click them in the library and choose Find File."
            }
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func save() -> Bool {
        guard let fileURL else { return saveAs() }
        return write(to: fileURL)
    }

    @discardableResult
    func saveAs() -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.simpleCutProject]
        panel.nameFieldStringValue = projectName
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return write(to: url)
    }

    private func write(to url: URL) -> Bool {
        do {
            try storage.saveProject(wholeProject, to: url)
            fileURL = url
            hasUnsavedChanges = false
            savedProject = project
            savedLibrary = library
            autosaveNow()
            noteRecent(url)
            return true
        } catch {
            errorMessage = "The project was not saved.\n\(error.localizedDescription)"
            return false
        }
    }

    /// Carries on in the folder that was just made.
    func openCollected(_ file: URL) {
        do {
            show(try storage.loadProject(file), url: file, unsaved: false)
            noteRecent(file)
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch { errorMessage = error.localizedDescription }
    }

    func showBackups() {
        try? storage.prepare()
        NSWorkspace.shared.open(storage.backupsURL)
    }

    // MARK: Export

    func export(_ quality: ExportQuality) {
        let panel = NSSavePanel()
        let kind = exportKind, codec = codec, frame = transport.playhead
        panel.allowedContentTypes = [kind == .video ? .mpeg4Movie : (kind == .sound ? .mpeg4Audio : .png)]
        panel.nameFieldStringValue = projectName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pause()
        let job = Exporter()
        let project = project
        exporter = job
        exportedURL = nil
        estimateTask?.cancel()
        exportProgress = 0
        Task {
            do {
                if kind == .frame {
                    try await Exporter.exportFrame(project, frame: frame, quality: quality, to: url)
                } else {
                    try await job.export(project, quality: quality, codec: codec, soundOnly: kind == .sound, to: url) { value in
                        Task { @MainActor in
                            if self.exportProgress != nil { self.exportProgress = value }
                        }
                    }
                }
                exportedURL = url
            } catch is CancellationError {
            } catch {
                showsExport = false
                let advice = kind == .video && codec == .hevc ? "\n\nTry again with the H.264 format." : ""
                errorMessage = "The export failed.\n\(error.localizedDescription)" + advice
            }
            exportProgress = nil
            exporter = nil
        }
    }

    func cancelExport() { exporter?.cancel() }
}
