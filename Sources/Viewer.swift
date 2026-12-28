import AppKit
import Combine

extension Layer {
    /// Where the item sits in the frame when no slide or movement is shifting it, measured from the bottom left.
    func restingBox(in frame: CGSize) -> CGRect? {
        let item: Drawing
        switch source {
        case .title(let title):
            guard let drawn = Renderer.shared.title(title, frame: frame) else { return nil }
            item = drawn
            return CGRect(origin: .zero, size: item.size).applying(item.transform)
        case .picture(let url):
            guard let picture = Renderer.shared.picture(url, maxPixels: 1280) else { return nil }
            item = Drawing(content: .picture(picture), transform: .identity)
        case .track(_, let transform, let natural):
            // Same turning as when drawing; the size alone is enough here.
            let turn = CGAffineTransform(a: transform.a, b: -transform.b, c: -transform.c, d: transform.d, tx: 0, ty: 0)
            item = Drawing(content: .empty(natural), transform: turn)
        }
        let placed = placed(item, in: frame, at: clip.start)
        return placed.window ?? CGRect(origin: .zero, size: placed.size).applying(placed.transform)
    }
}

extension AppModel {
    /// Titles and corner pictures under the playhead, front first, with their boxes as shares of the frame from the top left.
    var placeable: [(clip: Clip, box: CGRect)] {
        let now = transport.playhead, frame = project.shape.previewSize
        return (project.titles.reversed() + project.extra.filter { $0.layout == .pictureInPicture }.reversed()).compactMap { clip in
            guard clip.start <= now, clip.end > now, let box = layer(for: clip)?.restingBox(in: frame) else { return nil }
            return (clip, CGRect(x: box.minX / frame.width, y: 1 - box.maxY / frame.height,
                                 width: box.width / frame.width, height: box.height / frame.height))
        }
    }

    /// Moves the middle of a title or corner picture, given as shares of the frame.
    func place(_ id: UUID, at point: Place, key: String) {
        let point = Place(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        edit(key: key) { $0.update(id) { clip in
            if clip.title != nil { clip.title?.place = point } else { clip.pipPlace = point }
        } }
    }

    func resize(_ id: UUID, to size: Double, at point: Place, key: String) {
        edit(key: key) { $0.update(id) { clip in
            if clip.title != nil {
                clip.title?.size = min(0.3, max(0.04, size))
                clip.title?.place = point
            } else {
                clip.pipSize = min(1, max(0.1, size))
                clip.pipPlace = point
            }
        } }
    }

    /// Opens the title's words for typing.
    func editWords(of id: UUID) {
        selection = id
        if panelTab == .adjust { panelTab = .effects }
        showsEffects = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            func find(_ view: NSView) -> NSTextView? {
                if let text = view as? NSTextView, !text.isFieldEditor { return text }
                for inner in view.subviews { if let found = find(inner) { return found } }
                return nil
            }
            guard let window = NSApp.mainWindow, let content = window.contentView, let text = find(content) else { return }
            window.makeFirstResponder(text)
            text.selectAll(nil)
        }
    }
}

/// Lies over the picture: shows boxes round titles and corner pictures, and lets them be dragged and resized.
final class ViewerOverlay: NSView {
    private enum Drag {
        case move(UUID, grab: CGPoint, key: String)
        case resize(UUID, middle: CGPoint, reach: Double, size: Double, key: String)
    }
    private let model: AppModel
    private var subscriptions: [AnyCancellable] = []
    private var drag: Drag?
    private var hovered: UUID?
    private var guides: (x: Bool, y: Bool) = (false, false)
    private var lastMove = 0.0
    private var hasMoved = false

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // Both publishers fire just before the change, so look again once it has happened.
        subscriptions = [
            model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.needsDisplay = true },
            model.transport.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.needsDisplay = true }]
        setAccessibilityLabel("Viewer")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The part of the view that the video fills.
    var screen: NSRect {
        let shape = model.project.shape.previewSize
        let scale = min(bounds.width / shape.width, bounds.height / shape.height)
        let size = CGSize(width: shape.width * scale, height: shape.height * scale)
        return NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    private func onScreen(_ box: CGRect) -> NSRect {
        let screen = screen
        return NSRect(x: screen.minX + box.minX * screen.width, y: screen.minY + box.minY * screen.height,
                      width: box.width * screen.width, height: box.height * screen.height)
    }
    private func share(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil), screen = screen
        return CGPoint(x: (point.x - screen.minX) / max(1, screen.width), y: (point.y - screen.minY) / max(1, screen.height))
    }
    private func corners(_ box: NSRect) -> [CGPoint] {
        [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY)]
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !model.transport.isPlaying else { return }
        let screen = screen
        NSColor.systemYellow.set()
        if drag != nil {
            if guides.x { NSRect(x: screen.midX - 0.5, y: screen.minY, width: 1, height: screen.height).fill() }
            if guides.y { NSRect(x: screen.minX, y: screen.midY - 0.5, width: screen.width, height: 1).fill() }
        }
        for item in model.placeable {
            let selected = model.selected == [item.clip.id]
            guard selected || item.clip.id == hovered else { continue }
            let box = onScreen(item.box)
            let outline = NSBezierPath(rect: box)
            outline.lineWidth = selected ? 2 : 1
            (selected ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.8)).setStroke()
            outline.stroke()
            if selected {
                NSColor.systemYellow.setFill()
                for corner in corners(box) { NSRect(x: corner.x - 5, y: corner.y - 5, width: 10, height: 10).fill() }
            }
        }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func item(at point: CGPoint) -> (clip: Clip, box: CGRect)? { model.placeable.first { onScreen($0.box).contains(point) } }

    /// The selected item, if the pointer is on one of its corners.
    private func cornerItem(at point: CGPoint) -> (clip: Clip, box: CGRect)? {
        model.placeable.first { item in
            model.selected == [item.clip.id] && corners(onScreen(item.box)).contains { hypot($0.x - point.x, $0.y - point.y) < 12 }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !model.transport.isPlaying else { return }
        let point = convert(event.locationInWindow, from: nil)
        let found = item(at: point)
        if cornerItem(at: point) != nil { NSCursor.crosshair.set() } else if found != nil { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
        if hovered != found?.clip.id { hovered = found?.clip.id; needsDisplay = true }
    }
    override func mouseExited(with event: NSEvent) { hovered = nil; NSCursor.arrow.set(); needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil), key = "drag \(UUID())"
        if model.transport.isPlaying { model.pause() }
        if let found = cornerItem(at: point) {
            let box = onScreen(found.box), middle = CGPoint(x: box.midX, y: box.midY)
            drag = .resize(found.clip.id, middle: middle, reach: max(4, hypot(point.x - middle.x, point.y - middle.y)),
                           size: found.clip.title?.size ?? found.clip.pipSize, key: key)
        } else if let found = item(at: point) {
            model.selection = found.clip.id
            if event.clickCount == 2, found.clip.title != nil { model.editWords(of: found.clip.id); return }
            let share = share(event)
            drag = .move(found.clip.id, grab: CGPoint(x: share.x - found.box.midX, y: share.y - found.box.midY), key: key)
            NSCursor.closedHand.set()
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        // About 30 changes a second is smooth, and leaves an old Mac time to draw them.
        // Timed with the Mac's own clock, because events from screen sharing and helper tools may carry no useful time.
        hasMoved = true
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMove > 0.03 else { return }
        lastMove = now
        follow(event)
    }

    private func follow(_ event: NSEvent) {
        switch drag {
        case .move(let id, let grab, let key):
            let point = share(event)
            var place = Place(x: point.x - grab.x, y: point.y - grab.y)
            // Settles on the middle lines, unless snapping is off or ⌘ is held.
            let snaps = model.snaps && !event.modifierFlags.contains(.command)
            guides = (snaps && abs(place.x - 0.5) < 0.015, snaps && abs(place.y - 0.5) < 0.02)
            if guides.x { place.x = 0.5 }
            if guides.y { place.y = 0.5 }
            model.place(id, at: place, key: key)
        case .resize(let id, let middle, let reach, let size, let key):
            let point = convert(event.locationInWindow, from: nil), screen = screen
            let now = hypot(point.x - middle.x, point.y - middle.y)
            model.resize(id, to: size * now / reach, at: Place(x: (middle.x - screen.minX) / screen.width, y: (middle.y - screen.minY) / screen.height), key: key)
        case nil: return
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        // The last movement may have been skipped above. A plain click changes nothing.
        if hasMoved { follow(event) }
        hasMoved = false
        drag = nil
        lastMove = 0
        guides = (false, false)
        NSCursor.arrow.set()
        needsDisplay = true
    }
}
