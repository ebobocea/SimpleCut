import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct TimelineArea: NSViewRepresentable {
    @ObservedObject var model: AppModel

    func makeNSView(context: Context) -> TimelineNSView { TimelineNSView(model: model) }
    func updateNSView(_ view: TimelineNSView, context: Context) { view.modelChanged() }
}

/// Drawn with Core Graphics on the processor, so it does not depend on the graphics chip.
final class TimelineNSView: NSView {
    static let dragPrefix = "simplecut-media:"
    static let effectPrefix = "simplecut-effect:"

    private enum Drag {
        case skim
        case trim(UUID, TrimEdge, startX: CGFloat, result: Clip)
        case press(UUID, startX: CGFloat, grab: Int)
        case move(UUID, grab: Int, target: DropTarget?)
        case resize(TrackID, from: CGFloat, height: CGFloat)
        case line(UUID, original: Clip, at: Double, from: NSPoint, key: String)
        case point(UUID, Int, key: String)
        case fade(UUID, FadeHandle, frames: Int, from: CGFloat, key: String)
        case box(from: NSPoint, kept: [UUID])       // measured in the whole timeline, not the visible part
    }
    private struct DropTarget: Equatable { var track: TrackID; var frame: Int; var length: Int }

    private let model: AppModel
    private let scroller = NSScroller()
    private let sideScroller = NSScroller(frame: NSRect(x: 0, y: 0, width: 12, height: 200))      // taller than wide makes it vertical
    private let playheadLayer = CAShapeLayer()
    private var subscription: AnyCancellable?
    private var drag: Drag?
    private var dropTarget: DropTarget?
    private var effectTarget: (id: UUID, atStart: Bool)?
    private var offset: CGFloat = 0
    private var down: CGFloat = 0               // how far the tracks are scrolled down
    private var rowScaleSeen: CGFloat = 1
    private var rowAnchor: CGFloat?
    private var snapLine: Int?
    private var volumeLabel: (text: String, at: NSPoint)?
    private var lastVolumeMove = 0.0
    private var hoveredClip: UUID?
    private(set) var pointer = Pointer.arrow
    private var hint: (text: String, at: NSPoint)?      // names the fade handle under the pointer
    private var pointToCome: NSPoint?           // where ⌘-click would add a volume point
    private var keyMonitor: Any?
    private var box: NSRect?
    private var fitSeen = 0
    private var zoomSeen = 4.0
    private var zoomAnchor: CGFloat?

    private let labelWidth: CGFloat = 92
    private let rulerHeight: CGFloat = 24
    private let gap: CGFloat = 4

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        playheadLayer.fillColor = NSColor.systemRed.cgColor
        playheadLayer.zPosition = 10
        layer?.addSublayer(playheadLayer)
        scroller.scrollerStyle = .legacy
        scroller.controlSize = .small
        scroller.target = self
        scroller.action = #selector(scrolled)
        addSubview(scroller)
        sideScroller.scrollerStyle = .legacy
        sideScroller.controlSize = .small
        sideScroller.target = self
        sideScroller.action = #selector(sideScrolled)
        addSubview(sideScroller)
        registerForDraggedTypes([.string, .fileURL])
        subscription = model.transport.$playhead.sink { [weak self] frame in
            self?.placePlayhead(frame, follow: true)
        }
        setAccessibilityLabel("Timeline")
        ThumbnailStore.shared.changed = { [weak self] in self?.needsDisplay = true }
        WaveformStore.shared.changed = { [weak self] in self?.needsDisplay = true }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private var scale: CGFloat { CGFloat(model.pixelsPerFrame) }
    private var trackArea: CGFloat { max(1, bounds.width - labelWidth) }
    private func x(_ frame: Int) -> CGFloat { labelWidth + CGFloat(frame) * scale - offset }
    private func exactFrame(_ x: CGFloat) -> CGFloat { (x - labelWidth + offset) / scale }
    private func frame(at x: CGFloat) -> Int { max(0, Int(exactFrame(x).rounded(.down))) }
    private var contentWidth: CGFloat { CGFloat(model.project.total) * scale + trackArea * 0.4 }
    private var maxOffset: CGFloat { max(0, contentWidth - trackArea) }

    // Row heights are shares of the space; the user can drag them, and audio tracks share one.
    private static let usualHeights = ["main": 1.5, "titles": 0.65, "extra": 0.95, "audio": 1.1]
    private var heights = UserDefaults.standard.dictionary(forKey: "rowHeights") as? [String: Double] ?? TimelineNSView.usualHeights
    private static let tallest: CGFloat = 90, slim: CGFloat = 14

    private func heightName(_ track: TrackID) -> String {
        switch track {
        case .main: return "main"
        case .titles: return "titles"
        case .extra: return "extra"
        case .audio: return "audio"
        }
    }
    private func weight(_ track: TrackID) -> CGFloat {
        let name = heightName(track)
        return CGFloat(heights[name] ?? TimelineNSView.usualHeights[name] ?? 1)
    }
    /// Empty tracks shrink to a thin strip that can still be dropped on.
    private func isSlim(_ track: TrackID) -> Bool { track != .main && model.project.clips(on: track).isEmpty }

    /// Only one empty audio track is offered at a time.
    private var shownTracks: [TrackID] {
        var offeredAudio = false
        return model.project.trackIDs.filter { track in
            guard track.isAudio, isSlim(track) else { return true }
            defer { offeredAudio = true }
            return !offeredAudio
        }
    }

    /// The space for full rows, and how many points one share is worth.
    private func division(_ tracks: [TrackID]) -> (space: CGFloat, unit: CGFloat) {
        let full = tracks.filter { !isSlim($0) }
        let strips = CGFloat(tracks.count - full.count) * TimelineNSView.slim
        let space = max(60, bounds.height - rulerHeight - 16 - gap * CGFloat(tracks.count + 1) - strips)
        return (space, min(TimelineNSView.tallest, space / full.map(weight).reduce(0, +)) * rowScaleSeen)
    }

    private var rows: [(id: TrackID, rect: NSRect)] {
        let tracks = shownTracks, unit = division(tracks).unit
        var y = rulerHeight + gap - down
        return tracks.map { track in
            let height = isSlim(track) ? TimelineNSView.slim : unit * weight(track)
            defer { y += height + gap }
            return (track, NSRect(x: labelWidth, y: y, width: trackArea, height: height))
        }
    }

    private var visibleHeight: CGFloat { max(1, bounds.height - rulerHeight - 14) }
    private var maxDown: CGFloat {
        let extra = (rows.last?.rect.maxY ?? 0) + down + gap - rulerHeight - visibleHeight
        return extra > 1 ? extra : 0
    }

    /// Changes every track's height, keeping whatever is at `anchor` in its place on screen.
    private func scaleRows(to scale: CGFloat, anchor: CGFloat?) {
        let before = rows
        let main = before.first { $0.id == .main }?.rect.midY ?? rulerHeight
        let anchor = min(max(anchor ?? main, rulerHeight), rulerHeight + visibleHeight)
        let held = before.last { $0.rect.minY <= anchor } ?? before.first
        let share = held.map { min(1, max(0, (anchor - $0.rect.minY) / max(1, $0.rect.height))) } ?? 0
        rowScaleSeen = scale
        if let held, let now = rows.first(where: { $0.id == held.id }) { down += now.rect.minY + now.rect.height * share - anchor }
    }

    /// The row whose lower edge is under the pointer, in the names column.
    private func rowEdge(_ point: NSPoint) -> TrackID? {
        guard point.x < labelWidth, point.y > rulerHeight else { return nil }
        return rows.first { !isSlim($0.id) && abs(point.y - $0.rect.maxY) < 5 }?.id
    }

    private func setHeight(_ height: CGFloat, of track: TrackID) {
        let full = shownTracks.filter { !isSlim($0) }, name = heightName(track)
        let same = CGFloat(full.filter { heightName($0) == name }.count)
        let others = full.filter { heightName($0) != name }.map(weight).reduce(0, +)
        let space = division(shownTracks).space
        let height = min(max(22, height) / rowScaleSeen, space * 0.75 / same)
        var share = others > 0 ? height * others / (space - height * same) : 1
        if space / (others + share * same) > TimelineNSView.tallest { share = height / TimelineNSView.tallest }
        heights[name] = Double(min(max(share, 0.3), 5))
        UserDefaults.standard.set(heights, forKey: "rowHeights")
        needsDisplay = true
    }

    private func label(_ track: TrackID) -> String {
        switch track {
        case .main: return "Main video"
        case .extra: return "Extra video"
        case .titles: return "Titles"
        case .audio(let i): return "Audio \(i + 1)"
        }
    }

    private func rect(_ clip: Clip, in row: NSRect) -> NSRect {
        NSRect(x: x(clip.start), y: row.minY, width: max(2, CGFloat(clip.length) * scale), height: row.height)
    }

    private func hit(_ point: NSPoint) -> (clip: Clip, track: TrackID, rect: NSRect)? {
        guard point.x >= labelWidth, point.y >= rulerHeight, let row = rows.first(where: { $0.rect.contains(point) }) else { return nil }
        // Two clips lie here during a transition; prefer the one whose edge is under the pointer.
        let found = model.project.clips(on: row.id).map { ($0, row.id, rect($0, in: row.rect)) }.filter { $0.2.contains(point) }
        return found.first { edge(point, $0.2) != nil } ?? found.first
    }

    private func edge(_ point: NSPoint, _ area: NSRect) -> TrimEdge? {
        guard area.width >= 18 else { return nil }
        if point.x - area.minX < 7 { return .left }
        if area.maxX - point.x < 7 { return .right }
        return nil
    }

    // MARK: Updates

    func modelChanged() {
        if model.fitRequest != fitSeen, bounds.width > labelWidth + 50 {
            fitSeen = model.fitRequest
            let wanted = Double(trackArea * 0.95) / Double(max(1, model.project.total))
            let fitted = model.project.isEmpty ? 4 : min(max(wanted, Zoom.smallest), Zoom.largest)
            offset = 0
            zoomSeen = fitted
            DispatchQueue.main.async { [model] in model.pixelsPerFrame = fitted }
        } else if model.pixelsPerFrame != zoomSeen {
            // Keep the pointer (pinch) or the playhead (buttons) in the same place on screen.
            let playheadX = labelWidth + CGFloat(model.transport.playhead) * CGFloat(zoomSeen) - offset
            let visible = playheadX >= labelWidth && playheadX <= bounds.width
            let anchor = zoomAnchor ?? (visible ? playheadX : labelWidth + trackArea / 2)
            let held = (anchor - labelWidth + offset) / CGFloat(zoomSeen)
            zoomSeen = model.pixelsPerFrame
            offset = held * scale - (anchor - labelWidth)
        }
        zoomAnchor = nil
        if CGFloat(model.rowScale) != rowScaleSeen { scaleRows(to: CGFloat(model.rowScale), anchor: rowAnchor) }
        rowAnchor = nil
        refresh()
    }

    private func refresh() {
        offset = min(max(0, offset), maxOffset)
        scroller.isEnabled = maxOffset > 0
        scroller.knobProportion = min(1, trackArea / max(1, contentWidth))
        scroller.doubleValue = maxOffset > 0 ? Double(offset / maxOffset) : 0
        let most = maxDown
        down = min(max(0, down), most)
        sideScroller.isHidden = most == 0
        sideScroller.isEnabled = most > 0
        sideScroller.knobProportion = visibleHeight / (visibleHeight + most)
        sideScroller.doubleValue = most > 0 ? Double(down / most) : 0
        placePlayhead(model.transport.playhead, follow: false)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        scroller.frame = NSRect(x: labelWidth, y: bounds.height - 13, width: trackArea, height: 12)
        sideScroller.frame = NSRect(x: bounds.width - 12, y: rulerHeight, width: 12, height: visibleHeight)
        modelChanged()
    }

    private func placePlayhead(_ frame: Int, follow: Bool) {
        var position = x(frame)
        if follow, drag == nil, position > bounds.width - 20 || position < labelWidth, bounds.width > labelWidth + 50 {
            offset = min(max(0, CGFloat(frame) * scale - trackArea * 0.15), maxOffset)
            scroller.doubleValue = maxOffset > 0 ? Double(offset / maxOffset) : 0
            needsDisplay = true
            position = x(frame)
        }
        let path = CGMutablePath()
        path.addRect(CGRect(x: position - 0.75, y: 6, width: 1.5, height: max(0, bounds.height - 22)))
        path.addLines(between: [CGPoint(x: position - 7, y: 4), CGPoint(x: position + 7, y: 4), CGPoint(x: position, y: 15)])
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playheadLayer.path = path
        playheadLayer.isHidden = position < labelWidth - 1
        CATransaction.commit()
    }

    @objc private func scrolled() {
        switch scroller.hitPart {
        case .decrementPage: offset -= trackArea * 0.8
        case .incrementPage: offset += trackArea * 0.8
        default: offset = CGFloat(scroller.doubleValue) * maxOffset
        }
        refresh()
    }

    @objc private func sideScrolled() {
        switch sideScroller.hitPart {
        case .decrementPage: down -= visibleHeight * 0.8
        case .incrementPage: down += visibleHeight * 0.8
        default: down = CGFloat(sideScroller.doubleValue) * maxDown
        }
        refresh()
    }

    override func scrollWheel(with event: NSEvent) {
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        if event.modifierFlags.contains(.option) {
            scaleTracks(by: exp(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)), event)
            return
        }
        // Up and down moves through the tracks when they are taller than the space; otherwise it moves along the video.
        if maxDown > 0, !event.modifierFlags.contains(.command), abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            down -= event.scrollingDeltaY * step
            refresh()
            return
        }
        if event.modifierFlags.contains(.command) {
            zoom(by: exp(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)), event)
            return
        }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        offset -= delta * (event.hasPreciseScrollingDeltas ? 1 : 12)
        refresh()
    }

    /// Pinch for time, ⌘ (or ⌥) and pinch for height.
    override func magnify(with event: NSEvent) {
        let factor = 1 + Double(event.magnification)
        event.modifierFlags.isDisjoint(with: [.command, .option]) ? zoom(by: factor, event) : scaleTracks(by: factor, event)
    }

    private func scaleTracks(by factor: Double, _ event: NSEvent) {
        rowAnchor = convert(event.locationInWindow, from: nil).y
        model.scaleRows(by: factor)
    }

    private func zoom(by factor: Double, _ event: NSEvent) {
        zoomAnchor = max(labelWidth, convert(event.locationInWindow, from: nil).x)
        model.pixelsPerFrame = min(max(model.pixelsPerFrame * factor, Zoom.smallest), Zoom.largest)
    }

    // MARK: Volume line

    /// The part of a clip that shows its sound; the line runs from silent at the bottom to 200% at the top.
    private func soundArea(_ clip: Clip, _ area: NSRect) -> NSRect {
        let top = clip.kind == .audio ? (area.height >= 44 ? 20 : 3) : area.height * 0.58
        return NSRect(x: area.minX, y: area.minY + top, width: area.width, height: max(1, area.height - top - 3))
    }
    private func hasLine(_ clip: Clip, _ area: NSRect) -> Bool { soundArea(clip, area).height >= 14 && model.project.hasSound(clip) }
    private func lineY(_ level: Double, _ sound: NSRect) -> CGFloat { sound.maxY - sound.height * CGFloat(level / Clip.loudest) }
    private func lineLevel(_ y: CGFloat, _ sound: NSRect) -> Double { Double((sound.maxY - y) / sound.height) * Clip.loudest }
    private func moment(_ x: CGFloat, _ clip: Clip) -> Double { clip.moment(atFrame: Double(exactFrame(x)), fps: model.project.fps) }
    private func place(_ point: VolumePoint, _ clip: Clip, _ sound: NSRect) -> NSPoint {
        NSPoint(x: labelWidth + CGFloat(clip.frame(of: point.time, fps: model.project.fps)) * scale - offset,
                y: lineY(min(Clip.loudest, point.level * clip.volume), sound))
    }

    private enum LineHit { case point(Int), line }
    private func lineHit(_ point: NSPoint, _ found: (clip: Clip, track: TrackID, rect: NSRect)) -> LineHit? {
        guard hasLine(found.clip, found.rect) else { return nil }
        let sound = soundArea(found.clip, found.rect)
        let near = found.clip.volumePoints.enumerated().map { (i: $0.offset, place: place($0.element, found.clip, sound)) }
            .filter { $0.place.x >= found.rect.minX - 1 && $0.place.x <= found.rect.maxX + 1 }
            .map { (i: $0.i, distance: hypot($0.place.x - point.x, $0.place.y - point.y)) }.min { $0.distance < $1.distance }
        if let near, near.distance < 8 { return .point(near.i) }
        return abs(lineY(found.clip.loudness(at: moment(point.x, found.clip)), sound) - point.y) < 5 ? .line : nil
    }

    // MARK: Fade handles

    private enum FadeHandle { case pictureIn, pictureOut, soundIn, soundOut }
    private func path(_ handle: FadeHandle) -> WritableKeyPath<Clip, Int> {
        switch handle {
        case .pictureIn: return \.fadeIn
        case .pictureOut: return \.fadeOut
        case .soundIn: return \.soundFadeIn
        case .soundOut: return \.soundFadeOut
        }
    }

    /// How high a fade handle sits: just under the clip's name, or for a video's sound at the top of its waveform.
    private func fadeTop(_ clip: Clip, _ area: NSRect, sound: Bool) -> CGFloat {
        if sound && clip.kind != .audio { return soundArea(clip, area).minY + 7 }
        return area.minY + (area.height >= 38 ? 28 : 7)
    }

    /// Small dots near the top corners: over the picture for its fades, over the waveform for the sound's.
    private func handles(_ clip: Clip, _ area: NSRect) -> [(handle: FadeHandle, place: NSPoint)] {
        guard area.width >= 60, area.height >= 26 else { return [] }
        func x(_ frames: Int, _ start: Bool) -> CGFloat {
            let distance = min(area.width - 10, max(10, CGFloat(frames) * scale))
            return start ? area.minX + distance : area.maxX - distance
        }
        var result: [(FadeHandle, NSPoint)] = []
        if clip.kind == .video || clip.kind == .picture || clip.kind == .title {
            result += [(.pictureIn, NSPoint(x: x(clip.fadeIn, true), y: fadeTop(clip, area, sound: false))),
                       (.pictureOut, NSPoint(x: x(clip.fadeOut, false), y: fadeTop(clip, area, sound: false)))]
        }
        if model.project.hasSound(clip), clip.kind == .audio || soundArea(clip, area).height >= 24 {
            let y = fadeTop(clip, area, sound: true)
            result += [(.soundIn, NSPoint(x: x(clip.soundFadeIn, true), y: y)), (.soundOut, NSPoint(x: x(clip.soundFadeOut, false), y: y))]
        }
        return result
    }
    private func fadeHit(_ point: NSPoint, _ found: (clip: Clip, track: TrackID, rect: NSRect)) -> FadeHandle? {
        handles(found.clip, found.rect).first { hypot($0.place.x - point.x, $0.place.y - point.y) < 7 }?.handle
    }

    private func dragFade(_ point: NSPoint, last: Bool) {
        guard case .fade(let id, let handle, let frames, let from, let key)? = drag, let clip = model.project.clip(id) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard last || now - lastVolumeMove > 0.03 else { return }
        lastVolumeMove = now
        let inwards = handle == .pictureIn || handle == .soundIn ? point.x - from : from - point.x
        // The dot starts a little inside the corner, so a very short fade counts as none.
        let wanted = frames + Int((inwards / scale).rounded()), length = min(clip.length, max(0, wanted))
        let path = path(handle)
        model.edit(key: key) { $0.update(id) { $0[keyPath: path] = length } }
        volumeLabel = (String(format: "%.1f s", Double(length) / Double(model.project.fps)), point)
    }

    private func drawHandles(_ clip: Clip, in area: NSRect) {
        guard model.selected.contains(clip.id) || hoveredClip == clip.id else { return }
        for item in handles(clip, area) {
            let sound = item.handle == .soundIn || item.handle == .soundOut
            let dot = NSBezierPath(roundedRect: NSRect(x: item.place.x - 4, y: item.place.y - 4, width: 8, height: 8), xRadius: 2, yRadius: 2)
            (sound ? NSColor.systemMint : NSColor.white).setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.7).setStroke()
            dot.lineWidth = 1
            dot.stroke()
        }
    }

    private func dragVolume(_ point: NSPoint, last: Bool) {
        // About 30 changes a second, timed with the Mac's own clock; the final position always counts.
        let now = ProcessInfo.processInfo.systemUptime
        guard last || now - lastVolumeMove > 0.03 else { return }
        lastVolumeMove = now
        let fps = Double(model.project.fps)
        switch drag {
        case .line(let id, let original, let time, let from, let key):
            guard let track = model.project.track(of: id), let row = rows.first(where: { $0.id == track }) else { return }
            let sound = soundArea(original, row.rect)
            let changed = original.movedLine(at: time, by: lineLevel(point.y, sound) - lineLevel(from.y, sound))
            model.edit(key: key) { $0.update(id) { $0.volume = changed.volume; $0.volumePoints = changed.volumePoints } }
            show(changed.loudness(at: time), point)
        case .point(let id, let i, let key):
            guard let clip = model.project.clip(id), let track = model.project.track(of: id),
                  let row = rows.first(where: { $0.id == track }) else { return }
            let first = clip.sourceStart, end = clip.moment(atFrame: Double(clip.end), fps: model.project.fps)
            let time = min(end, max(first, moment(point.x, clip))), level = Clip.settled(lineLevel(point.y, soundArea(clip, row.rect)))
            model.edit(key: key) { $0.update(id) { $0.movePoint(i, to: time, level: level, room: clip.speed / fps) } }
            show(level, point)
        default: break
        }
    }
    private func show(_ level: Double, _ point: NSPoint) { volumeLabel = ("\(Int((level * 100).rounded()))%", point) }

    private func drawVolumeLine(_ clip: Clip, in area: NSRect, from left: CGFloat, to right: CGFloat) {
        guard hasLine(clip, area), area.width > 10 else { return }
        let sound = soundArea(clip, area), selected = model.selected.contains(clip.id)
        let places = clip.volumePoints.map { place($0, clip, sound) }.filter { $0.x >= area.minX && $0.x <= area.maxX }
        let from = max(area.minX, left), to = min(area.maxX, right)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: from, y: lineY(clip.loudness(at: moment(from, clip)), sound)))
        for place in places where place.x > from && place.x < to { line.line(to: place) }
        line.line(to: NSPoint(x: to, y: lineY(clip.loudness(at: moment(to, clip)), sound)))
        line.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(0.45).setStroke()
        line.lineWidth = 3.5
        line.stroke()
        (selected ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.9)).setStroke()
        line.lineWidth = 1.5
        line.stroke()
        for place in places {
            let dot = NSBezierPath(ovalIn: NSRect(x: place.x - 4, y: place.y - 4, width: 8, height: 8))
            (selected ? NSColor.systemYellow : NSColor.white).setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.7).setStroke()
            dot.lineWidth = 1
            dot.stroke()
        }
    }

    // MARK: Snapping

    /// Lines edges up with nearby clips and the playhead. Returns how far to move, and remembers where to draw the line.
    private func snap(_ edges: [Int], excluding id: UUID?, skippingMain: Bool = false, playhead: Bool = true) -> Int {
        snapLine = nil
        guard model.snaps, !NSEvent.modifierFlags.contains(.command) else { return 0 }
        var ignored: Set<UUID> = []
        if let id { ignored = model.selected.contains(id) ? Set(model.selected) : [id] }
        var points = model.project.snapPoints(excludingAll: ignored, skippingMain: skippingMain)
        if playhead { points.append(model.transport.playhead) }
        guard let found = Project.snap(edges, to: points, reach: Int((8 / scale).rounded(.down))) else { return 0 }
        snapLine = found.point
        return found.move
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.11, alpha: 1).setFill()
        bounds.fill()
        ThumbnailStore.shared.beginDrawing()
        let rows = rows
        for row in rows {
            NSColor(white: 0.16, alpha: 1).setFill()
            row.rect.fill()
        }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: labelWidth, y: 0, width: trackArea, height: bounds.height).clip()
        for row in rows where row.rect.maxY > rulerHeight && row.rect.minY < bounds.height {
            for clip in model.project.clips(on: row.id) {
                var dimmed = false
                if case .trim(clip.id, _, _, _)? = drag { dimmed = true }
                if case .move(let id, _, _)? = drag, moving(with: id).contains(clip.id) { dimmed = true }
                let area = rect(clip, in: row.rect)
                if area.maxX >= labelWidth && area.minX <= bounds.width { draw(clip, in: area, dimmed: dimmed) }
            }
        }
        if let main = rows.first(where: { $0.id == .main }) { drawTransitions(in: main.rect) }
        if case .trim(let id, _, _, let result)? = drag, let track = model.project.track(of: id),
           let row = rows.first(where: { $0.id == track }) {
            let area = rect(result, in: row.rect)
            draw(result, in: area, dimmed: false)
            text(String(format: "%.2f s", Double(result.length) / Double(model.project.fps)),
                 at: NSPoint(x: max(area.minX, labelWidth) + 6, y: area.maxY - 18), size: 11, colour: .systemYellow)
        }
        var target = dropTarget
        if case .move(_, _, let moving)? = drag { target = moving }
        if let target, let row = rows.first(where: { $0.id == target.track }) {
            NSColor.systemYellow.setFill()
            if target.track == .main {
                NSRect(x: x(target.frame) - 2, y: row.rect.minY - 3, width: 4, height: row.rect.height + 6).fill()
            } else {
                let area = NSRect(x: x(target.frame), y: row.rect.minY, width: max(3, CGFloat(target.length) * scale),
                                  height: row.rect.height)
                NSColor.systemYellow.withAlphaComponent(0.35).setFill()
                NSBezierPath(roundedRect: area, xRadius: 4, yRadius: 4).fill()
                if case .move(let id, _, _)? = drag, let start = model.project.clip(id)?.start {
                    for other in moving(with: id) where other != id {
                        guard let clip = model.project.clip(other), let track = model.project.track(of: other),
                              let place = rows.first(where: { $0.id == track })?.rect else { continue }
                        let ghost = NSRect(x: x(clip.start + target.frame - start), y: place.minY,
                                           width: max(3, CGFloat(clip.length) * scale), height: place.height)
                        NSBezierPath(roundedRect: ghost, xRadius: 4, yRadius: 4).fill()
                    }
                }
            }
        }
        for marker in model.project.markers where x(marker) >= labelWidth && x(marker) <= bounds.width {
            NSColor.systemOrange.withAlphaComponent(0.55).setFill()
            NSRect(x: x(marker) - 0.5, y: rulerHeight, width: 1, height: bounds.height - rulerHeight - 14).fill()
        }
        if let pointToCome {
            // A ring where the point would be, so it is plain before the click.
            let ring = NSBezierPath(ovalIn: NSRect(x: pointToCome.x - 5, y: pointToCome.y - 5, width: 10, height: 10))
            NSColor.systemYellow.withAlphaComponent(0.35).setFill()
            ring.fill()
            NSColor.systemYellow.setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
        }
        if let box {
            NSColor.white.withAlphaComponent(0.12).setFill()
            box.fill()
            NSColor.white.withAlphaComponent(0.8).setStroke()
            NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        // The ruler stays put, over any tracks scrolled up behind it.
        NSColor(white: 0.11, alpha: 1).setFill()
        NSRect(x: labelWidth, y: 0, width: trackArea, height: rulerHeight).fill()
        NSRect(x: labelWidth, y: bounds.height - 14, width: trackArea, height: 14).fill()
        drawRuler()
        for marker in model.project.markers where x(marker) >= labelWidth - 5 && x(marker) <= bounds.width + 5 {
            let shape = NSBezierPath(), place = x(marker)
            shape.move(to: NSPoint(x: place - 4.5, y: rulerHeight - 11))
            shape.line(to: NSPoint(x: place + 4.5, y: rulerHeight - 11))
            shape.line(to: NSPoint(x: place + 4.5, y: rulerHeight - 5))
            shape.line(to: NSPoint(x: place, y: rulerHeight))
            shape.line(to: NSPoint(x: place - 4.5, y: rulerHeight - 5))
            shape.close()
            NSColor.systemOrange.setFill()
            shape.fill()
        }
        if let hint, drag == nil {
            let words = hint.text + " (drag)", wide = (words as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)]).width
            let place = NSPoint(x: min(hint.at.x + 14, bounds.width - wide - 10), y: hint.at.y + 14)
            NSColor.black.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: place.x - 6, y: place.y - 3, width: wide + 12, height: 20), xRadius: 5, yRadius: 5).fill()
            text(words, at: place, size: 11, colour: .white)
        }
        if let volumeLabel {
            let place = NSPoint(x: volumeLabel.at.x + 12, y: max(rulerHeight, volumeLabel.at.y - 24))
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: NSRect(x: place.x - 5, y: place.y - 2, width: 44, height: 18), xRadius: 4, yRadius: 4).fill()
            text(volumeLabel.text, at: place, size: 11, colour: .white)
        }
        if let snapLine {
            NSColor.systemYellow.setFill()
            NSRect(x: x(snapLine) - 0.5, y: rulerHeight, width: 1, height: bounds.height - rulerHeight - 14).fill()
        }
        if model.project.isEmpty, let main = rows.first(where: { $0.id == .main }) {
            text("Drag video, pictures or music here", at: NSPoint(x: labelWidth + 16, y: main.rect.midY - 8), size: 13,
                 colour: .secondaryLabelColor)
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(white: 0.13, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: labelWidth - 1, height: bounds.height).fill()
        for row in rows {
            let slim = isSlim(row.id)
            // In the middle of the part that can be seen, so a tall track always shows its name.
            let top = max(row.rect.minY, rulerHeight), bottom = min(row.rect.maxY, bounds.height - 14)
            guard bottom - top > 8 else { continue }
            text(label(row.id), at: NSPoint(x: 10, y: (top + bottom) / 2 - (slim ? 6 : 7)), size: slim ? 9 : 11,
                 colour: slim ? .tertiaryLabelColor : .secondaryLabelColor)
            if !slim {
                NSColor(white: 0.3, alpha: 1).setFill()
                NSRect(x: labelWidth - 26, y: row.rect.maxY + 1, width: 18, height: 2).fill()
            }
        }
        NSColor(white: 0.13, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: labelWidth - 1, height: rulerHeight).fill()
    }

    private func drawRuler() {
        let fps = model.project.fps
        // The smallest tidy step that leaves room for the labels.
        let steps = [1, 5, fps, 2 * fps, 5 * fps, 10 * fps, 30 * fps, 60 * fps, 300 * fps, 600 * fps, 1800 * fps, 3600 * fps]
        let step = steps.first { CGFloat($0) * scale >= 74 } ?? 3600 * fps
        let last = frame(at: bounds.width)
        var mark = frame(at: labelWidth) / step * step
        while mark <= last {
            NSColor(white: 0.4, alpha: 1).setFill()
            NSRect(x: x(mark), y: 12, width: 1, height: 12).fill()
            text(timecode(mark, fps: fps), at: NSPoint(x: x(mark) + 4, y: 6), size: 10, colour: .secondaryLabelColor)
            mark += step
        }
        guard scale >= 8 else { return }
        NSColor(white: 0.3, alpha: 1).setFill()
        for frame in frame(at: labelWidth)...max(last, frame(at: labelWidth)) {
            NSRect(x: x(frame), y: 20, width: 1, height: 4).fill()
        }
    }

    private func draw(_ clip: Clip, in area: NSRect, dimmed: Bool) {
        let missing = clip.mediaID != nil && model.missingMedia.contains(clip.mediaID ?? UUID())
        let colour: NSColor
        switch clip.kind {
        case .video: colour = NSColor(red: 0.16, green: 0.39, blue: 0.72, alpha: 1)
        case .picture: colour = NSColor(red: 0.47, green: 0.32, blue: 0.68, alpha: 1)
        case .audio: colour = NSColor(red: 0.18, green: 0.53, blue: 0.35, alpha: 1)
        case .title: colour = NSColor(red: 0.72, green: 0.42, blue: 0.12, alpha: 1)
        case .blank: colour = NSColor(white: 0.04, alpha: 1)
        }
        let selected = model.selected.contains(clip.id) || clip.id == effectTarget?.id
        // Shapes are cut to the visible part, so very long clips stay quick to draw at high zoom.
        let left = max(area.minX, labelWidth - 20), right = min(area.maxX, bounds.width + 20)
        guard right > left else { return }
        let shape = NSRect(x: left, y: area.minY, width: right - left, height: area.height).insetBy(dx: 0.5, dy: 1)
        let path = NSBezierPath(roundedRect: shape, xRadius: 4, yRadius: 4)
        (missing ? NSColor(red: 0.5, green: 0.15, blue: 0.15, alpha: 1) : colour)
            .withAlphaComponent(dimmed ? 0.35 : 1).setFill()
        path.fill()
        let hasStrip = !missing && drawThumbnails(clip, in: area, from: shape.minX, to: shape.maxX, clippedTo: path, dimmed: dimmed)
        (selected ? NSColor.systemYellow : NSColor(white: 1, alpha: 0.25)).setStroke()
        path.lineWidth = selected ? 2 : 1
        path.stroke()
        if !missing { drawWaveform(clip, in: area, from: shape.minX, to: shape.maxX, dimmed: dimmed) }
        drawFades(clip, in: area.insetBy(dx: 0, dy: 1), clippedTo: path)
        if !missing && !dimmed { drawVolumeLine(clip, in: area, from: shape.minX, to: shape.maxX) }
        defer { if !dimmed { drawHandles(clip, in: area) } }
        guard shape.width > 26 else { return }
        var title = missing ? "Missing: " + clip.name : clip.displayName
        if clip.layout == .pictureInPicture { title += " (picture in picture)" }
        if let movement = clip.movement { title += " · " + movement.label.lowercased() }
        if clip.crop != nil { title += " · cropped" }
        if clip.fills { title += " · fills frame" }
        if clip.blursBehind { title += " · blurred background" }
        if clip.speed != 1 { title += String(format: " · %g×", clip.speed) }
        if clip.volume == 0 { title += " · muted" }
        if clip.lowers { title += " · lowers for speech" }
        if clip.greenScreen != nil { title += " · green screen" }
        if clip.audioDetached { title += " (no sound)" }
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        if hasStrip {
            NSColor.black.withAlphaComponent(0.5).setFill()
            NSRect(x: shape.minX, y: shape.minY, width: shape.width, height: 20).fill()
        }
        guard shape.height >= 18 else { NSGraphicsContext.restoreGraphicsState(); return }
        // Very short tracks have no room below the name, so there it starts after the handle.
        var nameX = max(shape.minX, labelWidth) + 7
        if area.height < 38, let first = handles(clip, area).first?.place.x { nameX = max(nameX, first + 8) }
        text(title, at: NSPoint(x: nameX, y: shape.minY + 4), size: 11,
             colour: NSColor.white.withAlphaComponent(dimmed ? 0.5 : 0.95))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A strip of small pictures along the clip. Returns false if there are none yet.
    private func drawThumbnails(_ clip: Clip, in area: NSRect, from left: CGFloat, to right: CGFloat, clippedTo path: NSBezierPath,
                                dimmed: Bool) -> Bool {
        guard clip.kind == .video || clip.kind == .picture, let item = model.project.mediaItem(clip.mediaID),
              let context = NSGraphicsContext.current?.cgContext else { return false }
        let store = ThumbnailStore.shared, fps = Double(model.project.fps)
        func cropped(_ image: CGImage) -> CGImage {
            let image = image.turned(clip.turns)
            guard let crop = clip.crop else { return image }
            let w = Double(image.width), h = Double(image.height)
            return image.cropping(to: CGRect(x: crop.x * w, y: crop.y * h, width: crop.width * w, height: crop.height * h)) ?? image
        }
        // Any picture from the file gives the shape of the tiles.
        guard let sample = store.image(item, at: clip.sourceStart, step: 1024).map(cropped) else { return false }
        let width = max(8, area.height * CGFloat(sample.width) / CGFloat(max(1, sample.height)))
        // Times are rounded to 1/4, 1/2, 1, 2, 4… seconds, so zooming reuses pictures that are already made.
        let step = max(0.25, pow(2, (log2(Double(width / scale) / fps * clip.speed)).rounded(.up)))
        context.saveGState()
        defer { context.restoreGState() }
        path.addClip()
        context.interpolationQuality = .low
        context.setAlpha(dimmed ? 0.35 : 1)
        var i = max(0, ((left - area.minX) / width).rounded(.down))
        while area.minX + i * width < right {
            let x = area.minX + i * width
            let seconds = clip.sourceStart + Double((x - area.minX) / scale) / fps * clip.speed
            if let image = store.image(item, at: seconds, step: step) {
                context.saveGState()
                context.translateBy(x: x, y: area.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(cropped(image), in: CGRect(x: 0, y: 0, width: width, height: area.height))
                context.restoreGState()
            }
            i += 1
        }
        // Darker behind the waveform, so the sound stays easy to see.
        if model.project.hasSound(clip) {
            context.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            context.fill(CGRect(x: left, y: area.maxY - area.height * 0.42, width: right - left, height: area.height * 0.42))
        }
        return true
    }

    /// The sound of a clip: most of the height on audio tracks, the lower part of video clips.
    private func drawWaveform(_ clip: Clip, in area: NSRect, from left: CGFloat, to right: CGFloat, dimmed: Bool) {
        guard model.project.hasSound(clip), let item = model.project.mediaItem(clip.mediaID),
              let wave = WaveformStore.shared.waveform(item.url) else { return }
        let height = soundArea(clip, area).height
        let base = area.maxY - 3
        let fps = Double(model.project.fps)
        let fade = Clip.fitted(clip.soundFadeIn, clip.soundFadeOut, length: clip.length)
        let path = CGMutablePath()
        for x in stride(from: max(left, labelWidth).rounded(.down), to: min(right, bounds.width), by: 1) {
            let first = Double((x - area.minX) / scale), last = Double((x + 1 - area.minX) / scale)
            guard first >= 0, first < Double(clip.length) else { continue }
            var level = wave.peak(from: clip.sourceStart + first / fps * clip.speed, to: clip.sourceStart + last / fps * clip.speed)
            level = min(1, level * clip.loudness(at: clip.sourceStart + first / fps * clip.speed))
            if fade.in > 0 { level *= min(1, first / Double(fade.in)) }
            if fade.out > 0 { level *= min(1, max(0, (Double(clip.length) - first) / Double(fade.out))) }
            // Quiet sounds are lifted a little so speech is easy to see.
            let bar = max(1, CGFloat(pow(level, 0.7)) * height)
            path.addRect(CGRect(x: x, y: base - bar, width: 1, height: bar))
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.addPath(path)
        context.setFillColor(NSColor.white.withAlphaComponent(dimmed ? 0.15 : 0.42).cgColor)
        context.fillPath()
    }

    /// A marked box with a bow tie where two clips overlap.
    private func drawTransitions(in row: NSRect) {
        for (clip, overlap) in zip(model.project.clips(on: .main), model.project.overlaps) where overlap > 0 {
            let area = NSRect(x: x(clip.start), y: row.minY + 1, width: max(4, CGFloat(overlap) * scale), height: row.height - 2)
            guard area.maxX >= labelWidth, area.minX <= bounds.width else { continue }
            NSColor(red: 0.9, green: 0.5, blue: 0.2, alpha: 0.55).setFill()
            area.fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let outline = NSBezierPath(rect: area.insetBy(dx: 0.5, dy: 0.5))
            outline.stroke()
            guard area.width >= 14 else { continue }
            let w = min(area.width * 0.6, 18) / 2, h: CGFloat = 6
            let tie = NSBezierPath()
            tie.move(to: NSPoint(x: area.midX - w, y: area.midY - h))
            tie.line(to: NSPoint(x: area.midX + w, y: area.midY + h))
            tie.line(to: NSPoint(x: area.midX + w, y: area.midY - h))
            tie.line(to: NSPoint(x: area.midX - w, y: area.midY + h))
            tie.close()
            NSColor.white.setFill()
            tie.fill()
        }
    }

    /// Dark corners show picture fades; light lines along the bottom show sound fades.
    private func drawFades(_ clip: Clip, in area: NSRect, clippedTo path: NSBezierPath) {
        guard clip.fadeIn + clip.fadeOut + clip.soundFadeIn + clip.soundFadeOut > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        path.addClip()
        func points(_ list: [(CGFloat, CGFloat)], close: Bool) -> NSBezierPath {
            let shape = NSBezierPath()
            for (i, point) in list.enumerated() {
                let place = NSPoint(x: point.0, y: point.1)
                i == 0 ? shape.move(to: place) : shape.line(to: place)
            }
            if close { shape.close() }
            return shape
        }
        let picture = Clip.fitted(clip.fadeIn, clip.fadeOut, length: clip.length), bend = min(area.maxY, fadeTop(clip, area, sound: false))
        NSColor.black.withAlphaComponent(0.6).setFill()
        if picture.in > 0 {
            let end = area.minX + CGFloat(picture.in) * scale      // the slope starts at the handle
            points([(area.minX, area.minY), (end, area.minY), (end, bend), (area.minX, area.maxY)], close: true).fill()
        }
        if picture.out > 0 {
            let end = area.maxX - CGFloat(picture.out) * scale
            points([(area.maxX, area.minY), (end, area.minY), (end, bend), (area.maxX, area.maxY)], close: true).fill()
        }
        let sound = Clip.fitted(clip.soundFadeIn, clip.soundFadeOut, length: clip.length)
        let high = min(area.maxY - 8, fadeTop(clip, area, sound: true)), low = area.maxY - 1
        NSColor.systemMint.setStroke()
        for line in [sound.in > 0 ? points([(area.minX, low), (area.minX + CGFloat(sound.in) * scale, high)], close: false) : nil,
                     sound.out > 0 ? points([(area.maxX - CGFloat(sound.out) * scale, high), (area.maxX, low)], close: false) : nil] {
            line?.lineWidth = 2
            line?.stroke()
        }
    }

    private func text(_ string: String, at point: NSPoint, size: CGFloat, colour: NSColor) {
        (string as NSString).draw(at: point, withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium), .foregroundColor: colour])
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    enum Pointer { case arrow, upDown, leftRight, hand, addPoint, removePoint }

    override func mouseMoved(with event: NSEvent) {
        updatePointer(convert(event.locationInWindow, from: nil), command: event.modifierFlags.contains(.command))
    }
    override func mouseExited(with event: NSEvent) {
        pointer = .arrow
        NSCursor.arrow.set()
        if pointToCome != nil || hoveredClip != nil || hint != nil { pointToCome = nil; hoveredClip = nil; hint = nil; needsDisplay = true }
    }

    /// Shows what a click would do here, including while ⌘ is held.
    func updatePointer(_ point: NSPoint, command: Bool) {
        let found = hit(point), before = (hoveredClip, pointToCome, hint?.text)
        hint = nil
        hoveredClip = found?.clip.id
        pointToCome = nil
        pointer = .arrow
        if rowEdge(point) != nil { pointer = .upDown }
        else if let found {
            if !command, let handle = fadeHit(point, found) {
                pointer = .hand
                let name: String
                switch handle {
                case .pictureIn: name = "Picture fade in"
                case .pictureOut: name = "Picture fade out"
                case .soundIn: name = "Sound fade in"
                case .soundOut: name = "Sound fade out"
                }
                hint = (name, point)
            }
            else if let line = lineHit(point, found) {
                switch line {
                case .point: pointer = command ? .removePoint : .hand
                case .line:
                    pointer = command ? .addPoint : .upDown
                    if command {
                        pointToCome = NSPoint(x: point.x, y: lineY(found.clip.loudness(at: moment(point.x, found.clip)), soundArea(found.clip, found.rect)))
                    }
                }
            } else if edge(point, found.rect) != nil { pointer = .leftRight }
        }
        switch pointer {
        case .arrow: NSCursor.arrow.set()
        case .upDown: NSCursor.resizeUpDown.set()
        case .leftRight: NSCursor.resizeLeftRight.set()
        case .hand: NSCursor.pointingHand.set()
        case .addPoint: TimelineNSView.addCursor.set()
        case .removePoint: TimelineNSView.removeCursor.set()
        }
        if before.0 != hoveredClip || before.1 != pointToCome || before.2 != hint?.text { needsDisplay = true }
    }

    private static let addCursor = badge(plus: true), removeCursor = badge(plus: false)

    /// A yellow dot with a plus or minus; its middle is where the click lands.
    private static func badge(plus: Bool) -> NSCursor {
        let image = NSImage(size: NSSize(width: 26, height: 26), flipped: false) { area in
            let dot = NSBezierPath(ovalIn: area.insetBy(dx: 3, dy: 3))
            (plus ? NSColor.systemYellow : NSColor.systemRed).setFill()
            dot.fill()
            NSColor.black.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
            (plus ? NSColor.black : NSColor.white).setFill()
            NSRect(x: 7.5, y: 11.75, width: 11, height: 2.5).fill()
            if plus { NSRect(x: 11.75, y: 7.5, width: 2.5, height: 11).fill() }
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 13, y: 13))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        guard window != nil else { return }
        // Pressing or letting go of ⌘ must change the pointer at once, without moving the mouse.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.drag == nil, let window = self.window, window.isKeyWindow else { return }
                let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if self.bounds.contains(point) { self.updatePointer(point, command: event.modifierFlags.contains(.command)) }
            }
            return event
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        model.backToTimeline()
        let point = convert(event.locationInWindow, from: nil)
        guard point.x >= labelWidth else {
            if let track = rowEdge(point), let row = rows.first(where: { $0.id == track }) {
                if event.clickCount == 2 {
                    heights = TimelineNSView.usualHeights
                    UserDefaults.standard.removeObject(forKey: "rowHeights")
                    needsDisplay = true
                } else { drag = .resize(track, from: point.y, height: row.rect.height) }
            }
            return
        }
        if let found = hit(point) {
            if let handle = fadeHit(point, found), !event.modifierFlags.contains(.command) {
                if !model.selected.contains(found.clip.id) { model.selection = found.clip.id }
                lastVolumeMove = 0
                drag = .fade(found.clip.id, handle, frames: found.clip[keyPath: path(handle)], from: point.x, key: "drag \(UUID())")
                needsDisplay = true
                return
            }
            pointToCome = nil
            // The volume line comes next: ⌘-click on it adds a point, and on a point takes it away.
            if let line = lineHit(point, found) {
                let id = found.clip.id, key = "drag \(UUID())"
                if !model.selected.contains(id) { model.selection = id }
                lastVolumeMove = 0
                switch line {
                case .point(let i):
                    if event.modifierFlags.contains(.command) { model.removePoint(i, of: id) } else { drag = .point(id, i, key: key) }
                case .line:
                    let time = moment(point.x, found.clip)
                    if event.modifierFlags.contains(.command) {
                        var added = 0
                        model.edit(key: key) { $0.update(id) { added = $0.addPoint(at: time) } }
                        drag = .point(id, added, key: key)
                    } else { drag = .line(id, original: found.clip, at: time, from: point, key: key) }
                }
                needsDisplay = true
                return
            }
            if event.modifierFlags.contains(.command) {
                model.toggleSelection(found.clip.id)
                needsDisplay = true
                return
            }
            let edge = edge(point, found.rect)
            // Pressing one of several selected clips keeps them all, ready to drag together.
            if edge != nil || !model.selected.contains(found.clip.id) { model.selection = found.clip.id }
            if let edge {
                model.pause()
                drag = .trim(found.clip.id, edge, startX: point.x, result: found.clip)
            } else {
                drag = .press(found.clip.id, startX: point.x, grab: frame(at: point.x) - found.clip.start)
            }
        } else {
            if point.y > rulerHeight {
                // Empty space among the tracks: a drag draws a box round clips, a click moves the playhead.
                let kept = event.modifierFlags.contains(.command) ? model.selected : []
                model.select(kept)
                drag = .box(from: NSPoint(x: point.x + offset, y: point.y + down), kept: kept)
            } else {
                drag = .skim
                model.movePlayhead(to: frame(at: point.x))
            }
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if point.x > bounds.width - 12 { offset += 14; refresh() }
        if point.x < labelWidth + 12 { offset -= 14; refresh() }
        if case .move? = drag {
            if point.y > bounds.height - 24 { down += 10; refresh() }
            if point.y < rulerHeight + 10 { down -= 10; refresh() }
        }
        switch drag {
        case .skim:
            let wanted = frame(at: point.x)
            model.scrub(to: wanted + snap([wanted], excluding: nil, playhead: false))
        case .trim(let id, let edge, let startX, _):
            guard let original = model.project.clip(id) else { return }
            var delta = Int(((point.x - startX) / scale).rounded())
            // Trimming a main clip moves the main clips after it, so only other tracks and the playhead count.
            delta += snap([(edge == .left ? original.start : original.end) + delta], excluding: id,
                          skippingMain: model.project.track(of: id) == .main)
            guard let result = model.project.trimmed(id, edge: edge, by: delta) else { return }
            if snapLine != (edge == .left ? result.start : result.end) { snapLine = nil }
            drag = .trim(id, edge, startX: startX, result: result)
            // Show the frame at the new edge where the preview already contains it.
            let shown = edge == .left ? max(result.start, original.start) : min(result.end, original.end) - 1
            model.seek(to: shown)
        case .press(let id, let startX, let grab):
            if abs(point.x - startX) > 4 { drag = .move(id, grab: grab, target: moveTarget(id, grab, point)) }
        case .move(let id, let grab, _):
            drag = .move(id, grab: grab, target: moveTarget(id, grab, point))
        case .line(let id, let original, _, let from, _):
            let across = abs(point.x - from.x), up = abs(point.y - from.y)
            if volumeLabel == nil {
                guard max(across, up) > 4 else { return }
                // Pulled sideways: the clip itself is meant, not its volume.
                if across > up * 2 { drag = .press(id, startX: from.x, grab: frame(at: from.x) - original.start); return }
            }
            dragVolume(point, last: false)
        case .point: dragVolume(point, last: false)
        case .fade(_, _, _, let from, _):
            if volumeLabel != nil || abs(point.x - from) > 2 { dragFade(point, last: false) }
        case .box(let from, let kept):
            let start = NSPoint(x: from.x - offset, y: from.y - down)
            guard box != nil || hypot(point.x - start.x, point.y - start.y) > 4 else { return }
            let area = NSRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
            box = area
            var found: [UUID] = []
            for row in rows where row.rect.maxY >= area.minY && row.rect.minY <= area.maxY {
                found += model.project.clips(on: row.id).filter { rect($0, in: row.rect).intersects(area) }.map(\.id)
            }
            let chosen = kept + found.filter { !kept.contains($0) }
            if chosen != model.selected { model.select(chosen) }
        case .resize(let track, let from, let height): setHeight(height + point.y - from, of: track)
        case nil: break
        }
        needsDisplay = true
    }

    /// The clips that move when this one is dragged: the selected ones on the main track, or those on all other tracks.
    private func moving(with id: UUID) -> Set<UUID> {
        guard model.selected.contains(id) else { return [id] }
        let onMain = model.project.track(of: id) == .main
        return Set(model.selected.filter { (model.project.track(of: $0) == .main) == onMain })
    }

    private func moveTarget(_ id: UUID, _ grab: Int, _ point: NSPoint) -> DropTarget? {
        guard let clip = model.project.clip(id), let from = model.project.track(of: id) else { return nil }
        let row = rows.first { point.y >= $0.rect.minY - gap && point.y <= $0.rect.maxY }?.id ?? from
        let track = row.accepts(clipsFrom: from) ? row : from
        let group = moving(with: id)
        if group.count > 1, from != .main {
            // Several clips keep their tracks and distances; only the time changes.
            var wanted = Int(exactFrame(point.x).rounded()) - grab - clip.start
            wanted += snap([clip.start + wanted, clip.end + wanted], excluding: id)
            let shift = model.project.possibleShift(group, wanted: wanted)
            if shift != wanted { snapLine = nil }
            return DropTarget(track: from, frame: clip.start + shift, length: clip.length)
        }
        if group.count > 1 {
            return target(.main, start: 0, pointer: frame(at: point.x), length: clip.length, excluding: id)
        }
        return target(track, start: Int(exactFrame(point.x).rounded()) - grab, pointer: frame(at: point.x),
                      length: clip.length, excluding: id)
    }

    private func target(_ track: TrackID, start: Int, pointer: Int, length: Int, excluding id: UUID?) -> DropTarget {
        guard track == .main else {
            let lined = start + snap([start, start + length], excluding: id)
            let place = model.project.freeStart(near: lined, length: length, on: track, excluding: id)
            if place != lined { snapLine = nil }
            return DropTarget(track: track, frame: place, length: length)
        }
        snapLine = nil
        let joins = model.project.joins
        return DropTarget(track: .main, frame: joins.min { abs($0 - pointer) < abs($1 - pointer) } ?? 0, length: length)
    }

    override func mouseUp(with event: NSEvent) {
        // Only if it was really dragged; a plain click on the line or a point changes nothing.
        if case .fade? = drag { if volumeLabel != nil { dragFade(convert(event.locationInWindow, from: nil), last: true) } }
        else if volumeLabel != nil { dragVolume(convert(event.locationInWindow, from: nil), last: true) }
        else if case .line? = drag { model.movePlayhead(to: frame(at: convert(event.locationInWindow, from: nil).x)) }
        if case .box? = drag, box == nil { model.movePlayhead(to: frame(at: convert(event.locationInWindow, from: nil).x)) }
        box = nil
        volumeLabel = nil
        let finished = drag
        drag = nil
        snapLine = nil
        switch finished {
        case .trim(let id, let edge, _, let result):
            guard let original = model.project.clip(id) else { break }
            let delta = edge == .left ? original.length - result.length : result.length - original.length
            model.edit { $0.trim(id, edge: edge, by: delta) }
        case .press(let id, _, _):
            model.selection = id
            model.movePlayhead(to: frame(at: convert(event.locationInWindow, from: nil).x))
        case .move(let id, _, let target?):
            let group = moving(with: id)
            if target.track == .main, model.project.track(of: id) == .main {
                let join = model.project.joins.firstIndex(of: target.frame) ?? model.project.main.count
                model.edit { $0.moveMain(group, toJoin: join) }
            } else if group.count > 1, let start = model.project.clip(id)?.start {
                model.edit { $0.shift(group, by: target.frame - start) }
            } else {
                model.edit { $0.move(id, to: target.track, near: target.frame) }
            }
        default: break
        }
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        model.backToTimeline()
        let point = convert(event.locationInWindow, from: nil)
        if point.y <= rulerHeight, point.x >= labelWidth { return rulerMenu(point) }
        guard let found = hit(point) else { return nil }
        if let line = lineHit(point, found) {
            // Right-clicking the line offers only what concerns the line.
            let model = model, id = found.clip.id, time = moment(point.x, found.clip), menu = NSMenu()
            model.selection = id
            needsDisplay = true
            if case .point(let i) = line { menu.addItem(ActionMenuItem("Remove This Point") { model.removePoint(i, of: id) }) }
            else { menu.addItem(ActionMenuItem("Add Volume Point") { model.edit { $0.update(id) { _ = $0.addPoint(at: time) } } }) }
            if !found.clip.volumePoints.isEmpty { menu.addItem(ActionMenuItem("Remove All Volume Points") { model.removeAllPoints() }) }
            return menu
        }
        window?.makeFirstResponder(self)
        // Right-clicking one of several selected clips keeps them all.
        if !model.selected.contains(found.clip.id) { model.selection = found.clip.id }
        needsDisplay = true
        return clipMenu(found.clip)
    }

    @objc func copy(_ sender: Any?) { model.copySelection() }
    @objc func cut(_ sender: Any?) { model.cutSelection() }
    @objc func paste(_ sender: Any?) { model.paste(); needsDisplay = true }

    override func selectAll(_ sender: Any?) { model.selectAll(); needsDisplay = true }

    private func rulerMenu(_ point: NSPoint) -> NSMenu {
        let model = model, menu = NSMenu()
        if let near = model.project.markers.min(by: { abs(x($0) - point.x) < abs(x($1) - point.x) }), abs(x(near) - point.x) < 8 {
            menu.addItem(ActionMenuItem("Remove Marker") { model.edit { $0.toggleMarker(at: near) } })
        } else {
            let frame = frame(at: point.x)
            menu.addItem(ActionMenuItem("Add Marker Here") { model.edit { if !$0.markers.contains(frame) { $0.toggleMarker(at: frame) } } })
        }
        if !model.project.markers.isEmpty { menu.addItem(ActionMenuItem("Remove All Markers") { model.edit { $0.markers = [] } }) }
        return menu
    }

    /// Everything that can be done to a clip, or to all selected clips; what does not suit this sort of clip is left out.
    func clipMenu(_ clip: Clip) -> NSMenu {
        let model = model, project = model.project, id = clip.id
        let several = model.selected.count > 1 && model.selected.contains(id)
        let menu = NSMenu()
        menu.autoenablesItems = false

        func add(_ title: String, to menu: NSMenu, enabled: Bool = true, ticked: Bool = false, _ action: @escaping () -> Void) {
            let item = ActionMenuItem(title, action)
            item.isEnabled = enabled
            item.state = ticked ? .on : .off
            menu.addItem(item)
        }
        func submenu(_ title: String, enabled: Bool = true) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let inner = NSMenu()
            inner.autoenablesItems = false
            item.submenu = inner
            item.isEnabled = enabled
            menu.addItem(item)
            return inner
        }
        func effects(_ title: String, _ list: [Effect]) {
            let usable = list.filter { effect in several ? model.selected.contains { project.canApply(effect, to: $0) } : project.canApply(effect, to: id) }
            guard !usable.isEmpty else { return }
            let inner = submenu(title)
            for effect in usable {
                add(effect.label, to: inner, ticked: !several && project.has(effect, on: clip)) {
                    several ? model.applyToSelection(effect) : model.apply(effect, to: id)
                }
            }
        }

        add("Cut at Playhead", to: menu) { model.cutAtPlayhead() }
        if model.canCrop { add("Crop…", to: menu, ticked: clip.crop != nil) { model.startCrop() } }
        if model.canFill, clip.kind == .video || clip.kind == .picture {
            add("Fill Frame", to: menu, ticked: model.isFilling) { model.toggleFill() }
        }
        if model.canBlur, clip.kind == .video || clip.kind == .picture {
            add("Blurred Background", to: menu, ticked: model.isBlurring) { model.toggleBlur() }
        }
        if clip.kind == .video { add("Freeze Frame at Playhead", to: menu) { model.freezeFrame() } }
        if model.canSplitAudio { add("Split Audio from Video", to: menu) { model.splitAudio() } }
        menu.addItem(.separator())

        if several {
            effects("Transitions", Effect.transitions)
        } else if project.track(of: id) == .main {
            for (title, atStart) in [("Transition to Next Clip", false), ("Transition from Previous Clip", true)] {
                let possible = project.canApply(.dissolve, to: id, atStart: atStart)
                let inner = submenu(title, enabled: possible)
                guard possible else { continue }
                let incoming = atStart ? id : project.clipAfter(id)
                let current = project.clip(incoming)?.transition?.kind
                for effect in Effect.transitions {
                    add(effect.label, to: inner, ticked: current != nil && effect.transition == current) {
                        model.apply(effect, to: id, atStart: atStart)
                    }
                }
                if let incoming, current != nil {
                    inner.addItem(.separator())
                    add("Remove Transition", to: inner) { model.edit { $0.update(incoming) { $0.transition = nil } } }
                }
            }
        }
        effects("Fades and Slides", Effect.inOut)
        effects("Picture Movement", Effect.movements)
        effects("Sound Fades", Effect.sound)
        if clip.kind == .video || clip.kind == .audio {
            let speeds = submenu("Speed")
            for speed in AppModel.speeds {
                add(AppModel.speedLabel(speed), to: speeds, ticked: clip.speed == speed) { model.setSpeed(speed) }
            }
        }
        if project.hasSound(clip) {
            let volumes = submenu("Volume")
            for (name, volume) in [("Mute", 0.0), ("25%", 0.25), ("50%", 0.5), ("100%", 1), ("150%", 1.5), ("200%", 2)] {
                add(name, to: volumes, ticked: clip.volume == volume) { model.adjust { $0.volume = volume } }
            }
            if clip.volumePoints.isEmpty == false { add("Remove All Volume Points", to: menu) { model.removeAllPoints() } }
            add("Even Out Volume", to: menu) { model.evenOutVolume() }
            add("Lower When Someone Speaks", to: menu, ticked: clip.lowers) {
                let on = !clip.lowers
                model.adjust { if model.project.hasSound($0) { $0.lowers = on } }
            }
        }
        if clip.kind == .video || clip.kind == .picture {
            add("Rotate", to: menu) { model.turnSelection() }
            add("Colours, Speed and Volume…", to: menu) { model.panelTab = .adjust; model.showsEffects = true }
        } else if clip.kind == .audio {
            add("Speed and Volume…", to: menu) { model.panelTab = .adjust; model.showsEffects = true }
        }
        if several ? model.selected.contains(where: project.hasEffects) : project.hasEffects(id) {
            add("Remove All Effects", to: menu) { several ? model.removeEffectsFromSelection() : model.edit { $0.removeEffects(id) } }
        }
        if project.track(of: id) != .main {
            add("Follow the Video", to: menu, ticked: model.isFollowing) { model.toggleFollowing() }
        }
        menu.addItem(.separator())
        add("Copy", to: menu) { model.copySelection() }
        if model.canPaste {
            // The same command as Edit > Paste.
            let item = NSMenuItem(title: "Paste at Playhead", action: #selector(paste(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add(several ? "Delete \(model.selected.count) Clips" : "Delete", to: menu) { model.deleteSelection() }
        return menu
    }

    // MARK: Drops from the library and Finder

    private func effect(_ info: NSDraggingInfo) -> Effect? {
        guard let string = info.draggingPasteboard.string(forType: .string), string.hasPrefix(Self.effectPrefix) else { return nil }
        return Effect(rawValue: String(string.dropFirst(Self.effectPrefix.count)))
    }

    /// Finds where a dragged effect would land: titles on their track, fades on the clip under the pointer.
    private func aim(_ effect: Effect, at point: NSPoint) {
        dropTarget = nil
        effectTarget = nil
        if effect.titlePosition != nil {
            let start = frame(at: max(labelWidth, point.x))
            dropTarget = target(.titles, start: start, pointer: start, length: model.project.fps * 4, excluding: nil)
        } else if let found = hit(point) {
            let atStart = point.x < found.rect.midX
            if model.project.canApply(effect, to: found.clip.id, atStart: atStart) { effectTarget = (found.clip.id, atStart) }
        }
    }

    private func libraryItems(_ info: NSDraggingInfo) -> [MediaItem] {
        guard let string = info.draggingPasteboard.string(forType: .string), string.hasPrefix(Self.dragPrefix) else { return [] }
        let ids = string.dropFirst(Self.dragPrefix.count).split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        return ids.compactMap { id in model.library.first { $0.id == id } }
    }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private func target(for info: NSDraggingInfo) -> DropTarget? {
        let point = convert(info.draggingLocation, from: nil)
        let items = libraryItems(info)
        let files = items.isEmpty ? files(info) : []
        guard !items.isEmpty || !files.isEmpty else { return nil }
        let isAudio = items.first.map { $0.kind == .audio }
            ?? files.first.flatMap { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) } ?? false
        let row = rows.first { point.y <= $0.rect.maxY }?.id ?? .main
        let track: TrackID = isAudio ? (row.isAudio ? row : .audio(0)) : (row == .extra ? .extra : .main)
        let length = items.first.map { model.project.newClip(for: $0).length } ?? model.project.fps * 4
        let start = frame(at: max(labelWidth, point.x))
        return target(track, start: start, pointer: start, length: length, excluding: nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if let effect = effect(sender) {
            aim(effect, at: convert(sender.draggingLocation, from: nil))
        } else {
            dropTarget = target(for: sender)
        }
        needsDisplay = true
        return dropTarget == nil && effectTarget == nil ? [] : .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { snapLine = nil; dropTarget = nil; effectTarget = nil; needsDisplay = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropTarget = nil; effectTarget = nil; snapLine = nil; needsDisplay = true }
        if let effect = effect(sender) {
            aim(effect, at: convert(sender.draggingLocation, from: nil))
            if let dropTarget { model.addTitle(effect, at: dropTarget.frame) }
            else if let effectTarget { model.apply(effect, to: effectTarget.id, atStart: effectTarget.atStart) }
            return dropTarget != nil || effectTarget != nil
        }
        guard let target = target(for: sender) else { return false }
        let items = libraryItems(sender)
        if items.isEmpty {
            let urls = files(sender)
            Task { @MainActor in
                let imported = await model.importFiles(urls)
                model.addToTimeline(imported, track: target.track, at: target.frame)
            }
        } else {
            model.addToTimeline(items, track: target.track, at: target.frame)
        }
        return true
    }
}

/// A menu item that runs a block.
final class ActionMenuItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func chosen() { run() }
}

enum Zoom {
    static let smallest = 0.002
    static let largest = 60.0      // points per frame: single frames are easy to see
    static let lowest = 0.6        // track height, compared with fitting them all in
    static let tallest = 6.0
}
