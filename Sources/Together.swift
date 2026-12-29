import AppKit
import Foundation

// Keeping clips together: following the main video, moving and copying several at once.

extension Project {
    /// Whether a clip on another track moves with the main video beneath it. Unless the user has chosen,
    /// everything does except music that starts at the very beginning, which is usually background music.
    func followsVideo(_ clip: Clip) -> Bool {
        if let chosen = clip.follows { return chosen }
        if clip.kind == .audio && clip.start == 0 { return main.first?.mediaID == clip.mediaID }
        return true
    }

    /// After a change to the main track, moves the other clips by as much as the picture beneath their start has moved.
    /// Clips that the change itself moved are left where it put them.
    mutating func follow(from old: Project) {
        let before = old.clips(on: .main), after = clips(on: .main)
        guard fps == old.fps, !before.isEmpty, !after.isEmpty, before != after else { return }
        let known = Set(before.map(\.id))
        var moves: [(clip: Clip, track: TrackID, start: Int)] = []
        for track in trackIDs where track != .main {
            for clip in clips(on: track) {
                guard old.track(of: clip.id) == track, let was = old.clip(clip.id), was.start == clip.start, old.followsVideo(was),
                      // During a transition two clips lie here; the later one is the one being shown.
                      let i = before.lastIndex(where: { $0.start <= was.start && $0.end > was.start }) else { continue }
                // Sound split from this very video must stay exactly in time, even if it then starts before the picture.
                let inTime = clip.kind == .audio && clip.mediaID == before[i].mediaID
                let start = place(of: was.start, in: before, i, after: after, known: known, inTime: inTime)
                guard start != clip.start else { continue }
                var moved = clip
                if start < 0 {      // no room before the beginning, so leave out what would not be heard
                    guard moved.length + start > 0 else { continue }
                    moved.sourceStart += Double(-start) / Double(fps) * moved.speed
                    moved.length += start
                }
                moves.append((moved, track, max(0, start)))
            }
        }
        guard !moves.isEmpty else { return }
        for move in moves { lift(move.clip.id, from: move.track) }
        for move in moves.sorted(by: { $0.start < $1.start }) { put(move.clip, at: move.start, on: move.track) }
    }

    private func place(of frame: Int, in before: [Clip], _ i: Int, after: [Clip], known: Set<UUID>, inTime: Bool) -> Int {
        let anchor = before[i]
        guard let j = after.firstIndex(where: { $0.id == anchor.id }) else {
            // The video beneath was deleted: go to where the video after it now starts.
            for next in before[(i + 1)...] { if let found = after.first(where: { $0.id == next.id }) { return found.start } }
            return mainLength
        }
        let now = after[j]
        var inside = frame - anchor.start
        if anchor.kind == .video, now.mediaID == anchor.mediaID {
            // Stay with the same moment of the file when it is trimmed or its speed changes.
            let moment = anchor.sourceStart + Double(inside) / Double(fps) * anchor.speed
            inside = Int(((moment - now.sourceStart) * Double(fps) / now.speed).rounded())
        }
        // A cut leaves the picture where it was, in a new clip just after this one.
        let wasCut = j + 1 < after.count && !known.contains(after[j + 1].id) && after[j + 1].mediaID == now.mediaID
        if inTime { return now.start + inside }
        return now.start + max(0, wasCut ? inside : min(inside, now.length))
    }

    private mutating func lift(_ id: UUID, from track: TrackID) { replaceClips(clips(on: track).filter { $0.id != id }, on: track) }

    /// Exactly there if possible. Sound may use another audio track to stay in time; otherwise the nearest free place.
    mutating func put(_ clip: Clip, at start: Int, on track: TrackID) {
        let start = max(0, start)
        var choices = [track]
        if track.isAudio { choices += audio.indices.map { TrackID.audio($0) }.filter { $0 != track } }
        let exact = choices.first { freeStart(near: start, length: clip.length, on: $0) == start }
        insertFree(clip, near: start, on: exact ?? track)
    }

    // MARK: Moving several

    /// Moves main clips, in their present order, to one join.
    mutating func moveMain(_ ids: Set<UUID>, toJoin join: Int) {
        let moving = main.filter { ids.contains($0.id) }
        let left = main.prefix(join).filter { !ids.contains($0.id) }, right = main.dropFirst(join).filter { !ids.contains($0.id) }
        main = left + moving + right
    }

    /// The distance nearest to `wanted` by which clips on the other tracks can all move without covering anything.
    func possibleShift(_ ids: Set<UUID>, wanted: Int) -> Int {
        var pairs: [(moving: Clip, others: [Clip])] = []
        for track in trackIDs where track != .main {
            let all = clips(on: track), others = all.filter { !ids.contains($0.id) }
            pairs += all.filter { ids.contains($0.id) }.map { ($0, others) }
        }
        guard let first = pairs.map(\.moving.start).min() else { return 0 }
        func fits(_ shift: Int) -> Bool {
            first + shift >= 0 && pairs.allSatisfy { pair in
                !pair.others.contains { $0.start < pair.moving.end + shift && $0.end > pair.moving.start + shift }
            }
        }
        var choices = [wanted, -first, 0]
        for pair in pairs { for other in pair.others { choices += [other.start - pair.moving.end, other.end - pair.moving.start] } }
        return choices.filter(fits).min { abs($0 - wanted) < abs($1 - wanted) } ?? 0
    }

    mutating func shift(_ ids: Set<UUID>, by frames: Int) {
        for track in trackIDs where track != .main {
            replaceClips(clips(on: track).map { clip in
                var moved = clip
                if ids.contains(clip.id) { moved.start = max(0, clip.start + frames) }
                return moved
            }, on: track)
        }
    }

    // MARK: Copying

    /// The chosen clips as a small project of their own, starting at zero.
    func copy(of ids: Set<UUID>) -> Project {
        var piece = self
        for track in trackIDs where track != .main { piece.replaceClips(clips(on: track).filter { ids.contains($0.id) }, on: track) }
        piece.main.removeAll { !ids.contains($0.id) }
        piece.tidy()
        if piece.main.isEmpty {
            let chosen = Set(piece.trackIDs.flatMap { piece.clips(on: $0) }.map(\.id))
            let first = piece.trackIDs.flatMap { piece.clips(on: $0) }.map(\.start).min() ?? 0
            piece.shift(chosen, by: -first)
        } else { piece.follow(from: self) }
        piece.dropUnusedMedia()
        return piece
    }

    /// Adds copied clips: video at the join nearest the playhead, everything else at the same distance from it as before.
    mutating func paste(_ copied: Project, at playhead: Int) -> [UUID] {
        let old = self
        var piece = copied
        piece.changeFrameRate(to: fps)
        piece.media.forEach { remember($0) }
        var names: [UUID: UUID] = [:]
        for clip in piece.trackIDs.flatMap({ piece.clips(on: $0) }) { names[clip.id] = UUID() }
        func renamed(_ clip: Clip) -> Clip {
            var new = clip
            new.id = names[clip.id]!
            if let after = clip.transition?.after { if let known = names[after] { new.transition?.after = known } else { new.transition = nil } }
            return new
        }
        var base = playhead
        let videos = piece.main.map(renamed)
        if let first = videos.first {
            main.insert(contentsOf: videos, at: mainIndex(near: playhead))
            tidy()
            follow(from: old)
            base = clip(first.id)?.start ?? playhead
        }
        for track in piece.trackIDs where track != .main {
            for clip in piece.clips(on: track) { put(renamed(clip), at: base + clip.start, on: track) }
        }
        return Array(names.values)
    }
}

extension AppModel {
    /// Copied clips stay available when another project is opened.
    private static var copied: Project?
    var canPaste: Bool { AppModel.copied != nil }

    func copySelection() {
        guard !selected.isEmpty else { NSSound.beep(); return }
        AppModel.copied = project.copy(of: Set(selected))
    }

    func cutSelection() {
        guard !isInLibrary else { NSSound.beep(); return }      // the clip meant is not the one in view
        copySelection()
        if !selected.isEmpty { deleteSelection() }
    }

    func paste() {
        guard let copied = AppModel.copied else { NSSound.beep(); return }
        let playhead = transport.playhead
        var added: [UUID] = []
        edit { added = $0.paste(copied, at: playhead) }
        select(added)
    }

    // MARK: Following the video

    var followable: [Clip] { selected.filter { project.track(of: $0) != .main }.compactMap { project.clip($0) } }
    var isFollowing: Bool { !followable.isEmpty && followable.allSatisfy(project.followsVideo) }

    func toggleFollowing() {
        let ids = followable.map(\.id), on = !isFollowing
        edit { project in ids.forEach { project.update($0) { $0.follows = on } } }
    }
}
