import AVFoundation
import CoreImage
import CoreText
import ImageIO

/// A decoded picture, always in sRGB.
final class Picture: @unchecked Sendable {
    let bitmap: CGImage
    let image: CIImage
    init(_ bitmap: CGImage) {
        self.bitmap = bitmap
        image = CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()])
    }
}

/// One image and where it goes. Positions are measured from the bottom left, in output pixels.
struct Drawing {
    enum Content { case picture(Picture), frame(CVPixelBuffer), empty(CGSize) }
    var content: Content
    var transform: CGAffineTransform
    var opacity = 1.0
    var window: CGRect?           // nothing is drawn outside it
    var adds = false              // brightens what is below instead of covering it
    var isMoving = false
    var filter: Filter?
    /// A second, blurred copy behind the item: how to place it, and the area it fills.
    var backdrop: (transform: CGAffineTransform, window: CGRect)?

    /// The part of the frame this item takes over completely, on black where it does not reach. For clips arriving over another one.
    var card: Card?
    struct Card {
        var area: CGRect
        var isRound = false
    }

    /// Resizes everything about a point.
    mutating func scale(by factor: Double, about centre: CGPoint) {
        let move = CGAffineTransform(translationX: -centre.x, y: -centre.y)
            .concatenating(CGAffineTransform(scaleX: factor, y: factor))
            .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y))
        transform = transform.concatenating(move)
        window = window?.applying(move)
        backdrop = backdrop.map { ($0.transform.concatenating(move), $0.window.applying(move)) }
        card = card.map { Card(area: $0.area.applying(move), isRound: $0.isRound) }
    }

    /// Shifts by whole pixels, so two clips pushing each other always meet exactly.
    mutating func shift(towards edge: Edge, by share: Double, of frame: CGSize, arriving: Bool) {
        let span = edge == .left || edge == .right ? frame.width : frame.height
        let distance = arriving ? span - (span * (1 - share)).rounded() : (span * share).rounded()
        let move: CGAffineTransform
        switch edge {
        case .left: move = CGAffineTransform(translationX: -distance, y: 0)
        case .right: move = CGAffineTransform(translationX: distance, y: 0)
        case .top: move = CGAffineTransform(translationX: 0, y: distance)
        case .bottom: move = CGAffineTransform(translationX: 0, y: -distance)
        }
        transform = transform.concatenating(move)
        window = window?.applying(move)
        backdrop = backdrop.map { ($0.transform.concatenating(move), $0.window.applying(move)) }
        card = card.map { Card(area: $0.area.applying(move), isRound: $0.isRound) }
    }

    var size: CGSize {
        switch content {
        case .picture(let picture): return CGSize(width: picture.bitmap.width, height: picture.bitmap.height)
        case .frame(let buffer): return CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        case .empty(let size): return size
        }
    }
}

/// Draws frames with Core Image on the graphics chip once that has passed a check on this Mac.
/// Otherwise uses Core Graphics, which is slower but never touches the graphics drivers.
/// (Core Image has a processor mode too, but it relies on OpenCL and can silently draw black.)
final class Renderer: @unchecked Sendable {
    static let shared = Renderer()
    private let lock = NSLock()
    private var context: CIContext?
    /// Set when the graphics chip draws well but cannot read decoded video itself; the processor then does that part.
    private var readsOnProcessor = false
    private let pictures = NSCache<NSString, Picture>()

    init() { pictures.totalCostLimit = 400_000_000 }

    var isUsingGPU: Bool { lock.withLock { context != nil } }

    func setGPU(_ on: Bool, readingOnProcessor: Bool = false) {
        lock.withLock {
            readsOnProcessor = readingOnProcessor
            guard on != (context != nil) else { return }
            context = on ? CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                               .cacheIntermediates: false]) : nil
        }
    }

    /// Draws over black, first item at the bottom.
    func draw(_ items: [Drawing], into buffer: CVPixelBuffer, highQuality: Bool) throws {
        if let context = lock.withLock({ context }) {
            let reading = lock.withLock { readsOnProcessor }
            do { return try Renderer.drawOnGPU(items, into: buffer, highQuality: highQuality, context, reading) } catch {
                setGPU(false)       // the graphics chip failed, so carry on with the processor
            }
        }
        try Renderer.drawOnProcessor(items, into: buffer, highQuality: highQuality)
    }

    private static func drawOnGPU(_ items: [Drawing], into buffer: CVPixelBuffer, highQuality: Bool, _ context: CIContext, _ readsOnProcessor: Bool) throws {
        let frame = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: frame)
        for item in items {
            var image: CIImage
            switch item.content {
            case .picture(let picture): image = picture.image
            case .frame(let source):
                if readsOnProcessor, VideoValues.isOriginal(source), let read = VideoValues.image(source) {
                    image = CIImage(cgImage: read, options: [.colorSpace: NSNull()])
                } else { image = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()]) }
            case .empty: continue
            }
            let raw = image
            let shrinks = abs(item.transform.a * item.transform.d - item.transform.b * item.transform.c) < 0.56
            image = image.transformed(by: item.transform, highQualityDownsample: highQuality && shrinks && !item.isMoving)
            if let window = item.window { image = image.cropped(to: window) }
            if let backdrop = item.backdrop {
                // Blurred at a small size, which is quick and just as soft.
                let small = Backdrop.reduction(backdrop.window.size), back = 1 / small
                let area = backdrop.window.applying(CGAffineTransform(scaleX: small, y: small))
                let soft = raw.transformed(by: backdrop.transform.concatenating(CGAffineTransform(scaleX: small, y: small)), highQualityDownsample: true)
                    .clampedToExtent().applyingGaussianBlur(sigma: Backdrop.softness).cropped(to: area.insetBy(dx: -2, dy: -2))
                    .transformed(by: CGAffineTransform(scaleX: back, y: back)).cropped(to: backdrop.window)
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: Backdrop.light, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: Backdrop.light, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: Backdrop.light, w: 0)])
                image = image.composited(over: soft)
            }
            if let filter = item.filter { image = filter.onGPU(image) }
            if let card = item.card {
                let area = card.area.integral.intersection(frame)
                guard !area.isEmpty else { continue }
                image = image.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: area)).cropped(to: area)
                if card.isRound {
                    // Fades over one pixel, so the edge is smooth.
                    let radius = card.area.width / 2
                    let disc = CIFilter(name: "CIRadialGradient", parameters: [
                        kCIInputCenterKey: CIVector(x: card.area.midX, y: card.area.midY), "inputRadius0": max(0, radius - 0.5), "inputRadius1": radius + 0.5,
                        "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1), "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)])?.outputImage
                    guard let disc else { throw SimpleCutError("The circle could not be drawn.") }
                    image = image.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: disc.cropped(to: area)])
                }
            }
            if item.opacity < 1 {
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, item.opacity))])
            }
            canvas = item.adds ? image.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: canvas])
                : image.composited(over: canvas)
        }
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = nil
        let task = try context.startTask(toRender: canvas.cropped(to: frame), from: frame, to: destination, at: .zero)
        _ = try task.waitUntilCompleted()
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let layout = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private static func drawOnProcessor(_ items: [Drawing], into buffer: CVPixelBuffer, highQuality: Bool) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let canvas = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space, bitmapInfo: layout) else {
            throw SimpleCutError("The frame could not be drawn.")
        }
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.interpolationQuality = highQuality ? .high : .low
        for item in items {
            canvas.saveGState()
            defer { canvas.restoreGState() }
            var item = item
            var isGrouped = false
            if let card = item.card {
                canvas.clip(to: card.area.integral)
                // The clip and its black must fade, and be cut to a circle, as one picture.
                isGrouped = item.opacity < 1 || card.isRound
                if isGrouped {
                    canvas.setAlpha(max(0, item.opacity))
                    canvas.beginTransparencyLayer(auxiliaryInfo: nil)
                    item.opacity = 1
                }
                canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            defer {
                if isGrouped {
                    if let card = item.card, card.isRound {
                        // Rubs out everything around the circle. Clipping to it instead would leave a dark rim.
                        canvas.setBlendMode(.clear)
                        canvas.addRect(card.area.integral.insetBy(dx: -1, dy: -1))
                        canvas.addEllipse(in: card.area)
                        canvas.fillPath(using: .evenOdd)
                    }
                    canvas.endTransparencyLayer()
                }
            }
            if item.filter != nil || item.backdrop != nil {
                // Draw the item alone with whatever is behind it, change its colours, then put it in place.
                guard let own = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: layout), let data = own.data else {
                    throw SimpleCutError("There was not enough memory to draw the frame.")
                }
                own.interpolationQuality = canvas.interpolationQuality
                var plain = item
                plain.opacity = 1
                plain.adds = false
                plain.filter = nil
                plain.backdrop = nil
                plain.card = nil
                if let backdrop = item.backdrop { try Backdrop.draw(plain, backdrop.transform, backdrop.window, in: own) }
                try place(plain, in: own)
                item.filter?.onProcessor(data.assumingMemoryBound(to: UInt8.self), width: width, height: height, rowBytes: own.bytesPerRow)
                guard let image = own.makeImage() else { throw SimpleCutError("The frame could not be drawn.") }
                if item.adds { canvas.setBlendMode(.plusLighter) }
                canvas.setAlpha(max(0, item.opacity))
                canvas.interpolationQuality = .none
                canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            } else {
                canvas.saveGState()
                defer { canvas.restoreGState() }
                try place(item, in: canvas)
            }
        }
    }

    static func place(_ item: Drawing, in canvas: CGContext) throws {
            if let window = item.window { canvas.clip(to: window) }
            if item.adds { canvas.setBlendMode(.plusLighter) }
            canvas.concatenate(item.transform)
            canvas.setAlpha(max(0, item.opacity))
            let area = CGRect(origin: .zero, size: item.size)
            switch item.content {
            case .empty: break
            case .picture(let picture):
                canvas.draw(picture.bitmap, in: area)
            case .frame(let source) where VideoValues.isOriginal(source):
                guard let image = VideoValues.image(source) else { throw SimpleCutError("The frame could not be read.") }
                canvas.draw(image, in: area)
            case .frame(let source):
                CVPixelBufferLockBaseAddress(source, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
                let row = CVPixelBufferGetBytesPerRow(source), rows = CVPixelBufferGetHeight(source)
                guard let base = CVPixelBufferGetBaseAddress(source),
                      let provider = CGDataProvider(dataInfo: nil, data: base, size: row * rows, releaseData: { _, _, _ in }),
                      let image = CGImage(width: CVPixelBufferGetWidth(source), height: rows, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: row, space: space,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                                   | CGBitmapInfo.byteOrder32Little.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                else { throw SimpleCutError("The frame could not be drawn.") }
                canvas.draw(image, in: area)
            }
    }

    /// Loads a picture the right way up, in sRGB, no larger than needed.
    func picture(_ url: URL, maxPixels: Int) -> Picture? {
        let key = "\(maxPixels) \(url.path)" as NSString
        if let cached = pictures.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let loaded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary),
              let canvas = CGContext(data: nil, width: loaded.width, height: loaded.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: Renderer.space, bitmapInfo: Renderer.layout) else { return nil }
        canvas.draw(loaded, in: CGRect(x: 0, y: 0, width: loaded.width, height: loaded.height))
        guard let converted = canvas.makeImage() else { return nil }
        let picture = Picture(converted)
        pictures.setObject(picture, forKey: key, cost: loaded.width * loaded.height * 4)
        return picture
    }

    // MARK: Titles

    static func font(_ face: Title.Face, size: CGFloat) -> CTFont {
        switch face {
        case .system: return CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        case .georgia: return CTFontCreateWithName("Georgia-Bold" as CFString, size, nil)
        case .helvetica: return CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        case .avenir: return CTFontCreateWithName("AvenirNext-DemiBold" as CFString, size, nil)
        }
    }

    /// Draws the text once, on the processor, and keeps it. Long text wraps, then shrinks to stay in the frame.
    func title(_ title: Title, frame: CGSize, words: Int? = nil) -> Drawing? {
        let text = title.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var look = title
        look.place = nil        // the same picture wherever it is put
        look.motion = nil
        let key = "title \(look.hashValue) \(words ?? -1) \(text) \(Int(frame.width))x\(Int(frame.height))" as NSString
        let picture: Picture
        if let cached = pictures.object(forKey: key) { picture = cached } else {
            let shade: CGFloat = title.colour == .black ? 0 : 1
            let colour = CGColor(srgbRed: shade, green: title.colour == .yellow ? 0.84 : shade,
                                 blue: title.colour == .yellow ? 0.04 : shade, alpha: 1)
            var alignment = CTTextAlignment.center
            let paragraph = withUnsafeBytes(of: &alignment) { bytes in
                var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: bytes.count, value: bytes.baseAddress!)
                return CTParagraphStyleCreate(&setting, 1)
            }
            var width = (frame.width * 0.9).rounded()
            // The shorter side, so words are not enormous in a portrait video.
            var size = max(8, min(frame.width, frame.height) * min(max(title.size, 0.02), 0.5))
            var setter: CTFramesetter
            var measured: CGSize
            repeat {
                let string = NSMutableAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): Renderer.font(title.face, size: size),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour,
                    NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph])
                // Words still to come take up their room, so nothing jumps as they appear.
                if let words, let hidden = Title.hidden(in: text, after: words) {
                    string.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String),
                                        value: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0), range: hidden)
                }
                setter = CTFramesetterCreateWithAttributedString(string)
                measured = CTFramesetterSuggestFrameSizeWithConstraints(
                    setter, CFRange(), nil, CGSize(width: width - size * 0.6, height: .greatestFiniteMagnitude), nil)
                size *= 0.9
            } while measured.height > frame.height * 0.84 && size > 6
            let pad = (size * 0.35).rounded(.up)
            let height = (measured.height + pad * 2).rounded(.up)
            // As wide as the words need, with a little room so the lines break exactly as measured.
            width = min(width, (measured.width + pad * 2 + size * 0.15).rounded(.up) + 2)
            guard let canvas = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                         space: Renderer.space, bitmapInfo: Renderer.layout) else { return nil }
            // A soft edge keeps the letters readable over any picture.
            canvas.setShadow(offset: CGSize(width: 0, height: -size * 0.03), blur: size * 0.12,
                             color: CGColor(srgbRed: 1 - shade, green: 1 - shade, blue: 1 - shade, alpha: 0.75))
            let path = CGPath(rect: CGRect(x: pad, y: pad - 1, width: width - pad * 2, height: height - pad * 2 + 2), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), canvas)
            guard let image = canvas.makeImage() else { return nil }
            picture = Picture(image)
            pictures.setObject(picture, forKey: key, cost: image.width * image.height * 4)
        }
        let height = CGFloat(picture.bitmap.height)
        var x = (frame.width - CGFloat(picture.bitmap.width)) / 2
        var y: CGFloat
        switch title.position {
        case .top: y = frame.height * 0.94 - height
        case .centre: y = (frame.height - height) / 2
        case .bottom: y = frame.height * 0.06
        }
        if let place = title.place {
            x = place.x * frame.width - CGFloat(picture.bitmap.width) / 2
            y = (1 - place.y) * frame.height - height / 2
        }
        return Drawing(content: .picture(picture), transform: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
    }
}

// MARK: - What to draw

struct Layer {
    enum Source {
        case track(CMPersistentTrackID, transform: CGAffineTransform, size: CGSize)
        case picture(URL)
        case title(Title)
    }
    /// Arriving in, or leaving, the frame over a number of frames.
    struct Passage {
        enum Kind { case dissolve, slide(Edge), bounce(Edge), circle, wipe(Edge), zoom }
        var kind: Kind
        var frames: Int
    }
    var source: Source
    var clip: Clip                // with its real start on the timeline
    var enter: Passage?
    var exit: Passage?
    var fps = 25

    /// Movement needs a sharper picture than the frame, because only part of it shows.
    var pictureDetail: Double { clip.movement != nil || clip.crop != nil || clip.fills ? 2 : 1 }

    /// Completely transparent on the first frame of a fade in and on the last frame of a fade out.
    private func fade(at frame: Int) -> Double {
        let fade = Clip.fitted(clip.fadeIn, clip.fadeOut, length: clip.length)
        var result = 1.0
        if fade.in > 0 { result = min(result, Double(frame - clip.start) / Double(fade.in)) }
        if fade.out > 0 { result = min(result, Double(clip.end - 1 - frame) / Double(fade.out)) }
        return max(0, result)
    }

    /// Places an upright item and applies everything that changes over time. Nil when nothing would show.
    func arranged(_ item: Drawing, in frame: CGSize, at now: Int) -> Drawing? {
        var result = item
        if case .title(let title) = source { result.move(title.motion ?? .still, after: now - clip.start, fps: fps, in: frame) }
        else { result = placed(item, in: frame, at: now) }
        result.opacity = fade(at: now)
        let adjustment = clip.adjustment.flatMap { $0.isPlain ? nil : $0 }
        if adjustment != nil || clip.greenScreen != nil { result.filter = Filter(adjustment: adjustment, key: clip.greenScreen) }
        if let enter, now < clip.start + enter.frames {
            let progress = Double(now - clip.start + 1) / Double(enter.frames + 1)
            switch enter.kind {
            case .dissolve:
                // Added to the fading old clip, so the mix is exact even where the two shapes differ.
                result.opacity *= progress
                result.adds = true
            case .slide(let edge): result.shift(towards: edge, by: 1 - Layer.eased(progress), of: frame, arriving: true)
            // The rest lie on top of the old clip, so they bring their own black for any bars.
            case .bounce(let edge):
                result.card = .init(area: CGRect(origin: .zero, size: frame))
                result.shift(towards: edge, by: Layer.bounced(progress), of: frame, arriving: true)
            case .circle:
                let radius = Layer.eased(progress) * (hypot(frame.width, frame.height) / 2 + 2)
                result.card = .init(area: CGRect(x: frame.width / 2 - radius, y: frame.height / 2 - radius, width: radius * 2, height: radius * 2), isRound: true)
            case .wipe(let edge):
                let width = (frame.width * Layer.eased(progress)).rounded()
                result.card = .init(area: CGRect(x: edge == .left ? 0 : frame.width - width, y: 0, width: width, height: frame.height))
            case .zoom:
                // Blends in while the old clip is at its fastest, then slows down into place. The frame is always full.
                let left = 1 - min(1, max(0, (progress - 0.35) / 0.65))
                result.card = .init(area: CGRect(origin: .zero, size: frame))
                result.scale(by: 1 + left * left * left, about: CGPoint(x: frame.width / 2, y: frame.height / 2))
                result.opacity *= Layer.eased(min(1, max(0, (progress - 0.35) / 0.25)))
            }
        }
        if let exit, now >= clip.end - exit.frames {
            let progress = Double(now - (clip.end - exit.frames) + 1) / Double(exit.frames + 1)
            switch exit.kind {
            case .dissolve: result.opacity *= 1 - progress
            case .slide(let edge): result.shift(towards: edge, by: Layer.eased(progress), of: frame, arriving: false)
            case .bounce, .circle, .wipe: break
            case .zoom:
                let share = min(1, progress / 0.6)      // covered by the new clip from then on
                result.scale(by: 1 + 2 * share * share, about: CGPoint(x: frame.width / 2, y: frame.height / 2))
            }
        }
        return result.opacity > 0 ? result : nil
    }

    static func eased(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    /// How far from its resting place a dropped thing is, from 1 to 0: a fall, then three bounces, each lower and shorter.
    static func bounced(_ x: Double) -> Double {
        let heights = [0.22, 0.06, 0.015]
        // A bounce to a height takes twice as long as falling from it, and falling time grows with the square root.
        let whole = 1 + heights.reduce(0) { $0 + 2 * $1.squareRoot() }
        var time = min(max(x, 0), 1) * whole
        if time < 1 { return 1 - time * time }
        time -= 1
        for height in heights {
            let half = height.squareRoot()
            if time < 2 * half { return max(0, height - (time - half) * (time - half)) }
            time -= 2 * half
        }
        return 0
    }

    /// Fits the chosen part of the picture inside the frame, or inside its corner box. Moving pictures fill it instead.
    func placed(_ upright: Drawing, in frame: CGSize, at now: Int) -> Drawing {
        var item = upright
        // Exact quarter turns, without the tiny errors of sine and cosine.
        for _ in 0..<(((clip.turns % 4) + 4) % 4) {
            item.transform = item.transform.concatenating(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0))
        }
        let whole = CGRect(origin: .zero, size: item.size).applying(item.transform)
        guard whole.width > 0, whole.height > 0 else { return item }
        var area = whole
        if let crop = clip.crop {
            area = CGRect(x: whole.minX + whole.width * crop.x, y: whole.maxY - whole.height * (crop.y + crop.height),
                          width: max(1, whole.width * crop.width), height: max(1, whole.height * crop.height))
        }
        let share = clip.layout == .full ? 1 : min(max(clip.pipSize, 0.1), 1)
        let limit = CGSize(width: frame.width * share, height: frame.height * share)
        let movement = clip.kind == .picture ? clip.movement : nil
        var scale = min(limit.width / area.width, limit.height / area.height)
        var box = CGSize(width: area.width * scale, height: area.height * scale)
        if clip.fills { scale = max(limit.width / area.width, limit.height / area.height) }
        if movement != nil || clip.fills { box = CGSize(width: limit.width.rounded(), height: limit.height.rounded()) }
        var origin = CGPoint(x: (frame.width - box.width) / 2, y: (frame.height - box.height) / 2)
        if clip.layout == .pictureInPicture {
            let margin = min(frame.width, frame.height) * 0.04
            origin.x = clip.corner == .topLeft || clip.corner == .bottomLeft ? margin : frame.width - box.width - margin
            origin.y = clip.corner == .bottomLeft || clip.corner == .bottomRight ? margin : frame.height - box.height - margin
        }
        if clip.layout == .pictureInPicture, let place = clip.pipPlace {
            origin = CGPoint(x: place.x * frame.width - box.width / 2, y: (1 - place.y) * frame.height - box.height / 2)
        }
        if movement != nil || clip.fills { origin = CGPoint(x: origin.x.rounded(), y: origin.y.rounded()) }
        var position = CGPoint(x: origin.x + (box.width - area.width * scale) / 2, y: origin.y + (box.height - area.height * scale) / 2)
        if let movement {
            let progress = clip.length > 1 ? Double(now - clip.start) / Double(clip.length - 1) : 0
            var zoom = 1.2
            if movement == .zoomIn { zoom = 1 + 0.25 * progress }
            if movement == .zoomOut { zoom = 1.25 - 0.25 * progress }
            // Slightly over-full, so rounding can never leave a thin line at the edge.
            scale = max((box.width + 2) / area.width, (box.height + 2) / area.height) * zoom
            let spare = CGSize(width: area.width * scale - box.width, height: area.height * scale - box.height)
            // 0 shows the left or bottom end of the picture, 1 the right or top end.
            var across = 0.5, along = 0.5
            switch movement {
            case .zoomIn, .zoomOut: break
            case .left: across = progress
            case .right: across = 1 - progress
            case .up: along = 1 - progress
            case .down: along = progress
            }
            position = CGPoint(x: origin.x - spare.width * across, y: origin.y - spare.height * along)
        }
        var result = item
        result.transform = item.transform
            .concatenating(CGAffineTransform(translationX: -area.minX, y: -area.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: position.x, y: position.y))
        if movement != nil || clip.crop != nil || clip.fills { result.window = CGRect(origin: origin, size: box) }
        result.isMoving = movement != nil
        // Only where bars would show; a clip that fills the frame hides it anyway.
        if clip.blursBehind, clip.layout == .full, movement == nil, !clip.fills, clip.greenScreen == nil,
           box.width < frame.width - 1 || box.height < frame.height - 1 {
            let full = max(frame.width / area.width, frame.height / area.height) * 1.04
            result.backdrop = (item.transform
                .concatenating(CGAffineTransform(translationX: -area.midX, y: -area.midY))
                .concatenating(CGAffineTransform(scaleX: full, y: full))
                .concatenating(CGAffineTransform(translationX: frame.width / 2, y: frame.height / 2)), CGRect(origin: .zero, size: frame))
        }
        return result
    }
}

final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let layers: [Layer]
    let highQuality: Bool
    let fps: Int

    init(timeRange: CMTimeRange, layers: [Layer], fps: Int, filler: CMPersistentTrackID, highQuality: Bool) {
        self.timeRange = timeRange
        self.layers = layers
        self.fps = fps
        self.highQuality = highQuality
        var ids: [CMPersistentTrackID] = layers.compactMap {
            if case .track(let id, _, _) = $0.source { return id } else { return nil }
        }
        if ids.isEmpty { ids = [filler] }
        requiredSourceTrackIDs = ids.map { NSNumber(value: $0) }
    }
}

class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private static let format: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    var sourcePixelBufferAttributes: [String: Any]? { Compositor.format }
    var requiredPixelBufferAttributesForRenderContext: [String: Any] { Compositor.format }

    private let queue = DispatchQueue(label: "SimpleCut.drawing", qos: .userInteractive)
    private let lock = NSLock()
    private var cancelCount = 0

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func cancelAllPendingVideoCompositionRequests() { lock.withLock { cancelCount += 1 } }

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let ticket = lock.withLock { cancelCount }
        queue.async { [self] in
            guard lock.withLock({ cancelCount }) == ticket else { return request.finishCancelledRequest() }
            autoreleasepool {
                do { request.finish(withComposedVideoFrame: try compose(request)) } catch { request.finish(with: error) }
            }
        }
    }

    private func compose(_ request: AVAsynchronousVideoCompositionRequest) throws -> CVPixelBuffer {
        guard let instruction = request.videoCompositionInstruction as? Instruction,
              let output = request.renderContext.newPixelBuffer() else {
            throw SimpleCutError("There was not enough memory to draw the frame.")
        }
        let size = CGSize(width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        let now = Int((request.compositionTime.seconds * Double(instruction.fps) + 0.01).rounded(.down))
        let items = instruction.layers.compactMap { layer -> Drawing? in
            let item: Drawing
            switch layer.source {
            case .title(let title):
                let shown = title.wordsShown(after: now - layer.clip.start, length: layer.clip.length, fps: instruction.fps)
                guard let drawn = Renderer.shared.title(title, frame: size, words: shown) else { return nil }
                item = drawn
            case .picture(let url):
                // 5000 pixels is enough for 4K and keeps memory use reasonable.
                let detail = min(5000, Int(max(size.width, size.height) * layer.pictureDetail))
                guard let picture = Renderer.shared.picture(url, maxPixels: detail) else { return nil }
                item = Drawing(content: .picture(picture), transform: .identity)
            case .track(let id, let transform, let natural):
                guard let buffer = request.sourceFrame(byTrackID: id) else { return nil }
                item = Compositor.upright(buffer, transform, natural)
            }
            return layer.arranged(item, in: size, at: now)
        }
        try Renderer.shared.draw(items, into: output, highQuality: instruction.highQuality)
        // So that players and exports know these are ordinary video colours.
        CVBufferSetAttachments(output, [
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2] as CFDictionary, .shouldPropagate)
        return output
    }

    /// Applies the rotation stored in the file (phones record sideways) and any non-square pixels.
    private static func upright(_ buffer: CVPixelBuffer, _ t: CGAffineTransform, _ natural: CGSize) -> Drawing {
        let stretch = CGAffineTransform(scaleX: natural.width / CGFloat(max(1, CVPixelBufferGetWidth(buffer))),
                                        y: natural.height / CGFloat(max(1, CVPixelBufferGetHeight(buffer))))
        // Files measure from the top, drawing measures from the bottom, hence the changed signs.
        let turn = CGAffineTransform(a: t.a, b: -t.b, c: -t.c, d: t.d, tx: 0, ty: 0)
        return Drawing(content: .frame(buffer), transform: stretch.concatenating(turn))
    }
}

// MARK: - Graphics check

/// Which of the two programs inside the app is running.
enum Chip {
    #if arch(arm64)
    static let isNative = true
    #else
    static let isNative = false
    #endif

    /// True when macOS is translating the Intel program on Apple silicon.
    static var isTranslated: Bool {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }

    static var description: String {
        if isNative { return "Apple silicon version" }
        return isTranslated ? "Intel version, through Rosetta" : "Intel version"
    }
}

enum GraphicsCheck {
    /// Runs in a separate process (`SimpleCut --graphics-check`), so a driver crash cannot take the app down.
    enum Result: Int32 { case good = 0, failed = 1, readsOnProcessor = 2 }

    /// First plain drawing, then drawing straight from decoded video.
    static func runHere() -> Result {
        guard drawsWell() else { return .failed }
        return readsVideo() ? .good : .readsOnProcessor
    }

    /// One flat colour in the decoder's own format, which must come out as the right red, green and blue.
    private static func readsVideo() -> Bool {
        func make(_ format: OSType) -> CVPixelBuffer? {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1280, 720, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Int],
                                                         kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
            return made
        }
        guard let source = make(VideoValues.format), let output = make(kCVPixelFormatType_32BGRA) else { return false }
        CVPixelBufferLockBaseAddress(source, [])
        if let light = CVPixelBufferGetBaseAddressOfPlane(source, 0), let tint = CVPixelBufferGetBaseAddressOfPlane(source, 1) {
            memset(light, 110, CVPixelBufferGetBytesPerRowOfPlane(source, 0) * CVPixelBufferGetHeightOfPlane(source, 0))
            memset_pattern4(tint, [90, 170, 90, 170] as [UInt8], CVPixelBufferGetBytesPerRowOfPlane(source, 1) * CVPixelBufferGetHeightOfPlane(source, 1))
        }
        CVPixelBufferUnlockBaseAddress(source, [])
        CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let renderer = Renderer()
        renderer.setGPU(true)
        guard (try? renderer.draw([Drawing(content: .frame(source), transform: .identity)], into: output, highQuality: false)) != nil,
              renderer.isUsingGPU else { return false }
        CVPixelBufferLockBaseAddress(output, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(output)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let found = (0..<3).map { Int(base[360 * CVPixelBufferGetBytesPerRow(output) + 640 * 4 + $0]) }
        guard zip(found, [29, 95, 185]).allSatisfy({ abs($0 - $1) <= 4 }) else {
            print("Decoded video came out as \(found), expected [29, 95, 185]")
            return false
        }
        return true
    }

    /// Draws known colours and reads them back.
    private static func drawsWell() -> Bool {
        let width = 1280, height = 720
        func buffer() -> CVPixelBuffer? {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Int],
                                 kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
            return made
        }
        guard let source = buffer(), let output = buffer() else { return false }
        let colour: [UInt8] = [200, 100, 50, 255]
        CVPixelBufferLockBaseAddress(source, [])
        memset_pattern4(CVPixelBufferGetBaseAddress(source)!, colour, CVPixelBufferGetBytesPerRow(source) * height)
        CVPixelBufferUnlockBaseAddress(source, [])

        let renderer = Renderer()
        renderer.setGPU(true)
        // Covers x 320–960 and y 180–540; everything else must be black. Drawn solid, then half faded.
        var item = Drawing(content: .frame(source), transform: CGAffineTransform(a: 0.5, b: 0, c: 0, d: 0.5, tx: 320, ty: 180))
        for (highQuality, opacity) in [(false, 1.0), (true, 1.0), (false, 0.5)] {
            item.opacity = opacity
            let colour = opacity == 1 ? colour : [100, 50, 25, 255]
            guard (try? renderer.draw([item], into: output, highQuality: highQuality)) != nil, renderer.isUsingGPU else {
                print("The graphics chip reported an error.")
                return false
            }
            CVPixelBufferLockBaseAddress(output, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(output)?.assumingMemoryBound(to: UInt8.self) else { return false }
            let row = CVPixelBufferGetBytesPerRow(output)
            for (x, y, expected) in [(20, 20, [0, 0, 0, 255]), (640, 360, colour), (330, 190, colour),
                                     (950, 530, colour), (1200, 700, [0, 0, 0, 255])] {
                let found = (0..<4).map { base[y * row + x * 4 + $0] }
                guard zip(found, expected).allSatisfy({ abs(Int($0) - Int($1)) <= 3 }) else {
                    print("Wrong colour at \(x), \(y): \(found), expected \(expected)")
                    return false
                }
            }
        }
        return true
    }

    /// Starts the check in a separate process and waits up to 30 seconds for it.
    static func runSeparately() async -> Result {
        await SeparateCheck.run(["--graphics-check"], limit: 30).flatMap(Result.init) ?? .failed
    }
}
