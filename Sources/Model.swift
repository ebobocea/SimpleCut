import Foundation
import CoreGraphics

// MARK: - Media

enum MediaKind: String, Codable { case video, audio, picture }

struct MediaItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var path: String
    var bookmark: Data?
    var kind: MediaKind
    var duration: Double = 0      // seconds; 0 for pictures
    var fps: Double = 0
    var hasAudio = false
    var relative: String?         // only in saved projects: the place of the file beside the project
    var fromGIF: Bool?            // a video that SimpleCut made from a moving GIF

    var url: URL { URL(fileURLWithPath: path) }
    /// GIFs converted by 1.6 and 1.7 can be told by their name.
    var isMovingGIF: Bool { kind == .video && (fromGIF == true || name.lowercased().hasSuffix(".gif")) }
    var isMissing: Bool { !FileManager.default.fileExists(atPath: path) }

    /// If the file was moved or renamed, the bookmark usually still finds it.
    mutating func refreshLocation() {
        guard isMissing, let bookmark else { return }
        var stale = false
        if let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                relativeTo: nil, bookmarkDataIsStale: &stale),
           FileManager.default.fileExists(atPath: found.path) {
            path = found.path
        }
    }
}

// MARK: - Clips

enum ClipKind: String, Codable { case video, picture, blank, audio, title }

/// A point in the frame, as shares of its width and height from the top left.
struct Place: Codable, Hashable { var x: Double; var y: Double }

struct Title: Codable, Hashable {
    enum Position: String, Codable, CaseIterable { case top, centre, bottom }
    enum Colour: String, Codable, CaseIterable { case white, yellow, black }
    enum Face: String, Codable, CaseIterable { case system, georgia, helvetica, avenir }
    /// How the words arrive.
    enum Motion: String, Codable, CaseIterable { case still, words, grow, rise }
    var text = "Title"
    var position = Position.centre
    var colour = Colour.white
    var face = Face.system
    var size = 0.1                // letter height as a share of the frame height
    var motion: Motion?           // nil and still are the same
    var place: Place?             // the middle of the title when it has been dragged; replaces `position`
}
enum ClipLayout: String, Codable { case full, pictureInPicture }
enum Corner: String, Codable, CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }
}

/// How one main-track clip changes into the next. Stored on the second clip; the two clips overlap while it runs.
struct Transition: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case dissolve, fromLeft, fromRight, fromTop, fromBottom
        case bounceTop, bounceLeft, bounceRight, circle, wipeLeft, wipeRight, zoom      // since format 8

        var isRecent: Bool { ![.dissolve, .fromLeft, .fromRight, .fromTop, .fromBottom].contains(self) }
    }
    var kind: Kind
    var frames: Int
    var after: UUID               // the first clip; if the order changes, the transition no longer applies
}

enum Edge: String, Codable, CaseIterable {
    case left, right, top, bottom
    var opposite: Edge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}

/// A clip arriving from, or leaving towards, one side of the frame.
struct Slide: Codable, Equatable { var edge: Edge; var frames: Int }

/// Slow movement of a still picture. Directions say which way the picture travels on screen.
enum Movement: String, Codable, CaseIterable { case zoomIn, zoomOut, left, right, up, down }

/// The shape of the finished video.
enum FrameShape: String, Codable, CaseIterable {
    case landscape, portrait, square
    var label: String {
        switch self {
        case .landscape: return "Landscape 16:9"
        case .portrait: return "Portrait 9:16"
        case .square: return "Square 1:1"
        }
    }
    /// Pixels, given the length of the shorter side.
    func size(_ short: Double) -> CGSize {
        switch self {
        case .landscape: return CGSize(width: short * 16 / 9, height: short)
        case .portrait: return CGSize(width: short, height: short * 16 / 9)
        case .square: return CGSize(width: short, height: short)
        }
    }
    var previewSize: CGSize { size(self == .square ? 900 : 720) }
}

/// The part of the picture to keep, as shares of its width and height, measured from the top left.
struct Crop: Codable, Equatable {
    var x = 0.0, y = 0.0, width = 1.0, height = 1.0
    var isWhole: Bool { width > 0.999 && height > 0.999 }
}

/// All positions and lengths are whole project frames, so cuts are always frame-accurate.
struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: ClipKind
    var mediaID: UUID?
    var name: String
    var start = 0                 // ignored on the main track, where clips follow one another
    var length: Int
    var sourceStart = 0.0         // seconds into the source file
    var audioDetached = false
    var layout = ClipLayout.full
    var corner = Corner.topRight
    var pipSize = 0.35            // share of the frame
    var pipPlace: Place?          // the middle of the corner picture when it has been dragged; replaces `corner`
    var title: Title?
    // Fade lengths in frames.
    var fadeIn = 0
    var fadeOut = 0
    var soundFadeIn = 0
    var soundFadeOut = 0
    var transition: Transition?
    var slideIn: Slide?
    var slideOut: Slide?
    var movement: Movement?
    var crop: Crop?
    var fills = false             // covers the whole frame, losing the edges, instead of fitting inside it
    var volume = 1.0              // 0 to 2
    var volumePoints: [VolumePoint] = []      // in time order
    var speed = 1.0               // 2 is twice as fast
    var lowers = false            // gets quieter while someone speaks
    var turns = 0                 // quarter turns clockwise, applied before the crop
    var adjustment: Adjustment?
    var greenScreen: GreenScreen?
    var blursBehind = false       // fills black bars with a blurred copy
    var follows: Bool?            // moves with the main video; nil lets SimpleCut decide

    var end: Int { start + length }

    /// Two fades that would overlap in a short clip are shortened to meet instead.
    static func fitted(_ fadeIn: Int, _ fadeOut: Int, length: Int) -> (in: Int, out: Int) {
        guard fadeIn + fadeOut > length else { return (fadeIn, fadeOut) }
        let first = fadeIn * length / (fadeIn + fadeOut)
        return (first, length - first)
    }

    init(kind: ClipKind, mediaID: UUID? = nil, name: String, start: Int = 0, length: Int, sourceStart: Double = 0) {
        self.kind = kind; self.mediaID = mediaID; self.name = name
        self.start = start; self.length = length; self.sourceStart = sourceStart
    }

    // Missing fields get defaults, so later versions can still open older projects.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(ClipKind.self, forKey: .kind)
        mediaID = try c.decodeIfPresent(UUID.self, forKey: .mediaID)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Clip"
        start = max(0, try c.decodeIfPresent(Int.self, forKey: .start) ?? 0)
        length = max(1, try c.decode(Int.self, forKey: .length))
        sourceStart = max(0, try c.decodeIfPresent(Double.self, forKey: .sourceStart) ?? 0)
        audioDetached = try c.decodeIfPresent(Bool.self, forKey: .audioDetached) ?? false
        layout = try c.decodeIfPresent(ClipLayout.self, forKey: .layout) ?? .full
        corner = try c.decodeIfPresent(Corner.self, forKey: .corner) ?? .topRight
        pipSize = try c.decodeIfPresent(Double.self, forKey: .pipSize) ?? 0.35
        pipPlace = try c.decodeIfPresent(Place.self, forKey: .pipPlace)
        title = try c.decodeIfPresent(Title.self, forKey: .title)
        fadeIn = max(0, try c.decodeIfPresent(Int.self, forKey: .fadeIn) ?? 0)
        fadeOut = max(0, try c.decodeIfPresent(Int.self, forKey: .fadeOut) ?? 0)
        soundFadeIn = max(0, try c.decodeIfPresent(Int.self, forKey: .soundFadeIn) ?? 0)
        soundFadeOut = max(0, try c.decodeIfPresent(Int.self, forKey: .soundFadeOut) ?? 0)
        transition = try c.decodeIfPresent(Transition.self, forKey: .transition)
        slideIn = try c.decodeIfPresent(Slide.self, forKey: .slideIn)
        slideOut = try c.decodeIfPresent(Slide.self, forKey: .slideOut)
        movement = try c.decodeIfPresent(Movement.self, forKey: .movement)
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop)
        fills = try c.decodeIfPresent(Bool.self, forKey: .fills) ?? false
        volume = min(2, max(0, try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1))
        volumePoints = (try c.decodeIfPresent([VolumePoint].self, forKey: .volumePoints) ?? []).sorted { $0.time < $1.time }
        speed = min(8, max(0.1, try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1))
        lowers = try c.decodeIfPresent(Bool.self, forKey: .lowers) ?? false
        turns = try c.decodeIfPresent(Int.self, forKey: .turns) ?? 0
        adjustment = try c.decodeIfPresent(Adjustment.self, forKey: .adjustment)
        greenScreen = try c.decodeIfPresent(GreenScreen.self, forKey: .greenScreen)
        blursBehind = try c.decodeIfPresent(Bool.self, forKey: .blursBehind) ?? false
        follows = try c.decodeIfPresent(Bool.self, forKey: .follows)
    }
}

enum TrackID: Hashable {
    case main, extra, titles, audio(Int)
    var isAudio: Bool { if case .audio = self { return true } else { return false } }
    /// Clips can move between tracks of the same sort only.
    func accepts(clipsFrom other: TrackID) -> Bool {
        isAudio == other.isAudio && (self == .titles) == (other == .titles)
    }
}

enum TrimEdge { case left, right }

// MARK: - Project

struct Project: Codable, Equatable {
    static let currentFormat = 8      // 5 speed and colour; 6 places and volume points; 7 markers, blurred bars, moving titles; 8 more transitions
    static let audioTrackCount = 3
    static let frameRates = [24, 25, 30, 50, 60]

    var format = Project.currentFormat
    var fps = 25
    /// Who chose the frame rate. Until someone has, the first real video will.
    var rateSource = RateSource.undecided
    enum RateSource: String, Codable { case undecided, video, hand }
    var shape = FrameShape.landscape
    var main: [Clip] = []
    var extra: [Clip] = []
    var titles: [Clip] = []
    var audio: [[Clip]] = Array(repeating: [], count: Project.audioTrackCount)
    var media: [MediaItem] = []
    var markers: [Int] = []       // frames on the timeline, in order
    /// The files in the library, used or not. Only in saved projects: while editing, `AppModel` keeps them, so that undo leaves them alone.
    var library: [MediaItem]?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(Int.self, forKey: .format)
        guard format <= Project.currentFormat else {
            throw SimpleCutError("This project was made with a newer version of SimpleCut.")
        }
        fps = try c.decode(Int.self, forKey: .fps)
        guard (1...240).contains(fps) else { throw SimpleCutError("The project has an invalid frame rate.") }
        shape = try c.decodeIfPresent(FrameShape.self, forKey: .shape) ?? .landscape
        main = try c.decode([Clip].self, forKey: .main)
        extra = try c.decode([Clip].self, forKey: .extra)
        titles = try c.decodeIfPresent([Clip].self, forKey: .titles) ?? []
        audio = try c.decode([[Clip]].self, forKey: .audio)
        format = Project.currentFormat      // saved in today’s format from now on
        while audio.count < Project.audioTrackCount { audio.append([]) }
        media = try c.decode([MediaItem].self, forKey: .media)
        library = try c.decodeIfPresent([MediaItem].self, forKey: .library)
        // Projects from before 1.8 do not say, so whatever they have is kept.
        rateSource = try c.decodeIfPresent(RateSource.self, forKey: .rateSource) ?? (isEmpty ? .undecided : .video)
        markers = (try c.decodeIfPresent([Int].self, forKey: .markers) ?? []).filter { $0 >= 0 }.sorted()
    }

    /// Takes the library out of a project that was just opened. Projects from before 1.5 have only the files they use.
    /// A missing file is always listed, because that is where it can be found again.
    mutating func takeLibrary() -> [MediaItem] {
        defer { library = nil }
        guard let library else {
            return media.enumerated().filter { i, item in !media[..<i].contains { $0.path == item.path } }.map(\.element)
        }
        return library + media.filter { item in item.isMissing && !library.contains { $0.id == item.id || $0.path == item.path } }
    }

    /// The oldest format that can hold this project, so that earlier versions of SimpleCut can open it whenever possible.
    var neededFormat: Int { main.contains { $0.transition?.kind.isRecent == true } ? 8 : 7 }

    var isEmpty: Bool { main.isEmpty && extra.isEmpty && titles.isEmpty && audio.allSatisfy(\.isEmpty) }
    var trackIDs: [TrackID] { [.titles, .extra, .main] + audio.indices.map { .audio($0) } }
    var mainLength: Int { clips(on: .main).last?.end ?? 0 }

    /// Frames each main clip shares with the one before it. Always leaves every clip a later start than the last,
    /// and never lets three clips meet.
    var overlaps: [Int] {
        var result: [Int] = []
        for (i, clip) in main.enumerated() {
            guard i > 0, let transition = clip.transition, transition.after == main[i - 1].id else { result.append(0); continue }
            result.append(max(0, min(transition.frames, clip.length, main[i - 1].length - result[i - 1] - 1)))
        }
        return result
    }

    /// Frames a main clip shares with the clips on either side.
    func shared(_ id: UUID) -> (before: Int, after: Int) {
        guard let i = main.firstIndex(where: { $0.id == id }) else { return (0, 0) }
        let overlaps = overlaps
        return (overlaps[i], i + 1 < overlaps.count ? overlaps[i + 1] : 0)
    }

    /// Where clips can be inserted on the main track: the start, every join, and the end.
    var joins: [Int] { main.isEmpty ? [0] : clips(on: .main).map(\.start) + [mainLength] }
    var total: Int {
        max(mainLength, (extra + titles).map(\.end).max() ?? 0, audio.flatMap { $0 }.map(\.end).max() ?? 0)
    }

    func mediaItem(_ id: UUID?) -> MediaItem? { media.first { $0.id == id } }

    /// Clips with their real start positions filled in, in time order.
    func clips(on track: TrackID) -> [Clip] {
        switch track {
        case .main:
            var position = 0
            return zip(main, overlaps).map { clip, overlap in
                var placed = clip
                placed.start = position - overlap
                position = placed.end
                return placed
            }
        case .extra: return extra
        case .titles: return titles
        case .audio(let i): return audio.indices.contains(i) ? audio[i] : []
        }
    }

    mutating func replaceClips(_ clips: [Clip], on track: TrackID) { setClips(clips, on: track) }

    private mutating func setClips(_ clips: [Clip], on track: TrackID) {
        switch track {
        case .main:
            // Main positions are always worked out from the order, so never store them.
            main = clips.map { clip in
                var plain = clip
                plain.start = 0
                return plain
            }
        case .titles: titles = clips.sorted { $0.start < $1.start }
        case .extra: extra = clips.sorted { $0.start < $1.start }
        case .audio(let i): audio[i] = clips.sorted { $0.start < $1.start }
        }
    }

    func track(of id: UUID?) -> TrackID? {
        guard let id else { return nil }
        return trackIDs.first { clips(on: $0).contains { $0.id == id } }
    }

    func clip(_ id: UUID?) -> Clip? {
        guard let track = track(of: id) else { return nil }
        return clips(on: track).first { $0.id == id }
    }

    mutating func update(_ id: UUID, _ change: (inout Clip) -> Void) {
        guard let track = track(of: id) else { return }
        var list = clips(on: track)
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[i])
        setClips(list, on: track)
    }

    mutating func remove(_ id: UUID) {
        guard let track = track(of: id) else { return }
        setClips(clips(on: track).filter { $0.id != id }, on: track)
        dropUnusedMedia()
    }

    mutating func removeAllClips() {
        main = []; extra = []; titles = []; audio = audio.map { _ in [] }; media = []; markers = []
    }

    mutating func dropUnusedMedia() {
        let used = Set((main + extra + audio.flatMap { $0 }).compactMap(\.mediaID))
        media.removeAll { !used.contains($0.id) }
    }

    // MARK: Adding and moving

    mutating func remember(_ item: MediaItem) {
        if let i = media.firstIndex(where: { $0.id == item.id }) { media[i] = item } else { media.append(item) }
    }

    /// Whole frames available in a file from `sourceStart` onwards; nil means unlimited.
    func available(for clip: Clip) -> Int? {
        guard clip.kind == .video || clip.kind == .audio, let item = mediaItem(clip.mediaID) else { return nil }
        return max(1, Int(((item.duration - clip.sourceStart) / clip.speed * Double(fps) + 0.01).rounded(.down)))
    }

    func newClip(for item: MediaItem) -> Clip {
        let frames = max(1, Int((item.duration * Double(fps) + 0.01).rounded(.down)))
        switch item.kind {
        case .video: return Clip(kind: .video, mediaID: item.id, name: item.name, length: frames)
        case .audio: return Clip(kind: .audio, mediaID: item.id, name: item.name, length: frames)
        case .picture: return Clip(kind: .picture, mediaID: item.id, name: item.name, length: 4 * fps)
        }
    }

    /// Index on the main track whose join is nearest to `frame`.
    func mainIndex(near frame: Int, excluding id: UUID? = nil) -> Int {
        var others = self
        others.main.removeAll { $0.id == id }
        return others.joins.enumerated().min { abs($0.element - frame) < abs($1.element - frame) }?.offset ?? 0
    }

    /// Nearest start to `frame` where `length` frames fit without covering another clip.
    func freeStart(near frame: Int, length: Int, on track: TrackID, excluding id: UUID? = nil) -> Int {
        let wanted = max(0, frame)
        var gapStart = 0
        var candidates: [Int] = []
        for other in clips(on: track) where other.id != id {
            if other.start - gapStart >= length {
                candidates.append(min(max(wanted, gapStart), other.start - length))
            }
            gapStart = max(gapStart, other.end)
        }
        candidates.append(max(wanted, gapStart))
        return candidates.min { abs($0 - wanted) < abs($1 - wanted) } ?? wanted
    }

    mutating func insertMain(_ clip: Clip, at index: Int) {
        var clip = clip
        clip.layout = .full
        clip.start = 0
        main.insert(clip, at: min(max(0, index), main.count))
    }

    mutating func insertFree(_ clip: Clip, near frame: Int, on track: TrackID) {
        var clip = clip
        clip.start = freeStart(near: frame, length: clip.length, on: track)
        setClips(clips(on: track) + [clip], on: track)
    }

    mutating func move(_ id: UUID, to track: TrackID, near frame: Int) {
        guard let from = self.track(of: id), let clip = clip(id),
              track.accepts(clipsFrom: from) else { return }
        if track == .main {
            let index = mainIndex(near: frame, excluding: id)
            setClips(clips(on: from).filter { $0.id != id }, on: from)
            insertMain(clip, at: index)
        } else {
            setClips(clips(on: from).filter { $0.id != id }, on: from)
            insertFree(clip, near: frame, on: track)
        }
    }

    /// The project without anything that only changes how clips look or how loud they are. Two projects that match here can share one player item.
    var withoutLooks: Project {
        func plain(_ clip: Clip) -> Clip {
            var clip = clip
            clip.name = ""
            clip.title = clip.title == nil ? nil : Title()
            clip.layout = .full; clip.corner = .topRight; clip.pipSize = 0; clip.pipPlace = nil
            clip.fadeIn = 0; clip.fadeOut = 0; clip.slideIn = nil; clip.slideOut = nil
            clip.movement = nil; clip.crop = nil; clip.fills = false; clip.turns = 0
            clip.adjustment = nil; clip.greenScreen = nil; clip.follows = nil; clip.blursBehind = false
            clip.volume = 1; clip.volumePoints = []
            return clip
        }
        var result = self
        result.main = main.map(plain); result.extra = extra.map(plain); result.titles = titles.map(plain)
        result.audio = audio.map { $0.map(plain) }
        result.markers = []
        return result
    }

    // MARK: Snapping

    /// Places worth lining up with: the start, and both ends of every other clip.
    func snapPoints(excluding id: UUID?, skippingMain: Bool = false) -> [Int] {
        snapPoints(excludingAll: id.map { [$0] } ?? [], skippingMain: skippingMain)
    }
    func snapPoints(excludingAll ids: Set<UUID>, skippingMain: Bool = false) -> [Int] {
        let clips = trackIDs.filter { !(skippingMain && $0 == .main) }.flatMap { self.clips(on: $0) }.filter { !ids.contains($0.id) }
        return Array(Set([0] + markers + clips.flatMap { [$0.start, $0.end] })).sorted()
    }

    /// The smallest move, within `reach` frames, that lines one of the edges up with a point.
    static func snap(_ edges: [Int], to points: [Int], reach: Int) -> (move: Int, point: Int)? {
        edges.flatMap { edge in points.map { (move: $0 - edge, point: $0) } }
            .filter { abs($0.move) <= reach }.min { abs($0.move) < abs($1.move) }
    }

    // MARK: Cutting and trimming

    /// True where a clip is changing into its neighbour, which cannot be cut.
    func isInTransition(_ clip: Clip, at frame: Int) -> Bool {
        let shared = shared(clip.id)
        return frame < clip.start + shared.before || (shared.after > 0 && frame >= clip.end - shared.after)
    }

    /// Cuts a clip in two. Returns the id of the right-hand part.
    @discardableResult
    mutating func cut(_ id: UUID, at frame: Int) -> UUID? {
        guard let track = track(of: id) else { return nil }
        var list = clips(on: track)
        guard let i = list.firstIndex(where: { $0.id == id }),
              frame > list[i].start, frame < list[i].end, !isInTransition(list[i], at: frame) else { return nil }
        var right = list[i]
        let leftLength = frame - right.start
        right.id = UUID()
        right.start = frame
        right.length -= leftLength
        if right.kind == .video || right.kind == .audio {
            right.sourceStart += Double(leftLength) / Double(fps) * right.speed
        }
        list[i].length = leftLength
        // The new edges are plain cuts; the outer fades stay where they were.
        list[i].fadeOut = 0; list[i].soundFadeOut = 0
        right.fadeIn = 0; right.soundFadeIn = 0
        list[i].slideOut = nil
        right.slideIn = nil
        right.transition = nil
        // The next clip now follows the right-hand part.
        for j in list.indices where list[j].transition?.after == id { list[j].transition?.after = right.id }
        list.insert(right, at: i + 1)
        setClips(list, on: track)
        return right.id
    }

    /// Works out a trim without applying it. `delta` is how far the edge moves, in frames.
    func trimmed(_ id: UUID, edge: TrimEdge, by delta: Int) -> Clip? {
        guard let track = track(of: id), var clip = clip(id) else { return nil }
        let others = clips(on: track).filter { $0.id != id }
        switch edge {
        case .right:
            var longest = available(for: clip) ?? Int.max / 4
            if track != .main, let next = others.filter({ $0.start >= clip.end }).map(\.start).min() {
                longest = min(longest, next - clip.start)
            }
            clip.length = min(max(1, clip.length + delta), max(1, longest))
        case .left:
            var lowest = -Int.max / 4
            if available(for: clip) != nil {
                lowest = -Int((clip.sourceStart / clip.speed * Double(fps) + 0.01).rounded(.down))
            }
            if track != .main {
                let previousEnd = others.filter { $0.end <= clip.start }.map(\.end).max() ?? 0
                lowest = max(lowest, previousEnd - clip.start)
            }
            let change = min(max(delta, lowest), clip.length - 1)
            if available(for: clip) != nil {
                clip.sourceStart = max(0, clip.sourceStart + Double(change) / Double(fps) * clip.speed)
            }
            clip.start += change
            clip.length -= change
        }
        return clip
    }

    mutating func trim(_ id: UUID, edge: TrimEdge, by delta: Int) {
        guard let result = trimmed(id, edge: edge, by: delta) else { return }
        update(id) { $0 = result }
    }

    // MARK: Speed and rotation

    /// Keeps the same part of the file, so the clip gets longer or shorter.
    mutating func setSpeed(_ id: UUID, to speed: Double) throws {
        guard let track = track(of: id), let clip = clip(id), clip.kind == .video || clip.kind == .audio else { return }
        let speed = min(8, max(0.1, speed))
        let length = max(1, Int((Double(clip.length) * clip.speed / speed).rounded()))
        if track != .main, let next = clips(on: track).filter({ $0.start >= clip.end }).map(\.start).min(), clip.start + length > next {
            throw SimpleCutError("“\(clip.name)” would run into the next clip at that speed. Move the next clip along first.")
        }
        update(id) { $0.speed = speed; $0.length = length }
        if let limit = self.clip(id).flatMap(available) { update(id) { $0.length = min($0.length, limit) } }
    }

    /// A quarter turn clockwise, taking any crop round with it.
    mutating func turn(_ id: UUID) {
        update(id) { clip in
            clip.turns = (clip.turns + 1) % 4
            if let c = clip.crop { clip.crop = Crop(x: 1 - c.y - c.height, y: c.x, width: c.height, height: c.width) }
        }
    }

    // MARK: Audio and frame rate

    /// Puts the clip's sound on an audio track at exactly the same place.
    mutating func splitAudio(_ id: UUID) throws {
        guard let clip = clip(id), clip.kind == .video, !clip.audioDetached,
              mediaItem(clip.mediaID)?.hasAudio == true else {
            throw SimpleCutError("This clip has no sound to split.")
        }
        guard let free = audio.indices.first(where: { i in
            !audio[i].contains { $0.start < clip.end && $0.end > clip.start }
        }) else {
            throw SimpleCutError("All audio tracks are in use at this point. Move an audio clip and try again.")
        }
        var sound = Clip(kind: .audio, mediaID: clip.mediaID, name: clip.name, start: clip.start,
                         length: clip.length, sourceStart: clip.sourceStart)
        sound.speed = clip.speed
        sound.volume = clip.volume
        sound.volumePoints = clip.volumePoints
        sound.lowers = clip.lowers
        // Keep the crossfade that a transition was giving the sound.
        let shared = shared(id)
        sound.soundFadeIn = max(clip.soundFadeIn, shared.before)
        sound.soundFadeOut = max(clip.soundFadeOut, shared.after)
        audio[free].append(sound)
        audio[free].sort { $0.start < $1.start }
        update(id) { $0.audioDetached = true; $0.soundFadeIn = 0; $0.soundFadeOut = 0 }
    }

    /// Changes the frame rate, keeping every clip at the same time in seconds.
    func isRealVideo(_ clip: Clip) -> Bool { clip.kind == .video && mediaItem(clip.mediaID)?.isMovingGIF == false }

    /// Lets the first real video choose the frame rate. GIFs have odd ones, so they are not asked, and a choice made by hand stays.
    mutating func decideRate(from items: [MediaItem]) {
        guard rateSource != .hand, isEmpty || rateSource == .undecided,
              let rate = items.first(where: { $0.kind == .video && !$0.isMovingGIF && $0.fps > 0 })?.fps else { return }
        // 50 and 60 fps files are edited at half rate, which old laptops play smoothly.
        let wanted = rate > 35 ? rate / 2 : rate
        changeFrameRate(to: Project.frameRates.min { abs(Double($0) - wanted) < abs(Double($1) - wanted) }!)
        rateSource = .video
    }

    mutating func changeFrameRate(to new: Int) {
        guard new != fps, new > 0 else { return }
        let ratio = Double(new) / Double(fps)
        func scaled(_ frames: Int) -> Int { Int((Double(frames) * ratio).rounded()) }
        let tracks = trackIDs.map { ($0, $0 == .main ? main : clips(on: $0)) }
        fps = new
        markers = Array(Set(markers.map(scaled))).sorted()
        for (track, list) in tracks {
            var floor = 0, position = 0
            setClips(list.map { old in
                var clip = old
                // Main clips follow one another, so measure them end to end without their overlaps.
                let start = track == .main ? position : old.start
                position = start + old.length
                clip.start = max(floor, scaled(start))
                clip.length = max(1, scaled(position) - clip.start)
                if let limit = available(for: clip) { clip.length = min(clip.length, limit) }
                for path in [\Clip.fadeIn, \Clip.fadeOut, \Clip.soundFadeIn, \Clip.soundFadeOut] {
                    clip[keyPath: path] = scaled(clip[keyPath: path])
                }
                if let transition = old.transition { clip.transition?.frames = scaled(transition.frames) }
                if let slide = old.slideIn { clip.slideIn?.frames = scaled(slide.frames) }
                if let slide = old.slideOut { clip.slideOut?.frames = scaled(slide.frames) }
                floor = clip.end
                return clip
            }, on: track)
        }
    }

    /// Forgets transitions whose two clips are no longer next to each other.
    mutating func tidy() {
        for i in main.indices where main[i].transition != nil && (i == 0 || main[i].transition?.after != main[i - 1].id) {
            main[i].transition = nil
        }
        for i in extra.indices { extra[i].transition = nil }
    }
}

struct SimpleCutError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func timecode(_ frame: Int, fps: Int) -> String {
    let seconds = frame / fps
    let base = String(format: "%02d:%02d:%02d", seconds / 60 % 60, seconds % 60, frame % fps)
    return seconds >= 3600 ? "\(seconds / 3600):" + base : base
}
