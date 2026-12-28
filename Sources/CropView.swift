import AppKit
import AVFoundation
import SwiftUI

extension Crop {
    static let smallest = 0.05

    /// Moves one corner to a point while the opposite corner stays put. `ratio` is height ÷ width, or nil for any shape.
    func resized(_ corner: Corner, to point: CGPoint, ratio: Double?) -> Crop {
        let left = corner == .topLeft || corner == .bottomLeft, top = corner == .topLeft || corner == .topRight
        let fixedX = left ? x + width : x, fixedY = top ? y + height : y
        let roomX = left ? fixedX : 1 - fixedX, roomY = top ? fixedY : 1 - fixedY
        var w = min(roomX, max(Crop.smallest, left ? fixedX - point.x : point.x - fixedX))
        var h = min(roomY, max(Crop.smallest, top ? fixedY - point.y : point.y - fixedY))
        if let ratio {
            w = min(max(w, h / ratio), roomX, roomY / ratio)
            h = w * ratio
        }
        return Crop(x: left ? fixedX - w : fixedX, y: top ? fixedY - h : fixedY, width: w, height: h)
    }

    func moved(dx: Double, dy: Double) -> Crop {
        Crop(x: min(max(0, x + dx), 1 - width), y: min(max(0, y + dy), 1 - height), width: width, height: height)
    }

    /// The largest part of this crop that has the given shape.
    func shaped(ratio: Double) -> Crop {
        let w = min(width, height / ratio), h = w * ratio
        return Crop(x: x + (width - w) / 2, y: y + (height - h) / 2, width: w, height: h)
    }
}

final class CropEditor: ObservableObject, Identifiable {
    let id: UUID                  // the clip being cropped
    let image: CGImage
    let ratio: Double             // height ÷ width, in shares, that fills the frame
    @Published var crop: Crop
    @Published var fillsFrame: Bool {
        didSet { if fillsFrame && !oldValue { crop = crop.shaped(ratio: ratio) } }
    }

    init(clip: Clip, image: CGImage, shape: FrameShape = .landscape) {
        id = clip.id
        self.image = image
        let ratio = Double(image.width) / Double(image.height) / (shape.size(1).width / shape.size(1).height)
        self.ratio = ratio
        let existing = clip.crop
        fillsFrame = existing.map { abs($0.height - $0.width * ratio) < 0.01 } ?? true
        crop = existing ?? Crop().shaped(ratio: ratio)
    }
}

extension AppModel {
    var canCrop: Bool { selectedClip?.kind == .video || selectedClip?.kind == .picture }

    func startCrop() {
        guard let clip = selectedClip, canCrop else { return }
        pause()
        Task {
            let image = await sourceImage(clip)
            if let image { cropEditor = CropEditor(clip: clip, image: image, shape: project.shape) } else {
                errorMessage = "“\(clip.name)” could not be shown for cropping."
            }
        }
    }

    func finishCrop(_ crop: Crop?) {
        guard let editor = cropEditor else { return }
        let kept = crop.flatMap { $0.isWhole ? nil : $0 }
        edit { $0.update(editor.id) { $0.crop = kept } }
        cropEditor = nil
    }
}

struct CropView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var editor: CropEditor

    private var size: CGSize {
        let w = CGFloat(editor.image.width), h = CGFloat(editor.image.height), scale = min(720 / w, 430 / h)
        return CGSize(width: w * scale, height: h * scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Crop").font(.title2)
            Text("Drag the box to choose what to keep. Drag its corners to change its size.").foregroundColor(.secondary)
            CropCanvas(editor: editor).frame(width: size.width + 16, height: size.height + 16).frame(maxWidth: .infinity)
            Toggle("Keep the shape of the video frame (no black bars)", isOn: $editor.fillsFrame)
            HStack {
                Button("Remove Crop") { model.finishCrop(nil) }
                Spacer()
                Button("Cancel") { model.cropEditor = nil }.keyboardShortcut(.cancelAction)
                Button("Crop") { model.finishCrop(editor.crop) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 780)
    }
}

/// The picture with the draggable box, drawn on the processor like the timeline.
struct CropCanvas: NSViewRepresentable {
    @ObservedObject var editor: CropEditor
    func makeNSView(context: Context) -> CropNSView { CropNSView(editor) }
    func updateNSView(_ view: CropNSView, context: Context) { view.needsDisplay = true }
}

final class CropNSView: NSView {
    private enum Drag { case corner(Corner), box(from: CGPoint, crop: Crop) }
    private let editor: CropEditor
    private let picture: NSImage
    private var drag: Drag?
    private let margin: CGFloat = 8          // room for the corner handles

    init(_ editor: CropEditor) {
        self.editor = editor
        picture = NSImage(cgImage: editor.image, size: .zero)
        super.init(frame: .zero)
        setAccessibilityLabel("Crop box")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var area: NSRect { bounds.insetBy(dx: margin, dy: margin) }
    private var box: NSRect {
        NSRect(x: area.minX + editor.crop.x * area.width, y: area.minY + editor.crop.y * area.height,
               width: editor.crop.width * area.width, height: editor.crop.height * area.height)
    }
    private func place(of corner: Corner) -> CGPoint {
        CGPoint(x: corner == .topLeft || corner == .bottomLeft ? box.minX : box.maxX,
                y: corner == .topLeft || corner == .topRight ? box.minY : box.maxY)
    }
    /// A point as shares of the picture.
    private func share(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: (point.x - area.minX) / area.width, y: (point.y - area.minY) / area.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        picture.draw(in: area, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        let shade = NSBezierPath(rect: area)
        shade.append(NSBezierPath(rect: box))
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.6).setFill()
        shade.fill()
        NSColor.systemYellow.set()
        let outline = NSBezierPath(rect: box)
        outline.lineWidth = 2
        outline.stroke()
        for corner in Corner.allCases {
            let point = place(of: corner)
            NSRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let nearest = Corner.allCases.map { ($0, hypot(place(of: $0).x - point.x, place(of: $0).y - point.y)) }.min { $0.1 < $1.1 }!
        if nearest.1 < 16 { drag = .corner(nearest.0) }
        else if box.contains(point) { drag = .box(from: share(event), crop: editor.crop) }
    }
    override func mouseDragged(with event: NSEvent) {
        let point = share(event)
        switch drag {
        case .corner(let corner): editor.crop = editor.crop.resized(corner, to: point, ratio: editor.fillsFrame ? editor.ratio : nil)
        case .box(let from, let crop): editor.crop = crop.moved(dx: point.x - from.x, dy: point.y - from.y)
        case nil: break
        }
    }
    override func mouseUp(with event: NSEvent) { drag = nil }
}
