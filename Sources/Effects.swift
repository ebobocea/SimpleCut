import Foundation

/// Everything the side panel offers. Only finished effects are listed here.
enum Effect: String, CaseIterable, Identifiable {
    case dissolve, fadeThroughBlack, fromLeft, fromRight, fromTop, fromBottom
    case bounceTop, bounceLeft, bounceRight, circle, wipeLeft, wipeRight, zoomThrough
    case titleCentre, titleBottom, titleTop
    case fadeFromBlack, fadeToBlack, slideIn, slideOut
    case zoomIn, zoomOut, moveLeft, moveRight, moveUp, moveDown
    case soundFadeIn, soundFadeOut

    var id: String { rawValue }
    static let blends: [Effect] = [.dissolve, .fadeThroughBlack]
    static let slides: [Effect] = [.fromLeft, .fromRight, .fromTop, .fromBottom]
    static let bounces: [Effect] = [.bounceTop, .bounceLeft, .bounceRight]
    static let reveals: [Effect] = [.circle, .zoomThrough, .wipeLeft, .wipeRight]
    static let transitions = blends + slides + bounces + reveals
    static let titles: [Effect] = [.titleCentre, .titleBottom, .titleTop]
    static let inOut: [Effect] = [.fadeFromBlack, .fadeToBlack, .slideIn, .slideOut]
    static let movements: [Effect] = [.zoomIn, .zoomOut, .moveLeft, .moveRight, .moveUp, .moveDown]
    static let sound: [Effect] = [.soundFadeIn, .soundFadeOut]

    var isTransition: Bool { Effect.transitions.contains(self) }

    var label: String {
        switch self {
        case .dissolve: return "Dissolve"
        case .fadeThroughBlack: return "Through black"
        case .fromLeft: return "From left"
        case .fromRight: return "From right"
        case .fromTop: return "From top"
        case .fromBottom: return "From bottom"
        case .bounceTop: return "Bounce from top"
        case .bounceLeft: return "Bounce from left"
        case .bounceRight: return "Bounce from right"
        case .circle: return "Circle"
        case .wipeLeft: return "Wipe from left"
        case .wipeRight: return "Wipe from right"
        case .zoomThrough: return "Zoom"
        case .titleCentre: return "Centre title"
        case .titleBottom: return "Lower title"
        case .titleTop: return "Top title"
        case .fadeFromBlack: return "Fade in"
        case .fadeToBlack: return "Fade out"
        case .slideIn: return "Slide in"
        case .slideOut: return "Slide out"
        case .zoomIn: return "Zoom in"
        case .zoomOut: return "Zoom out"
        case .moveLeft: return "Drift left"
        case .moveRight: return "Drift right"
        case .moveUp: return "Drift up"
        case .moveDown: return "Drift down"
        case .soundFadeIn: return "Sound in"
        case .soundFadeOut: return "Sound out"
        }
    }
    /// Short enough for a tile, whose heading already says that it bounces.
    var tileLabel: String {
        switch self {
        case .bounceTop: return "From top"
        case .bounceLeft: return "From left"
        case .bounceRight: return "From right"
        default: return label
        }
    }
    var help: String {
        switch self {
        case .dissolve: return "One clip melts into the next (⌘D). Drag it near the join between two clips."
        case .fadeThroughBlack: return "The picture goes dark, then the next clip appears. Drag it near a join."
        case .fromLeft, .fromRight, .fromTop, .fromBottom:
            return "The next clip pushes the old one out. Drag it near the join between two clips."
        case .bounceTop, .bounceLeft, .bounceRight:
            return "The next clip drops in over the old one and bounces until it settles. Best at one second or longer."
        case .circle: return "A circle opens from the middle and shows the next clip."
        case .wipeLeft, .wipeRight: return "An edge moves across and uncovers the next clip. Neither clip moves."
        case .zoomThrough: return "The picture rushes in, and the next clip appears out of it and settles."
        case .titleCentre, .titleBottom, .titleTop: return "Adds a title at the playhead. Or drag it to the Titles track."
        case .fadeFromBlack: return "Fades the selected clip in, from black on the main track."
        case .fadeToBlack: return "Fades the selected clip out, to black on the main track."
        case .slideIn: return "The clip or title slides into view. Choose the side below."
        case .slideOut: return "The clip or title slides out of view. Choose the side below."
        case .zoomIn, .zoomOut, .moveLeft, .moveRight, .moveUp, .moveDown:
            return "Moves a still picture slowly, always filling the frame."
        case .soundFadeIn: return "Fades in the selected clip’s sound."
        case .soundFadeOut: return "Fades out the selected clip’s sound."
        }
    }
    var titlePosition: Title.Position? {
        switch self {
        case .titleCentre: return .centre
        case .titleBottom: return .bottom
        case .titleTop: return .top
        default: return nil
        }
    }
    var transition: Transition.Kind? {
        switch self {
        case .dissolve: return .dissolve
        case .fromLeft: return .fromLeft
        case .fromRight: return .fromRight
        case .fromTop: return .fromTop
        case .fromBottom: return .fromBottom
        case .bounceTop: return .bounceTop
        case .bounceLeft: return .bounceLeft
        case .bounceRight: return .bounceRight
        case .circle: return .circle
        case .wipeLeft: return .wipeLeft
        case .wipeRight: return .wipeRight
        case .zoomThrough: return .zoom
        default: return nil
        }
    }
    var movement: Movement? {
        switch self {
        case .zoomIn: return .zoomIn
        case .zoomOut: return .zoomOut
        case .moveLeft: return .left
        case .moveRight: return .right
        case .moveUp: return .up
        case .moveDown: return .down
        default: return nil
        }
    }
}

extension Transition.Kind {
    var label: String { Effect.allCases.first { $0.transition == self }?.label ?? rawValue }
    /// What the new clip does while the two share the screen.
    var arrival: Layer.Passage.Kind {
        switch self {
        case .dissolve: return .dissolve
        case .fromLeft: return .slide(.left)
        case .fromRight: return .slide(.right)
        case .fromTop: return .slide(.top)
        case .fromBottom: return .slide(.bottom)
        case .bounceTop: return .bounce(.top)
        case .bounceLeft: return .bounce(.left)
        case .bounceRight: return .bounce(.right)
        case .circle: return .circle
        case .wipeLeft: return .wipe(.left)
        case .wipeRight: return .wipe(.right)
        case .zoom: return .zoom
        }
    }
    /// What the old clip does meanwhile. Under a bounce, circle or wipe it simply stays where it is.
    var departure: Layer.Passage.Kind {
        if case .slide(let edge) = arrival { return .slide(edge.opposite) }
        return arrival
    }
}
extension Movement {
    var label: String { Effect.allCases.first { $0.movement == self }?.label ?? rawValue }
}

extension Clip {
    var displayName: String {
        guard let title else { return name }
        let line = title.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.isEmpty ? "Empty title" : line
    }
}

extension Project {
    func hasSound(_ clip: Clip) -> Bool {
        clip.kind == .audio || (clip.kind == .video && !clip.audioDetached && mediaItem(clip.mediaID)?.hasAudio == true)
    }

    /// The two main-track clips on either side of the join after (or before) a clip.
    private func join(at id: UUID, before: Bool) -> (left: UUID, right: UUID)? {
        guard let i = main.firstIndex(where: { $0.id == id }) else { return nil }
        let left = before ? i - 1 : i
        guard left >= 0, left + 1 < main.count else { return nil }
        return (main[left].id, main[left + 1].id)
    }

    /// `atStart` picks the join before the clip instead of the one after it.
    func canApply(_ effect: Effect, to id: UUID?, atStart: Bool = false) -> Bool {
        guard let id, let clip = clip(id) else { return false }
        if effect.isTransition { return join(at: id, before: atStart) != nil }
        if effect.movement != nil { return clip.kind == .picture }
        switch effect {
        case .fadeFromBlack, .fadeToBlack, .slideIn, .slideOut: return clip.kind != .audio && clip.kind != .blank
        case .soundFadeIn, .soundFadeOut: return hasSound(clip)
        default: return false
        }
    }

    mutating func apply(_ effect: Effect, to id: UUID, frames: Int, atStart: Bool = false) {
        guard canApply(effect, to: id, atStart: atStart) else { return }
        let frames = max(1, frames)
        if effect.isTransition, let join = join(at: id, before: atStart) {
            // Only one kind of change at each join.
            update(join.left) { $0.slideOut = nil; $0.fadeOut = 0 }
            update(join.right) { $0.slideIn = nil; $0.fadeIn = 0; $0.transition = nil }
            if let kind = effect.transition {
                update(join.right) { $0.transition = Transition(kind: kind, frames: frames, after: join.left) }
            } else {
                update(join.left) { if $0.kind != .blank { $0.fadeOut = min(frames, $0.length) } }
                update(join.right) { if $0.kind != .blank { $0.fadeIn = min(frames, $0.length) } }
            }
            return
        }
        if let movement = effect.movement { update(id) { $0.movement = movement }; return }
        switch effect {
        case .fadeFromBlack: update(id) { $0.fadeIn = min(frames, $0.length) }
        case .fadeToBlack: update(id) { $0.fadeOut = min(frames, $0.length) }
        case .slideIn: update(id) { $0.slideIn = Slide(edge: $0.slideIn?.edge ?? .left, frames: min(frames, $0.length)) }
        case .slideOut: update(id) { $0.slideOut = Slide(edge: $0.slideOut?.edge ?? .right, frames: min(frames, $0.length)) }
        case .soundFadeIn: update(id) { $0.soundFadeIn = min(frames, $0.length) }
        case .soundFadeOut: update(id) { $0.soundFadeOut = min(frames, $0.length) }
        default: break
        }
    }

    func clipAfter(_ id: UUID) -> UUID? { join(at: id, before: false)?.right }

    var pictureIDs: [UUID] {
        (clips(on: .main) + extra).filter { $0.kind == .picture }.sorted { $0.start < $1.start }.map(\.id)
    }

    /// Gives every picture the same length and movement. Several movements are used in turn.
    mutating func setAllPictures(frames: Int, movements: [Movement]) {
        for (i, id) in pictureIDs.enumerated() {
            guard let clip = clip(id) else { continue }
            trim(id, edge: .right, by: max(1, frames) - clip.length)
            update(id) { $0.movement = movements.isEmpty ? nil : movements[i % movements.count] }
        }
    }

    /// Whether a clip already has this effect. Transitions are looked up separately because they belong to a join.
    func has(_ effect: Effect, on clip: Clip) -> Bool {
        if let movement = effect.movement { return clip.movement == movement }
        switch effect {
        case .fadeFromBlack: return clip.fadeIn > 0
        case .fadeToBlack: return clip.fadeOut > 0
        case .slideIn: return clip.slideIn != nil
        case .slideOut: return clip.slideOut != nil
        case .soundFadeIn: return clip.soundFadeIn > 0
        case .soundFadeOut: return clip.soundFadeOut > 0
        default: return false
        }
    }

    func hasEffects(_ id: UUID) -> Bool {
        var plain = self
        plain.removeEffects(id)
        return plain != self
    }

    /// Takes off fades, slides, movement, crop and the transitions at both ends. A title keeps its words and style.
    mutating func removeEffects(_ id: UUID) {
        if let next = clipAfter(id) { update(next) { $0.transition = nil } }
        update(id) {
            $0.transition = nil; $0.slideIn = nil; $0.slideOut = nil; $0.movement = nil; $0.crop = nil; $0.fills = false
            $0.adjustment = nil; $0.greenScreen = nil; $0.turns = 0; $0.blursBehind = false
            $0.title?.motion = nil
            $0.fadeIn = 0; $0.fadeOut = 0; $0.soundFadeIn = 0; $0.soundFadeOut = 0
        }
    }

    func newTitle(_ position: Title.Position) -> Clip {
        var clip = Clip(kind: .title, name: "Title", length: 4 * fps)
        clip.title = Title(position: position, size: position == .centre ? 0.13 : 0.08)
        clip.fadeIn = fps / 2
        clip.fadeOut = fps / 2
        return clip
    }
}

/// Whole-project snapshots. Projects are small, so this is simple and cannot miss anything.
struct History {
    static let limit = 200
    private(set) var past: [Project] = []
    private(set) var future: [Project] = []
    private var lastKey: String?
    private var lastTime = Date.distantPast

    /// Quick repeated changes with the same key, such as typing, become one step.
    mutating func record(_ before: Project, key: String?, now: Date = Date()) {
        let joins = key != nil && key == lastKey && (key!.hasPrefix("drag") || now.timeIntervalSince(lastTime) < 1.5)
        lastKey = key
        lastTime = now
        future = []
        guard !joins else { return }
        past.append(before)
        if past.count > History.limit { past.removeFirst() }
    }

    mutating func undo(from current: Project) -> Project? {
        lastKey = nil
        guard let previous = past.popLast() else { return nil }
        future.append(current)
        return previous
    }

    mutating func redo(from current: Project) -> Project? {
        lastKey = nil
        guard let next = future.popLast() else { return nil }
        past.append(current)
        return next
    }

    /// A file that has been found again must stay found after undoing.
    mutating func updateMedia(_ item: MediaItem) {
        for i in past.indices where past[i].mediaItem(item.id) != nil { past[i].remember(item) }
        for i in future.indices where future[i].mediaItem(item.id) != nil { future[i].remember(item) }
    }
}
