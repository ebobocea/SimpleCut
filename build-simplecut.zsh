#!/bin/zsh
# Builds SimpleCut.app and SimpleCut.dmg on the Desktop. Run with:  zsh build-simplecut.zsh
# Needs only Apple's Command Line Tools. Add --no-test to skip the self-test.
setopt err_exit no_unset pipe_fail

fail() { print -u2 -- "\nSTOPPED: $1"; exit 1 }

TOOLS=/Library/Developer/CommandLineTools
[[ -x $TOOLS/usr/bin/swiftc ]] || fail "Apple's Command Line Tools are missing. Run:  xcode-select --install"
export DEVELOPER_DIR=$TOOLS

# Use the newest installed SDK that supports both Intel and Apple silicon. Apple lists the latter as arm64 or arm64e.
SDK=""
for candidate in $TOOLS/SDKs/MacOSX<->.<->.sdk(NnOn/) $TOOLS/SDKs/MacOSX.sdk(N); do
  found=$candidate/usr/lib/swift/Swift.swiftmodule
  if [[ -e $found/x86_64-apple-macos.swiftinterface ]] \
    && [[ -e $found/arm64-apple-macos.swiftinterface || -e $found/arm64e-apple-macos.swiftinterface ]]; then SDK=$candidate; break; fi
done
[[ -n $SDK ]] || fail "No installed macOS SDK supports both Intel and Apple silicon Macs. Update the Command Line Tools in Software Update."

APP="$HOME/Desktop/SimpleCut.app"
DMG="$HOME/Desktop/SimpleCut.dmg"
if [[ -e $APP ]]; then
  [[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null) == app.simplecut.SimpleCut ]] \
    || fail "There is already something else called SimpleCut.app on the Desktop. Move it first."
  pgrep -qf "$APP/Contents/MacOS/SimpleCut" && fail "SimpleCut is open. Quit it, then run this again."
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/simplecut.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src" "$WORK/icon.iconset" "$WORK/disk/SimpleCut.app/Contents/MacOS" "$WORK/disk/SimpleCut.app/Contents/Resources"
NEW="$WORK/disk/SimpleCut.app"

cat > "$WORK/src/Adjust.swift" <<'SIMPLECUT_END'
import CoreGraphics
import CoreImage
import Foundation

/// Picture settings, each from -1 to 1 with 0 meaning unchanged.
struct Adjustment: Codable, Hashable {
    var brightness = 0.0, contrast = 0.0, colour = 0.0, warmth = 0.0
    var isPlain: Bool { self == Adjustment() }

    /// One 3×3 matrix and an offset, used in exactly the same way by both kinds of drawing.
    var matrix: (rows: [SIMD3<Float>], offset: Float) {
        let c = contrast >= 0 ? 1 + contrast : 1 + contrast * 0.8
        let s = max(0, 1 + colour)
        let grey = [0.2126, 0.7152, 0.0722], warm = [1 + 0.25 * warmth, 1, 1 - 0.25 * warmth]
        var rows: [SIMD3<Float>] = []
        for row in 0..<3 {
            var values = SIMD3<Float>()
            for column in 0..<3 {
                let mixed: Double = (1 - s) * grey[column] + (row == column ? s : 0)
                values[column] = Float(c * warm[row] * mixed)
            }
            rows.append(values)
        }
        return (rows, Float(0.5 - 0.5 * c + brightness * 0.4))
    }
}

/// Makes one colour see-through. Works on the hue, so light and dark parts of an uneven screen both go.
struct GreenScreen: Codable, Hashable {
    var red = 0.1, green = 0.75, blue = 0.2
    var strength = 0.5            // how much counts as the screen colour
    var softness = 0.3            // how gently edges fade
    static let greenDefault = GreenScreen()
    static let blueDefault = GreenScreen(red: 0.1, green: 0.25, blue: 0.85)

    private static func chroma(_ c: SIMD3<Float>) -> (y: Float, c: SIMD2<Float>) {
        let y = 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
        return (y, SIMD2((c.z - y) * 0.564, (c.x - y) * 0.713))
    }

    struct Key {
        var direction: SIMD2<Float>
        var low: Float, high: Float

        /// The colour with the screen's tint removed, and how solid it is.
        @inline(__always) func apply(_ c: SIMD3<Float>) -> (SIMD3<Float>, Float) {
            let (y, chroma) = GreenScreen.chroma(c)
            let along = chroma.x * direction.x + chroma.y * direction.y
            guard along > 0 else { return (c, 1) }
            let across = abs(chroma.x * direction.y - chroma.y * direction.x)
            let amount = (along - across) / max(0.15, max(c.x, max(c.y, c.z)))
            let t = min(1, max(0, (amount - low) / (high - low)))
            let clean = chroma - direction * along
            let r = y + clean.y / 0.713, b = y + clean.x / 0.564
            let g = (y - 0.299 * r - 0.114 * b) / 0.587
            return (SIMD3(min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b))), 1 - t * t * (3 - 2 * t))
        }
    }
    var key: Key {
        let c = GreenScreen.chroma(SIMD3(Float(red), Float(green), Float(blue))).c
        let length = max(0.001, (c.x * c.x + c.y * c.y).squareRoot())
        let low = Float(0.35 - 0.3 * min(1, max(0, strength)))
        return Key(direction: c / length, low: low, high: low + 0.02 + 0.2 * Float(min(1, max(0, softness))))
    }

    /// The same rule as a table for Core Image's built-in colour cube.
    var cube: Data {
        let size = 32, key = key
        var values = [Float]()
        values.reserveCapacity(size * size * size * 4)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let (c, alpha) = key.apply(SIMD3(Float(r), Float(g), Float(b)) / Float(size - 1))
            values += [c.x * alpha, c.y * alpha, c.z * alpha, alpha]
        } } }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Colour changes for one drawn item.
struct Filter {
    var adjustment: Adjustment?
    var key: GreenScreen?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cubes: [GreenScreen: Data] = [:]

    func onGPU(_ image: CIImage) -> CIImage {
        var result = image
        if let key {
            let data = Filter.lock.withLock { () -> Data in
                if let known = Filter.cubes[key] { return known }
                if Filter.cubes.count > 20 { Filter.cubes = [:] }
                let made = key.cube
                Filter.cubes[key] = made
                return made
            }
            result = result.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": 32, "inputCubeData": data])
        }
        if let adjustment {
            let (rows, offset) = adjustment.matrix
            func vector(_ row: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(row.x), y: CGFloat(row.y), z: CGFloat(row.z), w: 0) }
            result = result.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": vector(rows[0]), "inputGVector": vector(rows[1]), "inputBVector": vector(rows[2]),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: CGFloat(offset), y: CGFloat(offset), z: CGFloat(offset), w: 0)])
                .applyingFilter("CIColorClamp")
        }
        return result
    }

    /// Changes 32-bit pixels in place, sharing the rows between the processor's cores.
    func onProcessor(_ base: UnsafeMutablePointer<UInt8>, width: Int, height: Int, rowBytes: Int) {
        let key = key?.key, matrix = adjustment?.matrix
        nonisolated(unsafe) let base = base
        let strips = 8
        DispatchQueue.concurrentPerform(iterations: strips) { strip in
            for y in (height * strip / strips)..<(height * (strip + 1) / strips) {
                var pixel = base + y * rowBytes
                for _ in 0..<width {
                    let a = Float(pixel[3])
                    if a > 0 {
                        var colour = SIMD3<Float>(Float(pixel[2]), Float(pixel[1]), Float(pixel[0]))
                        colour = simdClamp(colour / a)
                        var alpha = a / 255
                        if let key {
                            let (clean, solid) = key.apply(colour)
                            colour = clean
                            alpha *= solid
                        }
                        if let matrix {
                            let r: Float = (matrix.rows[0] * colour).sum() + matrix.offset
                            let g: Float = (matrix.rows[1] * colour).sum() + matrix.offset
                            let b: Float = (matrix.rows[2] * colour).sum() + matrix.offset
                            colour = simdClamp(SIMD3<Float>(r, g, b))
                        }
                        let full: Float = alpha * 255
                        let out: SIMD3<Float> = colour * full
                        pixel[0] = UInt8(min(255, out.z + 0.5))
                        pixel[1] = UInt8(min(255, out.y + 0.5))
                        pixel[2] = UInt8(min(255, out.x + 0.5))
                        pixel[3] = UInt8(min(255, full + 0.5))
                    }
                    pixel += 4
                }
            }
        }
    }
}

@inline(__always) private func simdClamp(_ c: SIMD3<Float>) -> SIMD3<Float> {
    c.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
}

extension CGImage {
    /// Average colour of part of the image, given as shares from the top left.
    func averageColour(_ part: CGRect) -> (Double, Double, Double)? {
        let area = CGRect(x: part.minX * CGFloat(width), y: part.minY * CGFloat(height),
                          width: max(1, part.width * CGFloat(width)), height: max(1, part.height * CGFloat(height)))
        guard let piece = cropping(to: area),
              let canvas = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        canvas.interpolationQuality = .high
        canvas.draw(piece, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        guard let data = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var sum = (0.0, 0.0, 0.0)
        for i in 0..<64 {
            sum.0 += Double(data[i * 4]); sum.1 += Double(data[i * 4 + 1]); sum.2 += Double(data[i * 4 + 2])
        }
        return (sum.0 / 64 / 255, sum.1 / 64 / 255, sum.2 / 64 / 255)
    }

    /// Turned clockwise by quarter turns.
    func turned(_ turns: Int) -> CGImage {
        let turns = ((turns % 4) + 4) % 4
        guard turns != 0 else { return self }
        let w = turns % 2 == 0 ? width : height, h = turns % 2 == 0 ? height : width
        guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return self }
        canvas.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        canvas.rotate(by: -CGFloat(turns) * .pi / 2)
        canvas.draw(self, in: CGRect(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2, width: CGFloat(width), height: CGFloat(height)))
        return canvas.makeImage() ?? self
    }
}
SIMPLECUT_END
cat > "$WORK/src/AdjustPanel.swift" <<'SIMPLECUT_END'
import SwiftUI

/// Settings that belong to the clip itself. With several clips selected, they change together.
struct AdjustPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let clip = model.adjustable.last {
            VStack(alignment: .leading, spacing: 14) {
                Text(model.adjustable.count > 1 ? "Changing \(model.adjustable.count) clips together" : clip.displayName)
                    .font(.subheadline).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                if clip.kind != .audio { picture(clip) }
                if model.project.hasSound(clip) { sound(clip) }
                if clip.kind == .video || clip.kind == .audio { speed(clip) }
                if clip.kind != .audio { greenScreen(clip) }
            }
        } else {
            Text("Select a clip on the timeline to change its volume, speed or colours.")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func heading(_ text: String) -> some View { Text(text).font(.headline) }

    @ViewBuilder private func sound(_ clip: Clip) -> some View {
        heading("Sound")
        slider("Volume", clip.volume, 0...2, neutral: 1, text: "\(Int((clip.volume * 100).rounded()))%") { $0.volume = $1 }
        if clip.volumePoints.isEmpty {
            Text("Or drag the line on the clip. ⌘-click the line to add points.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack {
                Text("\(clip.volumePoints.count) volume point\(clip.volumePoints.count == 1 ? "" : "s")").foregroundColor(.secondary)
                Spacer()
                Button("Remove Points") { model.removeAllPoints() }.controlSize(.small)
            }
        }
        HStack {
            Button("Even Out Volume") { model.evenOutVolume() }.disabled(model.isListening)
                .help("Makes the selected clips about equally loud. Select several to match them.")
            if model.isListening { ProgressView().controlSize(.small) }
        }
        Toggle("Lower this when someone speaks", isOn: Binding(get: { clip.lowers }, set: { on in
            model.adjust { if model.project.hasSound($0) { $0.lowers = on } }
        }))
        if model.canSplitAudio { Button("Split Audio from Video") { model.splitAudio() } }
        if clip.lowers {
            Text("It gets quieter whenever there is clear sound on the other clips, such as a voice-over.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Divider()
    }

    @ViewBuilder private func speed(_ clip: Clip) -> some View {
        heading("Speed")
        Picker("Speed", selection: Binding(get: { clip.speed }, set: { model.setSpeed($0) })) {
            ForEach(AppModel.speeds, id: \.self) { Text(AppModel.speedLabel($0)).tag($0) }
            if !AppModel.speeds.contains(clip.speed) { Text(AppModel.speedLabel(clip.speed)).tag(clip.speed) }
        }
        .labelsHidden()
        Divider()
    }

    @ViewBuilder private func picture(_ clip: Clip) -> some View {
        let now = clip.adjustment ?? Adjustment()
        heading("Shape")
        HStack(spacing: 6) {
            Button { model.startCrop() } label: { Label("Crop…", systemImage: "crop") }.disabled(!model.canCrop)
            Button { model.turnSelection() } label: { Label("Rotate", systemImage: "rotate.right") }.help("Turn a quarter turn clockwise")
            Button { model.toggleFill() } label: { Text(model.isFilling ? "Fit Inside" : "Fill Frame") }
                .help("Fill the whole frame with no black bars, losing the edges. Click again to show everything.")
        }
        Toggle("Blurred background instead of black bars", isOn: Binding(get: { model.isBlurring }, set: { _ in model.toggleBlur() }))
            .disabled(!model.canBlur)
        if clip.kind == .video {
            Button { model.freezeFrame() } label: { Label("Freeze Frame at Playhead", systemImage: "snowflake") }
                .help("Holds the picture at the playhead for 2 seconds. Change its length afterwards like any picture.")
        }
        Divider()
        HStack {
            heading("Colours")
            Spacer()
            Button("Reset") { model.adjust { $0.adjustment = nil } }.disabled(now.isPlain).controlSize(.small)
        }
        tone("Brightness", now, \.brightness)
        tone("Contrast", now, \.contrast)
        tone("Colour", now, \.colour)
        tone("Warmth", now, \.warmth)
        Divider()
    }

    private func tone(_ name: String, _ now: Adjustment, _ path: WritableKeyPath<Adjustment, Double>) -> some View {
        let shown = Int((now[keyPath: path] * 100).rounded())
        return slider(name, now[keyPath: path], -1...1, neutral: 0, text: shown == 0 ? "0" : String(format: "%+d", shown)) { clip, value in
            var changed = clip.adjustment ?? Adjustment()
            changed[keyPath: path] = value
            clip.adjustment = changed.isPlain ? nil : changed
        }
    }

    @ViewBuilder private func greenScreen(_ clip: Clip) -> some View {
        Toggle(isOn: Binding(get: { clip.greenScreen != nil }, set: { on in
            model.adjust { $0.greenScreen = on ? $0.greenScreen ?? .greenDefault : nil }
        })) { heading("Green screen") }
        if let key = clip.greenScreen {
            Text(model.project.track(of: clip.id) == .extra ? "The chosen colour becomes see-through."
                 : "Put this clip on the Extra video track, above the background you want.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Circle().fill(Color(red: key.red, green: key.green, blue: key.blue)).frame(width: 18, height: 18)
                    .overlay(Circle().stroke(Color.white.opacity(0.5))).accessibilityLabel("Screen colour")
                Button("Green") { model.setScreenColour(.greenDefault) }
                Button("Blue") { model.setScreenColour(.blueDefault) }
                Button("From Corner") { model.screenColourFromCorner() }
                    .help("Uses the colour in the top left corner of the clip, which suits most real screens best")
            }
            .controlSize(.small)
            slider("Strength", key.strength, 0...1, neutral: 0.5, text: "\(Int((key.strength * 100).rounded()))") { $0.greenScreen?.strength = $1 }
            slider("Soft edges", key.softness, 0...1, neutral: 0.3, text: "\(Int((key.softness * 100).rounded()))") { $0.greenScreen?.softness = $1 }
        }
    }

    /// Double-click the name to go back to the usual value.
    private func slider(_ name: String, _ value: Double, _ range: ClosedRange<Double>, neutral: Double, text: String,
                        _ change: @escaping (inout Clip, Double) -> Void) -> some View {
        HStack {
            Text(name).frame(width: 74, alignment: .leading)
                .onTapGesture(count: 2) { model.adjust { change(&$0, neutral) } }.help("Double-click to reset")
            Slider(value: Binding(get: { value }, set: { new in
                // Settles on the usual value when close to it.
                let settled = abs(new - neutral) < (range.upperBound - range.lowerBound) * 0.015 ? neutral : new
                model.adjust(key: name) { change(&$0, settled) }
            }), in: range).accessibilityLabel(name)
            Text(text).monospacedDigit().frame(width: 42, alignment: .trailing)
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/AnimatedGIF.swift" <<'SIMPLECUT_END'
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Turns a moving GIF into a video when it is imported, because the timeline can only play videos.
/// The video is kept in SimpleCut's own folder, so saved projects find it again. Its name includes a mark made from
/// the contents of the GIF: the same GIF is converted only once, and different ones never overwrite each other.
enum AnimatedGIF {
    static let shortest = 300                 // hundredths of a second; shorter GIFs are repeated until they last this long
    static let folderName = "Converted GIFs"
    static var usualFolder: URL { Storage.standard.folder.appendingPathComponent(folderName) }

    /// The GIF at a place, if it has more than one frame. Goes by what the file is, not by its name.
    static func source(_ url: URL) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier, CGImageSourceGetCount(source) > 1 else { return nil }
        return source
    }

    /// How long each frame stays, in hundredths of a second, which is how GIFs store it.
    /// Web browsers show frames that ask for 0 or 1 for 10 instead, and GIFs are made to look right there.
    static func delays(_ source: CGImageSource) -> [Int] {
        (0..<CGImageSourceGetCount(source)).map { i in
            let facts = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any], gif = facts?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let seconds = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
            let delay = Int((seconds * 100).rounded())
            return delay <= 1 ? 10 : delay
        }
    }

    /// Always whole repeats, so that it ends where it began.
    static func repeats(_ length: Int) -> Int { max(1, (shortest + length - 1) / max(1, length)) }

    /// Video needs even sides, and encoders refuse very small or very large pictures.
    /// Small ones are enlarged by a whole number, which keeps their pixels sharp.
    static func videoSize(_ width: Int, _ height: Int) -> (width: Int, height: Int, scale: Double) {
        var scale = 1.0
        if width < 128 || height < 72 {
            let wanted = max((127 + width) / width, (71 + height) / height)
            scale = Double(max(1, min(wanted, 4096 / max(width, height))))
        }
        scale = min(scale, 4096 / Double(max(width, height)), 2304 / Double(min(width, height)))
        func even(_ side: Int) -> Int { max(2, (Int((Double(side) * scale).rounded()) + 1) / 2 * 2) }
        return (even(width), even(height), scale)
    }

    /// The video for a GIF, made now unless it already exists.
    static func video(for url: URL, _ source: CGImageSource, in folder: URL) async throws -> URL {
        let mark = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(80))
        let target = folder.appendingPathComponent("\(name) \(mark).mov"), manager = FileManager.default
        if manager.fileExists(atPath: target.path) {
            if let tracks = try? await AVURLAsset(url: target).loadTracks(withMediaType: .video), !tracks.isEmpty { return target }
            try manager.removeItem(at: target)       // damaged, so make it again
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        // Written under another name first, so that a half-made video is never taken for a finished one.
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).mov")
        defer { try? manager.removeItem(at: temporary) }
        try await write(source, to: temporary)
        if !manager.fileExists(atPath: target.path) { try manager.moveItem(at: temporary, to: target) }
        return target
    }

    private static func write(_ source: CGImageSource, to url: URL) async throws {
        let delays = delays(source), length = delays.reduce(0, +)
        guard let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw SimpleCutError("Its first frame could not be read.") }
        let size = videoSize(first.width, first.height), area = CGRect(x: 0, y: 0, width: (Double(first.width) * size.scale).rounded(), height: (Double(first.height) * size.scale).rounded())
        let rate = Double(size.width * size.height) * min(30, Double(delays.count * 100) / Double(length)) * 0.4

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(min(40_000_000, max(2_000_000, rate))), AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 1, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = 600         // holds hundredths of a second exactly
        writer.movieTimeScale = 600
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        guard writer.canAdd(input) else { throw SimpleCutError("macOS cannot make a video of this size.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        writer.startSession(atSourceTime: .zero)
        do {
            var time = 0
            for _ in 0..<repeats(length) {
                for (i, delay) in delays.enumerated() {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? SimpleCutError("Video could not be written.") }
                        try await Task.sleep(nanoseconds: 2_000_000)
                    }
                    try autoreleasepool {
                        guard let pool = adaptor.pixelBufferPool, let frame = CGImageSourceCreateImageAtIndex(source, i, nil) else {
                            throw SimpleCutError("Frame \(i + 1) could not be read.")
                        }
                        var made: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                        guard let buffer = made else { throw SimpleCutError("There was not enough memory to write video.") }
                        try draw(frame, in: area, into: buffer, sharp: size.scale > 1)
                        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(time), timescale: 100)) else {
                            throw writer.error ?? SimpleCutError("Video could not be written.")
                        }
                    }
                    time += delay
                }
            }
            input.markAsFinished()
            // Gives the last frame its full time.
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(time), timescale: 100))
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SimpleCutError("Video could not be written.") }
    }

    /// Draws a frame over white. Where the sides had to be made even, the last row and column are repeated.
    private static func draw(_ frame: CGImage, in area: CGRect, into buffer: CVPixelBuffer, sharp: Bool) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let canvas = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row, space: Renderer.space, bitmapInfo: Renderer.layout) else {
            throw SimpleCutError("There was not enough memory to draw a frame.")
        }
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.interpolationQuality = sharp ? .none : .high
        // The spare row is at the bottom, so the picture starts above it.
        canvas.draw(frame, in: area.offsetBy(dx: 0, dy: CGFloat(height) - area.height))
        canvas.flush()
        if Int(area.width) < width {
            for y in 0..<height { memcpy(base + y * row + (width - 1) * 4, base + y * row + (width - 2) * 4, 4) }
        }
        if Int(area.height) < height { memcpy(base + (height - 1) * row, base + (height - 2) * row, width * 4) }
    }
}
SIMPLECUT_END
cat > "$WORK/src/AppModel.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Codecs.swift" <<'SIMPLECUT_END'
import AVFoundation
import VideoToolbox

/// How the picture is packed in an exported video.
enum ExportCodec: String, CaseIterable, Identifiable {
    case h264, hevc
    var id: String { rawValue }
    var label: String { self == .h264 ? "H.264" : "HEVC" }
    var type: CMVideoCodecType { self == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC }

    func preset(_ quality: ExportQuality) -> String {
        switch (self, quality) {
        case (.h264, .hd): return AVAssetExportPreset1920x1080
        case (.h264, .uhd): return AVAssetExportPreset3840x2160
        case (.hevc, .hd): return AVAssetExportPresetHEVC1920x1080
        case (.hevc, .uhd): return AVAssetExportPresetHEVC3840x2160
        }
    }
}

/// What this Mac can really export in HEVC, found by trying it.
struct HEVCSupport: Equatable {
    enum Result: Int32 { case none = 1, processor = 20, hardware = 21 }
    var hd = Result.none, uhd = Result.none

    func result(_ quality: ExportQuality) -> Result { quality == .hd ? hd : uhd }
    /// H.264 always works, so it is used whenever HEVC does not.
    func usable(_ wanted: ExportCodec, _ quality: ExportQuality) -> ExportCodec { result(quality) == .none ? .h264 : wanted }
}

/// macOS may list an encoder that then fails, so this makes a tiny film and looks at it.
/// Like the graphics check it runs in a separate process (`SimpleCut --hevc-check hd`), once for each size.
enum HEVCCheck {
    static func runHere(_ quality: ExportQuality) async -> HEVCSupport.Result {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCut-hevc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            if let problem = try await problem(quality, folder) {
                print("HEVC in \(quality.label): \(problem)")
                return .none
            }
        } catch {
            print("HEVC in \(quality.label): \(error)")
            return .none
        }
        return hasHardware ? .hardware : .processor
    }

    /// What is wrong with a trial film, or nil if it is good.
    private static func problem(_ quality: ExportQuality, _ folder: URL) async throws -> String? {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let film = folder.appendingPathComponent("grey.mov"), output = folder.appendingPathComponent("trial.mp4")
        try await Filler.writeVideo(to: film, size: CGSize(width: 640, height: 360), fps: 25, frames: 5) { _ in 150 }
        let item = try await Importer.item(for: film)
        var project = Project()
        project.fps = 25
        project.remember(item)
        project.insertMain(project.newClip(for: item), at: 0)
        try await Exporter().export(project, quality: quality, codec: .hevc, to: output) { _ in }

        let asset = AVURLAsset(url: output)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return "no picture" }
        let size = try await track.load(.naturalSize), found = try await codec(of: track)
        guard size == quality.size(project.shape), found == ExportCodec.hevc.type else { return "wrong size or codec, \(size) \(found ?? 0)" }
        let image = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(value: 1, timescale: 25)).image
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return "no drawing" }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0..<3].allSatisfy { abs(Int($0) - 150) <= 12 } ? nil : "wrong colour, \(pixel)"
    }

    static func codec(of track: AVAssetTrack) async throws -> CMVideoCodecType? {
        try await track.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType)
    }

    /// Whether macOS lists a hardware encoder for HEVC.
    static let hasHardware: Bool = {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[CFString: Any]] else { return false }
        return encoders.contains {
            ($0[kVTVideoEncoderList_CodecType] as? UInt32) == kCMVideoCodecType_HEVC
                && ($0[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool) == true
        }
    }()

    static func runSeparately() async -> HEVCSupport {
        func result(_ quality: ExportQuality) async -> HEVCSupport.Result {
            let status = await SeparateCheck.run(["--hevc-check", quality.rawValue], limit: quality == .hd ? 40 : 90)
            return status.flatMap(HEVCSupport.Result.init) ?? .none
        }
        let hd = await result(.hd)
        // A Mac that cannot make 1080p has no chance at 4K.
        return HEVCSupport(hd: hd, uhd: hd == .none ? .none : await result(.uhd))
    }
}

/// Runs this program again with other arguments, so that a crash there cannot take the app down.
enum SeparateCheck {
    /// The exit status, or nil if it crashed, hung or did not start.
    static func run(_ arguments: [String], limit: TimeInterval) async -> Int32? {
        guard let program = Bundle.main.executableURL else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = program
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
                let deadline = Date().addingTimeInterval(limit)
                while process.isRunning && Date() < deadline { usleep(50_000) }
                if process.isRunning {
                    process.terminate()
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: process.terminationReason == .exit ? process.terminationStatus : nil)
            }
        }
    }
}

extension AppModel {
    /// The format an export will really use.
    var codec: ExportCodec { hevc?.usable(exportCodec, exportQuality) ?? .h264 }
    var offersHEVC: Bool { hevc.map { $0.result(exportQuality) != .none } ?? false }

    /// The first time the Export window opens on this version of macOS, tries HEVC. After that the answer is remembered.
    func checkHEVC() {
        guard hevc == nil, !isCheckingHEVC else { return }
        let defaults = UserDefaults.standard
        let version = ProcessInfo.processInfo.operatingSystemVersionString + " / hevc 1" + (Chip.isNative ? " / arm64" : "")
        if defaults.string(forKey: "hevcCheckVersion") == version {
            func saved(_ key: String) -> HEVCSupport.Result { HEVCSupport.Result(rawValue: Int32(defaults.integer(forKey: key))) ?? .none }
            hevc = HEVCSupport(hd: saved("hevcCheckHD"), uhd: saved("hevcCheckUHD"))
            return
        }
        isCheckingHEVC = true
        Task {
            await estimateTask?.value        // the size estimate is what people look at first
            let found = await HEVCCheck.runSeparately()
            defaults.set(version, forKey: "hevcCheckVersion")
            defaults.set(Int(found.hd.rawValue), forKey: "hevcCheckHD")
            defaults.set(Int(found.uhd.rawValue), forKey: "hevcCheckUHD")
            hevc = found
            isCheckingHEVC = false
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Collect.swift" <<'SIMPLECUT_END'
import AppKit
import Foundation

/// Saves a project together with copies of everything it uses, in one folder that can be moved to another Mac.
enum Collector {
    static let filesFolder = "Files"

    /// Copies what is not there yet and writes the project beside it. Returns the new project file.
    /// `progress` is told how much is done, from 0 to 1, and answers false to stop.
    static func collect(_ project: Project, named name: String, into folder: URL, storage: Storage,
                        progress: (Double, String) -> Bool = { _, _ in true }) throws -> URL {
        let manager = FileManager.default
        let missing = project.media.filter(\.isMissing).map(\.name)
        guard missing.isEmpty else {
            throw SimpleCutError("These files are missing, so nothing was copied:\n" + missing.joined(separator: "\n"))
        }
        let files = folder.appendingPathComponent(filesFolder)
        func size(_ path: String) -> Int64 { ((try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0 }
        func isInside(_ path: String) -> Bool { path.hasPrefix(files.path + "/") }

        // One copy per file, however often it is used.
        var sources: [String] = []
        // Files that only wait in the library come along too, unless they are gone.
        let waiting = (project.library ?? []).filter { !$0.isMissing }
        for item in project.media + waiting where !sources.contains(item.path) && !isInside(item.path) { sources.append(item.path) }
        let total = sources.reduce(0) { $0 + size($1) }
        let parent = manager.fileExists(atPath: folder.path) ? folder : folder.deletingLastPathComponent()
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, free < total + 50_000_000 {
            throw SimpleCutError("There is not enough space there. The files need \(sizeText(total)), and \(sizeText(free)) is free.")
        }
        let isNew = !manager.fileExists(atPath: folder.path)
        try manager.createDirectory(at: files, withIntermediateDirectories: true)
        var copied: [String: String] = [:], made: [URL] = []
        do {
            var done: Int64 = 0
            for path in sources {
                let source = URL(fileURLWithPath: path)
                guard progress(total > 0 ? Double(done) / Double(total) : 0, source.lastPathComponent) else { throw CancellationError() }
                let base = source.deletingPathExtension().lastPathComponent, kind = source.pathExtension
                var target = files.appendingPathComponent(source.lastPathComponent), number = 2
                while manager.fileExists(atPath: target.path) {
                    target = files.appendingPathComponent("\(base) \(number)" + (kind.isEmpty ? "" : "." + kind))
                    number += 1
                }
                made.append(target)
                try manager.copyItem(at: source, to: target)
                copied[path] = target.path
                done += size(path)
            }
            var result = project
            func moved(_ item: MediaItem) -> MediaItem {
                guard let path = copied[item.path] else { return item }
                var item = item
                item.path = path
                item.bookmark = try? URL(fileURLWithPath: path).bookmarkData()
                return item
            }
            result.media = result.media.map(moved)
            result.library = result.library?.map(moved)
            let file = folder.appendingPathComponent(name + ".simplecut")
            try storage.saveProject(result, to: file)
            _ = progress(1, "")
            return file
        } catch {
            // Leave nothing half-finished behind, and touch only what was made here.
            for url in made { try? manager.removeItem(at: url) }
            if isNew { try? manager.removeItem(at: folder) }
            throw error
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        let format = ByteCountFormatter()
        format.countStyle = .file
        format.allowsNonnumericFormatting = false
        return format.string(fromByteCount: bytes)
    }
}

extension Project {
    /// Notes where files lie beside the project, so they are found when the whole folder is moved.
    func notingPlaces(besides folder: URL) -> Project {
        var result = self
        result.format = neededFormat
        let start = folder.standardizedFileURL.path + "/"
        func noted(_ item: MediaItem) -> MediaItem {
            let path = URL(fileURLWithPath: item.path).standardizedFileURL.path
            var item = item
            item.relative = path.hasPrefix(start) ? String(path.dropFirst(start.count)) : nil
            return item
        }
        result.media = result.media.map(noted)
        result.library = result.library?.map(noted)
        return result
    }

    /// The opposite, after opening: files beside the project come first, then the place they had before.
    mutating func findFiles(besides folder: URL) {
        func found(_ item: MediaItem) -> MediaItem {
            var item = item
            if let relative = item.relative {
                let near = folder.appendingPathComponent(relative)
                if FileManager.default.fileExists(atPath: near.path) { item.path = near.path }
            }
            item.relative = nil
            item.refreshLocation()
            return item
        }
        media = media.map(found)
        library = library?.map(found)
    }
}

extension AppModel {
    func saveWithFiles() {
        guard hasWork else { return }
        let panel = NSSavePanel()
        panel.title = "Save with All Files"
        panel.message = "SimpleCut makes a folder with the project and a copy of every video, sound and picture in its library."
        panel.nameFieldLabel = "Folder name:"
        panel.nameFieldStringValue = projectName
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        // The panel offers to replace things, but a folder may hold much more than an old copy of this project.
        let name = folder.lastPathComponent, own = folder.appendingPathComponent(name + ".simplecut")
        if FileManager.default.fileExists(atPath: folder.path), !FileManager.default.fileExists(atPath: own.path) {
            errorMessage = "“\(name)” already exists there and is not a SimpleCut project folder, so it was left alone. Choose another name."
            return
        }
        pause()
        let project = wholeProject, storage = storage
        copying = CopyProgress(done: 0, name: "")
        let stopper = Stopper()
        copyStopper = stopper
        Task {
            do {
                let file = try await Task.detached(priority: .userInitiated) {
                    try Collector.collect(project, named: name, into: folder, storage: storage) { done, name in
                        Task { @MainActor in if self.copying != nil { self.copying = CopyProgress(done: done, name: name) } }
                        return !stopper.isStopped
                    }
                }.value
                copying = nil
                openCollected(file)
            } catch {
                copying = nil
                if !(error is CancellationError) { errorMessage = "The project was not saved with its files.\n\(error.localizedDescription)" }
            }
        }
    }
}

struct CopyProgress: Equatable { var done: Double; var name: String }

final class Stopper: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
}
SIMPLECUT_END
cat > "$WORK/src/ColourCheck.swift" <<'SIMPLECUT_END'
import AVFoundation

/// `SimpleCut --colour-check` shows how greys come through on this Mac, for videos with and without a colour label,
/// and at each step on the way. It takes a few seconds and touches nothing of the user's.
enum ColourCheck {
    static let greys: [UInt8] = [20, 27, 60, 100, 150, 210]

    /// Hands back source frames without converting them, to see what the video decoder itself delivers.
    private final class Probe: NSObject, AVVideoCompositing, @unchecked Sendable {
        nonisolated(unsafe) static var seen: [Int] = []
        nonisolated(unsafe) static var label = "none"
        var sourcePixelBufferAttributes: [String: Any]? {
            [kCVPixelBufferPixelFormatTypeKey as String: [Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)]]
        }
        var requiredPixelBufferAttributesForRenderContext: [String: Any] { [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)] }
        func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            for id in request.sourceTrackIDs {
                guard let buffer = request.sourceFrame(byTrackID: id.int32Value), CVPixelBufferGetWidth(buffer) >= 640 else { continue }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) {
                    let y = Int(base[CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + CVPixelBufferGetWidth(buffer) / 2])
                    Probe.seen.append(Int((Double(y - 16) * 255 / 219).rounded()))
                }
                CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
                Probe.label = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String ?? "none"
            }
            if let blank = request.renderContext.newPixelBuffer() { request.finish(withComposedVideoFrame: blank) }
            else { request.finish(with: SimpleCutError("No memory")) }
        }
    }

    static func write(_ url: URL, labelled: Bool) async throws {
        try await Filler.writeVideo(to: url, size: CGSize(width: 640, height: 360), fps: 25, frames: greys.count * 10, labelled: labelled) { greys[$0 / 10] }
    }

    private static func project(_ url: URL) async throws -> Project {
        let item = try await Importer.item(for: url)
        var project = Project()
        project.fps = 25
        project.remember(item)
        project.insertMain(project.newClip(for: item), at: 0)
        return project
    }

    static func read(_ asset: AVAsset, _ composition: AVVideoComposition?) async throws -> [Int] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Int] = []
        for i in greys.indices {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(i * 20 + 11), timescale: 50)).image
            guard let canvas = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                         space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            result.append(Int(canvas.data!.assumingMemoryBound(to: UInt8.self)[132]))
        }
        return result
    }

    /// Greys as the preview shows them. `oldWay` asks for a conversion whether or not it is needed, as versions before 0.8.3 did.
    static func preview(_ url: URL, oldWay: Bool = false) async throws -> [Int] {
        let built = try await Builder.build(try await project(url), size: CGSize(width: 1280, height: 720), highQuality: false)
        if oldWay {
            target(built.videoComposition)
            built.videoComposition.customVideoCompositorClass = Compositor.self
        }
        return try await read(built.composition, built.videoComposition)
    }

    private static func target(_ video: AVMutableVideoComposition) {
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    }

    /// Exports and reads back the greys and the label.
    static func export(_ url: URL, codec: ExportCodec = .h264, to output: URL) async throws -> (greys: [Int], label: String?) {
        try await Exporter().export(try await project(url), quality: .hd, codec: codec, to: output) { _ in }
        let asset = AVURLAsset(url: output)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return ([], nil) }
        return (try await read(asset, nil), try await SourceInfo.label(track).transfer)
    }

    static func run() async -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCutColour-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            print("COLOUR CHECK, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
            print("  Wanted                      \(greys.map(Int.init))")
            for labelled in [true, false] {
                let url = folder.appendingPathComponent(labelled ? "labelled.mov" : "plain.mov")
                try await write(url, labelled: labelled)
                print(labelled ? "Video with a colour label, like most cameras" : "Video without a label")
                print("  In the file                 \(try await read(AVURLAsset(url: url), nil))")
                let built = try await Builder.build(try await project(url), size: CGSize(width: 1280, height: 720), highQuality: false)
                for hasTarget in [true, false] {
                    let probe = built.videoComposition.mutableCopy() as! AVMutableVideoComposition
                    probe.customVideoCompositorClass = Probe.self
                    if hasTarget { target(probe) }
                    Probe.seen = []
                    _ = try await read(built.composition, probe)
                    print("  Decoder, \(hasTarget ? "target set  " : "no target   ")       \(Probe.seen.prefix(greys.count).map { $0 }) (\(Probe.label))")
                }
                print("  Preview, old way            \(try await preview(url, oldWay: true))")
                print("  Preview now                 \(try await preview(url))")
                let made = try await export(url, to: folder.appendingPathComponent(labelled ? "labelled.mp4" : "plain.mp4"))
                print("  Exported                    \(made.greys) (\(made.label ?? "no label"))")
            }
            return true
        } catch { print("The colour check stopped: \(error)"); return false }
    }
}
SIMPLECUT_END
cat > "$WORK/src/CropView.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Effects.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/EffectsPanel.swift" <<'SIMPLECUT_END'
import SwiftUI

enum PanelTab: String { case transitions, effects, adjust, info }

struct EffectsPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Panel", selection: $model.panelTab) {
                    Text("Transitions").tag(PanelTab.transitions)
                    Text("Effects").tag(PanelTab.effects)
                    Text("Adjust").tag(PanelTab.adjust)
                    Text("Info").tag(PanelTab.info)
                }
                .pickerStyle(.segmented).labelsHidden()
                Button { model.showsEffects = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Hide this panel").accessibilityLabel("Hide panel")
            }
            .padding(.horizontal, 12).frame(height: 40)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch model.panelTab {
                    case .transitions: transitions
                    case .effects: effects
                    case .adjust: AdjustPanel(model: model)
                    case .info: InfoPanel(model: model)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            // Kept in sight below the tiles, so nothing about the selected clip needs scrolling to find.
            if model.panelTab == .adjust || model.panelTab == .info {} else if let clip = model.selectedClip {
                Divider()
                VStack(alignment: .leading, spacing: 10) { settings(clip) }.padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if model.selected.count > 1 {
                Divider()
                HStack {
                    Text("\(model.selected.count) clips selected")
                    Spacer()
                    Button("Remove All Effects") { model.removeEffectsFromSelection() }
                        .disabled(!model.selected.contains(where: model.project.hasEffects))
                }
                .padding(12)
            }
        }
    }

    @ViewBuilder private var transitions: some View {
        section("Blend", Effect.blends)
        section("Slide: the next clip comes in", Effect.slides)
        section("Bounce: it drops in and settles", Effect.bounces)
        section("Reveal: it appears in place", Effect.reveals)
        length
        hint("Drag a tile near the join between two clips on the main track. Or select a clip and click a tile to use it at the end of that clip.")
        hint("The two clips overlap during a transition, so the video gets that much shorter.")
    }

    @ViewBuilder private var effects: some View {
        section("Titles", Effect.titles)
        section("Start and end of a clip", Effect.inOut)
        section("Picture movement", Effect.movements)
        section("Sound", Effect.sound)
        length
        hint(model.selection == nil ? "Select a clip, then click a tile. Or drag a tile onto a clip."
             : "Click a tile to use it on the selected clip, or drag it onto any clip.")
        Divider()
        AllPictures(model: model)
    }

    private var length: some View {
        HStack {
            Text(model.panelTab == .transitions ? "New transitions last" : "New fades and slides last")
            Spacer()
            SecondsField(seconds: model.fadeSeconds, name: "New effect length") { model.fadeSeconds = min(max($0, 0.1), 30) }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ name: String, _ effects: [Effect]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.subheadline).foregroundColor(.secondary)
            let columns = effects.count == 4 ? 2 : 3        // no tile left alone on a row
            ForEach(Array(stride(from: 0, to: effects.count, by: columns)), id: \.self) { first in
                HStack(alignment: .top, spacing: 8) {
                    ForEach(effects[first..<min(first + columns, effects.count)]) { effect in
                        EffectTile(effect: effect, isEnabled: model.canUse(effect)) { model.use(effect) }
                    }
                }
            }
        }
    }

    // MARK: The selected clip

    @ViewBuilder private func settings(_ clip: Clip) -> some View {
        Text("On this clip").font(.subheadline).foregroundColor(.secondary)
        if let title = clip.title { TitleSettings(model: model, id: clip.id, title: title).id(clip.id) }
        let shared = model.project.shared(clip.id)
        if shared.before > 0 { transition(clip.id, "Start: ", shared.before) }
        if shared.after > 0, let next = model.project.clipAfter(clip.id) { transition(next, "End: ", shared.after) }
        if let movement = clip.movement {
            HStack {
                Text(movement.label)
                Spacer()
                remove("movement") { $0.update(clip.id) { $0.movement = nil } }
            }
        }
        if clip.fills {
            HStack {
                Text("Fills the frame")
                Spacer()
                remove("fill") { $0.update(clip.id) { $0.fills = false } }
            }
        }
        if clip.blursBehind {
            HStack {
                Text("Blurred background")
                Spacer()
                remove("blurred background") { $0.update(clip.id) { $0.blursBehind = false } }
            }
        }
        if clip.crop != nil {
            HStack {
                Text("Cropped")
                Spacer()
                Button("Change…") { model.startCrop() }
                remove("crop") { $0.update(clip.id) { $0.crop = nil } }
            }
        }
        slide(clip, "Slide in", \.slideIn)
        slide(clip, "Slide out", \.slideOut)
        fade(clip, "Fade in", \.fadeIn)
        fade(clip, "Fade out", \.fadeOut)
        fade(clip, "Sound in", \.soundFadeIn)
        fade(clip, "Sound out", \.soundFadeOut)
        if isPlain(clip) && shared.before + shared.after == 0 { Text("Nothing yet.").foregroundColor(.secondary) }
    }

    private func isPlain(_ clip: Clip) -> Bool {
        clip.title == nil && clip.movement == nil && clip.crop == nil && !clip.fills && !clip.blursBehind && clip.slideIn == nil && clip.slideOut == nil
            && clip.fadeIn + clip.fadeOut + clip.soundFadeIn + clip.soundFadeOut == 0
    }

    private func remove(_ name: String, _ change: @escaping (inout Project) -> Void) -> some View {
        Button { model.edit { change(&$0) } } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.plain).help("Remove").accessibilityLabel("Remove " + name)
    }

    /// Changes one of a clip's times, typed in seconds, keeping it within the clip.
    private func setTime(_ id: UUID, _ seconds: Double, _ change: (inout Clip, Int) -> Void) {
        let frames = max(1, Int((min(seconds, 3600) * Double(model.project.fps)).rounded()))
        model.edit { $0.update(id) { clip in
            let limited = min(frames, clip.length)
            change(&clip, limited)
        } }
    }

    @ViewBuilder private func transition(_ id: UUID, _ place: String, _ length: Int) -> some View {
        if let kind = model.project.clip(id)?.transition?.kind {
            HStack {
                Text(place + kind.label)
                Spacer()
                SecondsField(seconds: Double(length) / Double(model.project.fps), name: "Transition length") { seconds in
                    setTime(id, seconds) { $0.transition?.frames = $1 }
                }
                .id("\(id) transition")
                remove("transition") { $0.update(id) { $0.transition = nil } }
            }
        }
    }

    @ViewBuilder private func slide(_ clip: Clip, _ name: String, _ path: WritableKeyPath<Clip, Slide?>) -> some View {
        if let slide = clip[keyPath: path] {
            HStack {
                Picker(name, selection: Binding(get: { slide.edge }, set: { edge in
                    model.edit { $0.update(clip.id) { $0[keyPath: path]?.edge = edge } }
                })) {
                    Text("Left").tag(Edge.left)
                    Text("Right").tag(Edge.right)
                    Text("Top").tag(Edge.top)
                    Text("Bottom").tag(Edge.bottom)
                }
                Spacer()
                SecondsField(seconds: Double(slide.frames) / Double(model.project.fps), name: name + " length") { seconds in
                    setTime(clip.id, seconds) { $0[keyPath: path]?.frames = $1 }
                }
                .id("\(clip.id) \(name)")
                remove(name.lowercased()) { $0.update(clip.id) { $0[keyPath: path] = nil } }
            }
        }
    }

    @ViewBuilder private func fade(_ clip: Clip, _ name: String, _ path: WritableKeyPath<Clip, Int>) -> some View {
        if clip[keyPath: path] > 0 {
            HStack {
                Text(name)
                Spacer()
                SecondsField(seconds: Double(clip[keyPath: path]) / Double(model.project.fps), name: name + " length") { seconds in
                    setTime(clip.id, seconds) { $0[keyPath: path] = $1 }
                }
                .id("\(clip.id) \(name)")
                remove(name.lowercased()) { $0.update(clip.id) { $0[keyPath: path] = 0 } }
            }
        }
    }
}

/// One length and movement for every picture in the project.
struct AllPictures: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("All pictures at once").font(.subheadline).foregroundColor(.secondary)
            HStack {
                Text("Each lasts")
                Spacer()
                SecondsField(seconds: model.pictureSeconds, name: "Length of every picture") {
                    model.pictureSeconds = min(max($0, 0.1), 600)
                }
            }
            Picker("Movement", selection: $model.pictureMovement) {
                Text("Mixed").tag("mixed")
                Text("None").tag("none")
                ForEach(Movement.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            Button("Apply to All Pictures") { model.applyToAllPictures() }.disabled(model.project.pictureIDs.isEmpty)
        }
    }
}

struct TitleSettings: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let title: Title

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: binding(\.text, key: "text"))
                .font(.body).frame(height: 64).accessibilityLabel("Title text")
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.gray.opacity(0.5)))
            Picker("Font", selection: binding(\.face)) {
                Text("System").tag(Title.Face.system)
                Text("Georgia").tag(Title.Face.georgia)
                Text("Helvetica").tag(Title.Face.helvetica)
                Text("Avenir").tag(Title.Face.avenir)
            }
            Picker("Colour", selection: binding(\.colour)) {
                Text("White").tag(Title.Colour.white)
                Text("Yellow").tag(Title.Colour.yellow)
                Text("Black").tag(Title.Colour.black)
            }
            Picker("Arrives", selection: Binding(get: { title.motion ?? .still }, set: { motion in
                model.edit { $0.update(id) { $0.title?.motion = motion == .still ? nil : motion } }
            })) {
                Text("All at once").tag(Title.Motion.still)
                Text("Word by word").tag(Title.Motion.words)
                Text("Growing").tag(Title.Motion.grow)
                Text("Rising").tag(Title.Motion.rise)
            }
            Picker("Place", selection: Binding<Title.Position?>(get: { title.place == nil ? title.position : nil }, set: { position in
                guard let position else { return }
                model.edit { $0.update(id) { $0.title?.position = position; $0.title?.place = nil } }
            })) {
                Text("Top").tag(Title.Position?.some(.top))
                Text("Centre").tag(Title.Position?.some(.centre))
                Text("Bottom").tag(Title.Position?.some(.bottom))
                if title.place != nil { Text("Placed by hand").tag(Title.Position?.none) }
            }
            Text("Or drag it on the picture. Drag a corner to resize it.").font(.caption).foregroundColor(.secondary)
            HStack {
                Text("Size")
                Slider(value: binding(\.size, key: "size"), in: 0.04...0.3).accessibilityLabel("Title size")
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<Title, Value>, key: String? = nil) -> Binding<Value> {
        Binding(get: { title[keyPath: path] }, set: { value in
            model.edit(key: key.map { "\($0) \(id)" }) { $0.update(id) { $0.title?[keyPath: path] = value } }
        })
    }
}

struct SecondsField: View {
    let seconds: Double
    let name: String
    let commit: (Double) -> Void

    var body: some View { LengthField(seconds: seconds, label: nil, name: name, commit: commit) }
}

// MARK: - Tiles

struct EffectTile: View {
    let effect: Effect
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            EffectPicture(effect: effect).frame(width: 74, height: 42).clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.2)))
            Text(effect.tileLabel).font(.caption).lineLimit(1).fixedSize()
        }
        .frame(width: 76)
        .opacity(isEnabled ? 1 : 0.45)
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { action() } }
        .onDrag { NSItemProvider(object: (TimelineNSView.effectPrefix + effect.rawValue) as NSString) }
        .help(effect.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(effect.label)
        .accessibilityHint(effect.help)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if isEnabled { action() } }
    }
}

/// Small drawn pictures; nothing here plays or renders video.
struct EffectPicture: View {
    let effect: Effect
    private let blue = Color(red: 0.2, green: 0.45, blue: 0.8)
    private let green = Color(red: 0.25, green: 0.65, blue: 0.42)

    var body: some View {
        switch effect {
        case .titleCentre: title(.center, 17)
        case .titleBottom: title(.bottom, 11)
        case .titleTop: title(.top, 11)
        case .fadeFromBlack: gradient([.black, blue])
        case .fadeToBlack: gradient([blue, .black])
        case .fadeThroughBlack: gradient([blue, .black, blue])
        case .dissolve:
            ZStack {
                blue
                LinearGradient(colors: [orange.opacity(0), orange], startPoint: .leading, endPoint: .trailing)
            }
        case .fromLeft: arrival("arrow.right", .leading)
        case .fromRight: arrival("arrow.left", .trailing)
        case .fromTop: arrival("arrow.down", .top)
        case .fromBottom: arrival("arrow.up", .bottom)
        case .bounceTop: bounce([CGPoint(x: 14, y: 2), CGPoint(x: 28, y: 36), CGPoint(x: 41, y: 16), CGPoint(x: 52, y: 36), CGPoint(x: 60, y: 28), CGPoint(x: 66, y: 36)])
        case .bounceLeft: bounce([CGPoint(x: 4, y: 7), CGPoint(x: 66, y: 15), CGPoint(x: 38, y: 22), CGPoint(x: 66, y: 28), CGPoint(x: 54, y: 32), CGPoint(x: 66, y: 36)])
        case .bounceRight: bounce([CGPoint(x: 70, y: 7), CGPoint(x: 8, y: 15), CGPoint(x: 36, y: 22), CGPoint(x: 8, y: 28), CGPoint(x: 20, y: 32), CGPoint(x: 8, y: 36)])
        case .circle: ZStack { blue; Circle().fill(orange).frame(width: 30, height: 30) }
        case .wipeLeft: wipe(.leading)
        case .wipeRight: wipe(.trailing)
        case .zoomThrough:
            ZStack {
                blue
                orange.frame(width: 28, height: 16)
                Rectangle().stroke(Color.white.opacity(0.5)).frame(width: 46, height: 26)
                Rectangle().stroke(Color.white.opacity(0.3)).frame(width: 62, height: 35)
            }
        case .slideIn: symbol("arrow.right.to.line")
        case .slideOut: symbol("arrow.right.square")
        case .zoomIn: symbol("plus.magnifyingglass")
        case .zoomOut: symbol("minus.magnifyingglass")
        case .moveLeft: symbol("arrow.left")
        case .moveRight: symbol("arrow.right")
        case .moveUp: symbol("arrow.up")
        case .moveDown: symbol("arrow.down")
        case .soundFadeIn: wedge(rising: true)
        case .soundFadeOut: wedge(rising: false)
        }
    }
    private var orange: Color { Color(red: 0.9, green: 0.5, blue: 0.2) }
    /// The next clip (orange) pushing in over the old one (blue).
    private func arrival(_ arrow: String, _ side: Alignment) -> some View {
        ZStack(alignment: side) {
            blue
            orange.frame(width: side == .leading || side == .trailing ? 37 : 74, height: side == .top || side == .bottom ? 21 : 42)
            Image(systemName: arrow).font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    /// The path of a bounce, ending in a ball at rest.
    private func bounce(_ points: [CGPoint]) -> some View {
        ZStack {
            blue
            Path { $0.addLines(points) }.stroke(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round, dash: [3, 2]))
            Circle().fill(orange).frame(width: 11, height: 11).position(points.last ?? .zero)
        }
    }
    /// The old clip uncovered from one side, with a clear edge.
    private func wipe(_ side: Alignment) -> some View {
        ZStack(alignment: side) {
            blue
            orange.frame(width: 37)
            Rectangle().fill(Color.white).frame(width: 2).frame(maxWidth: .infinity)
        }
    }
    private func symbol(_ name: String) -> some View {
        ZStack {
            Color(red: 0.42, green: 0.3, blue: 0.62)
            Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
        }
    }
    private func title(_ place: Alignment, _ size: CGFloat) -> some View {
        ZStack(alignment: place) {
            blue
            Text("Aa").font(.system(size: size, weight: .bold)).foregroundColor(.white).padding(4)
        }
    }
    private func gradient(_ colours: [Color]) -> some View {
        LinearGradient(colors: colours, startPoint: .leading, endPoint: .trailing)
    }
    private func wedge(rising: Bool) -> some View {
        ZStack {
            Color(white: 0.12)
            Path { path in
                path.move(to: CGPoint(x: rising ? 4 : 70, y: 21))
                path.addLine(to: CGPoint(x: rising ? 70 : 4, y: 5))
                path.addLine(to: CGPoint(x: rising ? 70 : 4, y: 37))
                path.closeSubpath()
            }
            .fill(green)
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Engine.swift" <<'SIMPLECUT_END'
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// The useful facts about a source file, loaded once.
struct SourceInfo: @unchecked Sendable {
    var asset: AVURLAsset
    var video: AVAssetTrack?
    var audio: AVAssetTrack?
    var videoRange = CMTimeRange.zero
    var audioRange = CMTimeRange.zero
    var size = CGSize.zero
    var transform = CGAffineTransform.identity
    var fps = 0.0
    /// True for HDR, wide-colour and old standard-definition videos, which say so in their label.
    var needsConversion = false

    /// What the file says about its colours. Many screen recordings and older files say nothing.
    static func label(_ track: AVAssetTrack) async throws -> (transfer: String?, primaries: String?) {
        guard let format = try await track.load(.formatDescriptions).first else { return (nil, nil) }
        func text(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(format, extensionKey: key) as? String }
        return (text(kCMFormatDescriptionExtension_TransferFunction), text(kCMFormatDescriptionExtension_ColorPrimaries))
    }

    var start: CMTime { video != nil ? videoRange.start : audioRange.start }
    var duration: Double { (video != nil ? videoRange : audioRange).duration.seconds }
}

actor SourceCache {
    static let shared = SourceCache()
    private var known: [String: SourceInfo] = [:]

    func info(_ url: URL) async throws -> SourceInfo {
        if let found = known[url.path] { return found }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var info = SourceInfo(asset: asset)
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let (range, size, transform, fps) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .nominalFrameRate)
            info.video = track; info.videoRange = range; info.size = size
            info.transform = transform; info.fps = Double(fps)
            let label = try await SourceInfo.label(track)
            info.needsConversion = (label.transfer ?? AVVideoTransferFunction_ITU_R_709_2) != AVVideoTransferFunction_ITU_R_709_2
                || (label.primaries ?? AVVideoColorPrimaries_ITU_R_709_2) != AVVideoColorPrimaries_ITU_R_709_2
        }
        if let track = try await asset.loadTracks(withMediaType: .audio).first {
            info.audio = track
            info.audioRange = try await track.load(.timeRange)
        }
        known[url.path] = info
        return info
    }
}

enum Importer {
    /// A moving GIF becomes a video, kept in `converted`, unless `asPicture` asks for its first frame.
    static func item(for url: URL, asPicture: Bool = false, converted: URL = AnimatedGIF.usualFolder) async throws -> MediaItem {
        if !asPicture, let moving = AnimatedGIF.source(url) {
            do {
                var item = try await item(for: try await AnimatedGIF.video(for: url, moving, in: converted))
                item.name = url.lastPathComponent        // the name people know
                item.fromGIF = true
                return item
            } catch { throw SimpleCutError("The moving GIF “\(url.lastPathComponent)” could not be turned into a video.\n\(error.localizedDescription)") }
        }
        let bookmark = try? url.bookmarkData()
        let name = url.lastPathComponent
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if type?.conforms(to: .image) == true {
            guard Renderer.shared.picture(url, maxPixels: 64) != nil else {
                throw SimpleCutError("“\(name)” is not a picture SimpleCut can read.")
            }
            return MediaItem(name: name, path: url.path, bookmark: bookmark, kind: .picture)
        }
        let info: SourceInfo
        do { info = try await SourceCache.shared.info(url) } catch {
            throw SimpleCutError("“\(name)” could not be opened. macOS may not support this format.")
        }
        guard info.video != nil || info.audio != nil, info.duration.isFinite, info.duration > 0 else {
            throw SimpleCutError("“\(name)” has no video or sound that macOS can read.")
        }
        return MediaItem(name: name, path: url.path, bookmark: bookmark, kind: info.video != nil ? .video : .audio,
                         duration: info.duration, fps: info.fps, hasAudio: info.audio != nil)
    }
}

// MARK: - Filler

/// A tiny black video that gives pictures and black clips something to play against.
enum Filler {
    static func url() async throws -> URL {
        try Storage.standard.prepare()
        let url = Storage.standard.folder.appendingPathComponent("Filler.mov")
        if FileManager.default.fileExists(atPath: url.path) {
            if let info = try? await SourceCache.shared.info(url), info.video != nil { return url }
            try FileManager.default.removeItem(at: url)
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent("Filler-\(UUID().uuidString).mov")
        try await writeVideo(to: temporary, size: CGSize(width: 128, height: 72), fps: 30, frames: 60) { _ in 0 }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        return url
    }

    /// Writes a plain grey video; `shade` gives the brightness of each frame.
    static func writeVideo(to url: URL, size: CGSize, fps: Int, frames: Int, transform: CGAffineTransform = .identity,
                           labelled: Bool = true,
                           shade: @escaping (Int) -> UInt8) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)]
        if labelled {       // as cameras do; without it each version of macOS guesses differently
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? SimpleCutError("Video could not be written.") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer else { throw SimpleCutError("There was not enough memory to write video.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(shade(frame)),
                   CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
            else { throw writer.error ?? SimpleCutError("Video could not be written.") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SimpleCutError("Video could not be written.") }
    }
}

// MARK: - Building something playable

struct Built: @unchecked Sendable {
    var composition: AVMutableComposition
    var videoComposition: AVMutableVideoComposition
    var audioMix: AVMutableAudioMix
    var layers: [UUID: Layer]
    var filler: CMPersistentTrackID
    var highQuality: Bool
    var converts: Bool
    var lanes: [(track: CMPersistentTrackID, clips: [UUID])]     // which clips each sound track plays
    var waves: [String: Waveform]
    var total: Int
}

enum Builder {
    static func build(_ project: Project, size: CGSize, highQuality: Bool) async throws -> Built {
        let fps = project.fps
        let total = project.total
        guard total > 0 else { throw SimpleCutError("The timeline is empty.") }
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)) }
        let everything = CMTimeRange(start: .zero, duration: time(total))
        let composition = AVMutableComposition()

        func newTrack(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw SimpleCutError("The timeline could not be prepared for playback.") }
            return track
        }

        let filler = try newTrack(.video)
        let fillerInfo = try await SourceCache.shared.info(try await Filler.url())
        try filler.insertTimeRange(fillerInfo.videoRange, of: fillerInfo.video!, at: .zero)
        filler.scaleTimeRange(CMTimeRange(start: .zero, duration: fillerInfo.videoRange.duration), toDuration: everything.duration)

        var layersByClip: [UUID: Layer] = [:]
        func addLayer(_ clip: Clip, _ source: Layer.Source) { layersByClip[clip.id] = layer(for: clip, source, in: project) }

        /// One media track can only play one clip at a time, so overlapping clips get a second one.
        final class Lane {
            let track: AVMutableCompositionTrack
            var clips: [Clip] = []
            init(_ track: AVMutableCompositionTrack) { self.track = track }
        }
        func lane(for clip: Clip, in lanes: inout [Lane], _ type: AVMediaType, silence: Int = 0) throws -> Lane {
            if let free = lanes.first(where: { lane in lane.clips.last.map { $0.end + silence <= clip.start } ?? true }) { return free }
            let lane = Lane(try newTrack(type))
            lanes.append(lane)
            return lane
        }

        // Listening to every sound is only needed when some music has to give way.
        var waves: [String: Waveform] = [:]
        let sounding = project.trackIDs.flatMap { project.clips(on: $0) }.filter(project.hasSound)
        if sounding.contains(where: \.lowers) {
            for clip in sounding where !clip.lowers {
                if let item = project.mediaItem(clip.mediaID), !item.isMissing, waves[item.path] == nil {
                    waves[item.path] = try await WaveformCache.shared.waveform(item.url)
                }
            }
        }
        var soundLanes: [(track: CMPersistentTrackID, clips: [UUID])] = []
        var converts = false

        func insert(_ clip: Clip, _ source: AVAssetTrack, _ range: CMTimeRange, origin: CMTime,
                    into track: AVMutableCompositionTrack) throws {
            let from = origin + CMTime(seconds: clip.sourceStart, preferredTimescale: 90_000)
            func stretched(_ time: CMTime, by factor: Double) -> CMTime {
                factor == 1 ? time : CMTime(seconds: time.seconds * factor, preferredTimescale: 90_000)
            }
            let wanted = CMTimeRange(start: from, duration: stretched(time(clip.length), by: clip.speed))
            let usable = wanted.intersection(range)
            guard usable.duration > .zero else { return }
            let place = time(clip.start) + stretched(usable.start - from, by: 1 / clip.speed)
            try track.insertTimeRange(usable, of: source, at: place)
            if clip.speed != 1 {
                let length = usable == wanted ? time(clip.length) : stretched(usable.duration, by: 1 / clip.speed)
                track.scaleTimeRange(CMTimeRange(start: place, duration: usable.duration), toDuration: length)
            }
        }

        for trackID in project.trackIDs {
            var videoLanes: [Lane] = [], audioLanes: [Lane] = []
            for clip in project.clips(on: trackID) {
                if let title = clip.title { addLayer(clip, .title(title)); continue }
                guard let item = project.mediaItem(clip.mediaID), !item.isMissing else { continue }
                if clip.kind == .picture { addLayer(clip, .picture(item.url)); continue }
                guard clip.kind == .video || clip.kind == .audio else { continue }
                let info = try await SourceCache.shared.info(item.url)
                if clip.kind == .video, let video = info.video {
                    let lane = try lane(for: clip, in: &videoLanes, .video)
                    try insert(clip, video, info.videoRange, origin: info.start, into: lane.track)
                    converts = converts || info.needsConversion
                    lane.clips.append(clip)
                    addLayer(clip, .track(lane.track.trackID, transform: info.transform, size: info.size))
                }
                if let audio = info.audio, clip.kind == .audio || !clip.audioDetached {
                    // A fade in needs a little silence before it on its track.
                    let lane = try lane(for: clip, in: &audioLanes, .audio, silence: heard(clip, in: project).soundFadeIn > 0 ? max(1, fps / 5) : 0)
                    try insert(clip, audio, info.audioRange, origin: info.start, into: lane.track)
                    lane.clips.append(clip)
                }
            }
            for lane in audioLanes {
                // An audio track that ended up empty makes exports fail.
                if lane.track.segments.isEmpty { composition.removeTrack(lane.track) } else {
                    soundLanes.append((lane.track.trackID, lane.clips.map(\.id)))
                }
            }
        }

        let video = instructions(for: project, layers: layersByClip, filler: filler.trackID, size: size, highQuality: highQuality, converts: converts)
        let mix = soundMix(for: project, composition: composition, lanes: soundLanes, waves: waves)
        return Built(composition: composition, videoComposition: video, audioMix: mix, layers: layersByClip, filler: filler.trackID,
                     highQuality: highQuality, converts: converts, lanes: soundLanes, waves: waves, total: total)
    }

    /// A clip with the fades it really gets: sound crossfades wherever the pictures do.
    private static func heard(_ clip: Clip, in project: Project) -> Clip {
        let shared = project.shared(clip.id)
        var heard = clip
        heard.soundFadeIn = max(clip.soundFadeIn, shared.before)
        heard.soundFadeOut = max(clip.soundFadeOut, shared.after)
        return heard
    }

    /// Every volume, fade and lowering. Without a mix, an export keeps each sound track separate and most players play only the first.
    private static func soundMix(for project: Project, composition: AVMutableComposition,
                                 lanes: [(track: CMPersistentTrackID, clips: [UUID])], waves: [String: Waveform]) -> AVMutableAudioMix {
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(project.fps)) }
        let ducking = waves.isEmpty ? nil : Ducking(project, waves: waves)
        let mix = AVMutableAudioMix()
        mix.inputParameters = lanes.compactMap { lane -> AVMutableAudioMixInputParameters? in
            guard let track = composition.track(withTrackID: lane.track) else { return nil }
            let levels = AVMutableAudioMixInputParameters(track: track)
            var previousEnd = 0
            for clip in lane.clips.compactMap({ project.clip($0) }).map({ heard($0, in: project) }) {
                // The volume takes a moment to drop, so bring it down in the silence before a fade in; otherwise it clicks.
                if clip.soundFadeIn > 0, clip.start > previousEnd { levels.setVolume(0, at: time(previousEnd)) }
                previousEnd = clip.end
                let points = Envelope(clip, ducking: ducking, fps: project.fps).points
                for (from, to) in zip(points, points.dropFirst()) {
                    if from.gain == to.gain { levels.setVolume(Float(from.gain), at: time(from.frame)) } else {
                        levels.setVolumeRamp(fromStartVolume: Float(from.gain), toEndVolume: Float(to.gain),
                                             timeRange: CMTimeRange(start: time(from.frame), end: time(to.frame)))
                    }
                }
            }
            return levels
        }
        return mix
    }

    static func layer(for clip: Clip, _ source: Layer.Source, in project: Project) -> Layer {
        var layer = Layer(source: source, clip: clip)
        layer.fps = project.fps
        if let slide = clip.slideIn { layer.enter = .init(kind: .slide(slide.edge), frames: min(slide.frames, clip.length)) }
        if let slide = clip.slideOut { layer.exit = .init(kind: .slide(slide.edge), frames: min(slide.frames, clip.length)) }
        // Transitions with the neighbouring clips replace the clip's own slides.
        let shared = project.shared(clip.id)
        if shared.before > 0, let kind = clip.transition?.kind {
            layer.enter = .init(kind: kind.arrival, frames: shared.before)
        }
        if shared.after > 0, let i = project.main.firstIndex(where: { $0.id == clip.id }),
           let kind = project.main[i + 1].transition?.kind {
            layer.exit = .init(kind: kind.departure, frames: shared.after)
        }
        return layer
    }

    /// New drawing instructions and volumes, for changes that affect nothing else. Takes no time, unlike building everything again.
    static func redraw(_ built: Built, for project: Project) -> Built {
        var result = built
        for clip in project.clips(on: .main) + project.extra + project.titles {
            guard let old = built.layers[clip.id] else { continue }
            result.layers[clip.id] = layer(for: clip, clip.title.map { .title($0) } ?? old.source, in: project)
        }
        result.videoComposition = instructions(for: project, layers: result.layers, filler: built.filler,
                                               size: built.videoComposition.renderSize, highQuality: built.highQuality, converts: built.converts)
        result.audioMix = soundMix(for: project, composition: built.composition, lanes: built.lanes, waves: built.waves)
        return result
    }

    private static func instructions(for project: Project, layers: [UUID: Layer], filler: CMPersistentTrackID, size: CGSize,
                                     highQuality: Bool, converts: Bool) -> AVMutableVideoComposition {
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(project.fps)) }
        // One drawing instruction for every stretch in which the same clips are visible.
        let visible = project.clips(on: .main) + project.clips(on: .extra) + project.titles     // bottom first
        let edges = Set([0, project.total] + visible.flatMap { [$0.start, $0.end] }).sorted()
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = converts ? Compositor.self : OriginalCompositor.self
        video.renderSize = size
        video.frameDuration = time(1)
        video.instructions = zip(edges, edges.dropFirst()).map { from, to in
            Instruction(timeRange: CMTimeRange(start: time(from), end: time(to)),
                        layers: visible.filter { $0.start <= from && $0.end >= to }.compactMap { layers[$0.id] },
                        fps: project.fps, filler: filler, highQuality: highQuality)
        }
        // HDR and the like need macOS to convert them. Asking when it is not needed makes macOS 15 guess at files without a colour label,
        // which turns their dark greys almost black. The compositor labels its own frames either way.
        if converts {
            video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }
        return video
    }

    static func still(_ built: Built, frame: Int) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let step = built.videoComposition.frameDuration
        let shown = min(max(0, frame), built.total - 1)
        return try? await generator.image(at: CMTime(value: CMTimeValue(shown * 2 + 1), timescale: step.timescale * 2)).image
    }
}

// MARK: - Export

enum ExportQuality: String, CaseIterable, Identifiable {
    case hd, uhd
    var id: String { rawValue }
    var label: String { self == .hd ? "1080p" : "4K" }
    func size(_ shape: FrameShape) -> CGSize { shape.size(self == .hd ? 1080 : 2160) }
}

enum ExportKind: String, CaseIterable, Identifiable {
    case video, sound, frame
    var id: String { rawValue }
    var label: String {
        switch self {
        case .video: return "Video"
        case .sound: return "Sound only"
        case .frame: return "One picture"
        }
    }
}

final class Exporter: @unchecked Sendable {
    private let lock = NSLock()
    private var session: AVAssetExportSession?
    private var fast: FastExport?
    private var cancelled = false

    func cancel() {
        let running = lock.withLock { cancelled = true; return (session, fast) }
        running.0?.cancelExport()
        running.1?.cancel()
    }

    /// Saves one frame as a PNG picture.
    static func exportFrame(_ project: Project, frame: Int, quality: ExportQuality, to url: URL) async throws {
        let built = try await Builder.build(project, size: quality.size(project.shape), highQuality: true)
        guard let image = await Builder.still(built, frame: frame),
              let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The picture could not be made.")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The picture could not be saved.") }
    }

    /// Writes to a temporary file first, so a failed export never damages an existing video.
    func export(_ project: Project, quality: ExportQuality, codec: ExportCodec = .h264, soundOnly: Bool = false, part: CMTimeRange? = nil,
                allowsFast: Bool = true, to url: URL,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        let missing = project.media.filter(\.isMissing).map(\.name)
        guard missing.isEmpty else {
            throw SimpleCutError("These files are missing, so the export was not started:\n" + missing.joined(separator: "\n"))
        }
        let built = try await Builder.build(project, size: quality.size(project.shape), highQuality: true)
        if soundOnly {
            guard !built.composition.tracks(withMediaType: .audio).isEmpty else { throw SimpleCutError("There is no sound on the timeline.") }
            built.composition.tracks(withMediaType: .video).forEach(built.composition.removeTrack)
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".SimpleCut-\(UUID().uuidString).\(soundOnly ? "m4a" : "mp4")")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Exporting a video")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        if !soundOnly, allowsFast, FastExport.suits(codec) {
            do {
                let job = try FastExport(built, fps: project.fps, quality: quality, part: part, to: temporary)
                guard lock.withLock({ if !cancelled { fast = job }; return !cancelled }) else { throw CancellationError() }
                try await job.run(progress: progress)
                return try Exporter.move(temporary, to: url)
            } catch {
                if error is CancellationError || lock.withLock({ cancelled }) { throw CancellationError() }
                // Carry on with the ready-made exporter below.
                try? FileManager.default.removeItem(at: temporary)
                lock.withLock { fast = nil }
            }
        }
        guard let session = AVAssetExportSession(asset: built.composition, presetName: soundOnly ? AVAssetExportPresetAppleM4A : codec.preset(quality)) else {
            throw SimpleCutError("This Mac cannot export in \(soundOnly ? "this sound format" : "\(quality.label) \(codec.label)").")
        }
        if !soundOnly { session.videoComposition = built.videoComposition }
        session.audioTimePitchAlgorithm = .spectral      // natural voices at other speeds
        session.audioMix = built.audioMix
        session.outputURL = temporary
        session.outputFileType = soundOnly ? .m4a : .mp4
        session.shouldOptimizeForNetworkUse = true
        if let part { session.timeRange = part }
        guard lock.withLock({ if !cancelled { self.session = session }; return !cancelled }) else { throw CancellationError() }

        let watcher = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { done.resume() }
        }
        watcher.cancel()
        if lock.withLock({ cancelled }) { throw CancellationError() }
        guard session.status == .completed else {
            throw session.error ?? SimpleCutError("The export did not finish.")
        }
        try Exporter.move(temporary, to: url)
    }

    private static func move(_ temporary: URL, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Extras.swift" <<'SIMPLECUT_END'
import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

extension Project {
    // MARK: Freeze frame

    /// Holds a picture of one frame at that frame, moving everything after it along. Returns the new clip.
    mutating func freeze(_ id: UUID, at frame: Int, with item: MediaItem, frames: Int) -> UUID? {
        guard let track = track(of: id), let clip = clip(id), frame >= clip.start, frame < clip.end, !isInTransition(clip, at: frame) else { return nil }
        remember(item)
        var still = newClip(for: item)
        still.name = "Freeze: " + clip.name
        still.length = max(1, frames)
        // It should look exactly like the clip it comes from.
        still.crop = clip.crop; still.turns = clip.turns; still.fills = clip.fills; still.blursBehind = clip.blursBehind
        still.adjustment = clip.adjustment; still.greenScreen = clip.greenScreen
        still.layout = clip.layout; still.corner = clip.corner; still.pipSize = clip.pipSize; still.pipPlace = clip.pipPlace
        still.follows = clip.follows
        if track == .main {
            guard var index = main.firstIndex(where: { $0.id == id }) else { return nil }
            if frame > clip.start {
                let before = self
                cut(id, at: frame)
                tidy()
                follow(from: before)
                index += 1
            }
            let before = self
            insertMain(still, at: index)
            tidy()
            follow(from: before)
        } else {
            if frame > clip.start { cut(id, at: frame) }
            shift(Set(clips(on: track).filter { $0.start >= frame }.map(\.id)), by: still.length)
            insertFree(still, near: frame, on: track)
        }
        return still.id
    }

    // MARK: Markers

    /// Adds a marker, or takes away the one that is there.
    mutating func toggleMarker(at frame: Int) {
        if let i = markers.firstIndex(of: frame) { markers.remove(at: i) } else { markers = (markers + [frame]).sorted() }
    }

    var withoutMarkers: Project { var result = self; result.markers = []; return result }
}

/// How loud a clip sounds, for making clips similar.
enum Loudness {
    static let target = 0.5

    /// The level that the loud parts of a clip reach, leaving out silence. Nil if there is nothing to hear.
    static func level(of clip: Clip, in wave: Waveform, fps: Int) -> Double? {
        let seconds = Double(clip.length) / Double(fps) * clip.speed
        var levels: [Double] = []
        for i in 0..<max(1, Int(seconds * Waveform.rate)) {
            let time = clip.sourceStart + Double(i) / Waveform.rate
            let shape = clip.volumePoints.isEmpty || clip.volume == 0 ? 1 : clip.loudness(at: time) / clip.volume
            let level = wave.peak(from: time, to: time + 1 / Waveform.rate) * shape
            if level > 0.02 { levels.append(level) }
        }
        guard levels.count > 10 else { return nil }
        return levels.sorted()[levels.count * 9 / 10]
    }

    static func volume(for level: Double) -> Double { Clip.settled(min(Clip.loudest, max(0.2, target / level))) }
}

enum FreezeFrame {
    /// One frame of a clip's video at full size, with exactly the colours the preview shows, saved as a picture.
    static func make(_ clip: Clip, at frame: Int, in project: Project, folder: URL) async throws -> URL {
        guard let item = project.mediaItem(clip.mediaID), !item.isMissing else { throw SimpleCutError("The video file is missing.") }
        let info = try await SourceCache.shared.info(item.url)
        let shape = CGRect(origin: .zero, size: info.size).applying(info.transform).size
        var small = Project()
        small.fps = project.fps
        small.remember(item)
        var plain = Clip(kind: .video, mediaID: item.id, name: clip.name, length: 1,
                         sourceStart: min(clip.moment(atFrame: Double(frame), fps: project.fps), max(0, item.duration - 1.5 / Double(project.fps))))
        plain.audioDetached = true
        small.insertMain(plain, at: 0)
        let size = CGSize(width: max(2, (abs(shape.width) / 2).rounded() * 2), height: max(2, (abs(shape.height) / 2).rounded() * 2))
        let built = try await Builder.build(small, size: size, highQuality: true)
        // The values are kept as they are and only named sRGB, as every picture is, so nothing shifts between video and still.
        guard let image = await Builder.still(built, frame: 0)?.copy(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
            throw SimpleCutError("The frame could not be read from “\(clip.name)”.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = item.url.deletingPathExtension().lastPathComponent
        var url = folder.appendingPathComponent("\(base) freeze.png"), number = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(base) freeze \(number).png"); number += 1 }
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The picture could not be saved.")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The picture could not be saved.") }
        return url
    }
}

extension AppModel {
    /// The video under the playhead that a freeze frame would come from.
    private var freezable: Clip? {
        let now = transport.playhead
        func covers(_ clip: Clip) -> Bool { clip.kind == .video && clip.start <= now && clip.end > now }
        return selected.compactMap { project.clip($0) }.first(where: covers) ?? project.clips(on: .main).last(where: covers)
    }

    func freezeFrame() {
        guard let clip = freezable else { errorMessage = "Put the playhead on a video first, at the moment you want to hold."; return }
        let frame = transport.playhead
        guard !project.isInTransition(clip, at: frame) else {
            errorMessage = "The playhead is inside a transition. Move it a little, then try again."
            return
        }
        pause()
        let project = project
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("SimpleCut Freeze Frames")
        Task {
            do {
                let url = try await FreezeFrame.make(clip, at: frame, in: project, folder: folder)
                guard let item = await importFiles([url]).first else { return }
                var added: UUID?
                edit { added = $0.freeze(clip.id, at: frame, with: item, frames: 2 * $0.fps) }
                if let added { select([added]) }
            } catch { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Even volume

    /// The selected clips, or every video with sound when nothing is selected. Music is only changed when it is selected.
    private var evenable: [Clip] {
        let chosen = selected.compactMap { project.clip($0) }.filter(project.hasSound)
        return chosen.isEmpty ? (project.clips(on: .main) + project.extra).filter(project.hasSound) : chosen
    }

    func evenOutVolume() {
        let clips = evenable, fps = project.fps, media = project.media
        guard !clips.isEmpty else { errorMessage = "There are no clips with sound to even out."; return }
        isListening = true
        Task {
            defer { isListening = false }
            var volumes: [UUID: Double] = [:]
            for clip in clips {
                guard let item = media.first(where: { $0.id == clip.mediaID }), !item.isMissing,
                      let wave = try? await WaveformCache.shared.waveform(item.url),
                      let level = Loudness.level(of: clip, in: wave, fps: fps) else { continue }
                volumes[clip.id] = Loudness.volume(for: level)
            }
            guard !volumes.isEmpty else { errorMessage = "Those clips are silent, so there was nothing to even out."; return }
            edit { project in for (id, volume) in volumes { project.update(id) { $0.volume = volume } } }
        }
    }

    // MARK: Markers

    func toggleMarker() {
        let frame = transport.playhead
        edit { $0.toggleMarker(at: frame) }
    }

    // MARK: Blurred background

    private var blurrable: [Clip] { selected.compactMap { project.clip($0) }.filter { ($0.kind == .video || $0.kind == .picture) && $0.layout == .full } }
    var canBlur: Bool { !blurrable.isEmpty }
    var isBlurring: Bool { canBlur && blurrable.allSatisfy(\.blursBehind) }

    func toggleBlur() {
        let ids = blurrable.map(\.id), on = !isBlurring
        // Filling the frame leaves no bars, so the two cannot be used together.
        edit { project in ids.forEach { project.update($0) { $0.blursBehind = on; if on { $0.fills = false } } } }
    }

    // MARK: Export estimate

    /// Exports two short pieces to see how big, and how slow, the whole would be.
    func updateEstimate() {
        estimateTask?.cancel()
        estimate = nil
        guard showsExport, exportProgress == nil, exportKind != .frame, !project.isEmpty else { return }
        let project = project, quality = exportQuality, codec = codec, soundOnly = exportKind == .sound
        estimateTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let found = try? await Exporter.estimate(project, quality: quality, codec: codec, soundOnly: soundOnly)
            if !Task.isCancelled { estimate = found ?? ExportEstimate(bytes: 0, seconds: 0) }
        }
    }
}

struct ExportEstimate: Equatable {
    /// From exporting short pieces; 0 when it could not be worked out. macOS packs short pieces tightly, so a whole film is often larger.
    var bytes: Int64
    var seconds: Double
    /// What macOS expects at the most for this format and size, or 0.
    var most: Int64 = 0

    var text: String {
        guard bytes > 0 else { return "The size could not be estimated." }
        /// Two figures are plenty for an estimate: 21 MB, not 20.7 MB.
        func rough(_ bytes: Int64) -> String {
            let step = pow(10, floor(log10(Double(max(bytes, 1)))) - 1)
            return Collector.sizeText(Int64((Double(bytes) / step).rounded() * step))
        }
        let time = seconds < 60 ? "less than a minute" : "about \(Int((seconds / 60).rounded(.up))) minutes"
        let size = Double(most) > Double(bytes) * 1.3 ? "\(rough(bytes)) to \(rough(most))" : rough(bytes)
        return "About \(size). Takes \(time)."
    }
}

extension Exporter {
    static func estimate(_ project: Project, quality: ExportQuality, codec: ExportCodec = .h264, soundOnly: Bool) async throws -> ExportEstimate {
        // Without hardware for it HEVC is so slow that a full sample could take minutes, so a glimpse has to do.
        let isSlow = !soundOnly && codec == .hevc && !HEVCCheck.hasHardware
        let length = Double(project.total) / Double(project.fps), piece = min(isSlow ? 0.4 : 2, length)
        // Two different moments, because a still title and a busy scene need very different amounts.
        let starts = length <= 4 ? [0] : isSlow && quality == .uhd ? [length * 0.5] : [length * 0.25 - piece / 2, length * 0.7 - piece / 2].map { max(0, $0) }
        var bytes = 0.0, time = 0.0
        for start in starts {
            try Task.checkCancellation()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCut-estimate-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: url) }
            let job = Exporter(), begun = Date()
            try await withTaskCancellationHandler {
                try await job.export(project, quality: quality, codec: codec, soundOnly: soundOnly,
                                     part: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: piece, preferredTimescale: 600)),
                                     to: url) { _ in }
            } onCancel: { job.cancel() }
            time += Date().timeIntervalSince(begun)
            bytes += Double((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let share = length / (piece * Double(starts.count))
        let most = soundOnly ? 0 : await most(project, quality, codec), found = Int64(bytes * share)
        return ExportEstimate(bytes: most > 0 ? min(found, most) : found, seconds: time * share, most: most)
    }

    private static func most(_ project: Project, _ quality: ExportQuality, _ codec: ExportCodec) async -> Int64 {
        guard let built = try? await Builder.build(project, size: quality.size(project.shape), highQuality: true),
              let session = AVAssetExportSession(asset: built.composition, presetName: codec.preset(quality)) else { return 0 }
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.outputFileType = .mp4
        return (try? await session.estimatedOutputFileLengthInBytes) ?? 0
    }
}
SIMPLECUT_END
cat > "$WORK/src/FastExport.swift" <<'SIMPLECUT_END'
import AVFoundation
import VideoToolbox

/// HEVC with the encoder told to put speed first, which Apple's ready-made exporter cannot do.
/// Measured on an M5 Pro in 4K: about 1.7 times as fast, with no difference anyone could see.
/// Only for Apple silicon; if anything goes wrong, `Exporter` uses the ready-made exporter instead.
final class FastExport: @unchecked Sendable {
    /// Set by the self-test, to see the ready-made exporter take over.
    nonisolated(unsafe) static var breaks = false

    static func suits(_ codec: ExportCodec) -> Bool { codec == .hevc && Chip.isNative && HEVCCheck.hasHardware }

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let range: CMTimeRange
    private var pumps: [(input: AVAssetWriterInput, output: AVAssetReaderOutput, isPicture: Bool, queue: DispatchQueue)] = []
    private let lock = NSLock()
    private var stopped = false, failed = false
    private var endings: [Once] = []

    init(_ built: Built, fps: Int, quality: ExportQuality, part: CMTimeRange?, to url: URL) throws {
        let whole = CMTimeRange(start: .zero, duration: CMTime(value: CMTimeValue(built.total), timescale: CMTimeScale(fps)))
        range = part.map { $0.intersection(whole) } ?? whole
        reader = try AVAssetReader(asset: built.composition)
        reader.timeRange = range
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        // The frames arrive just as the compositor made them, so nothing is copied or converted on the way.
        let picture = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int]()])
        picture.videoComposition = built.videoComposition
        picture.alwaysCopiesSampleData = false
        let size = built.videoComposition.renderSize
        // The same amount of data as the ready-made exporter uses.
        let perPixel = quality == .uhd ? 0.0603 : 0.137
        let rate = Double(size.width * size.height) * Double(fps) * perPixel
        try add(picture, AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(rate), AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalDurationKey: 1.12,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: true]]), isPicture: true)

        let tracks = built.composition.tracks(withMediaType: .audio)
        if !tracks.isEmpty {
            let sound = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
            sound.audioMix = built.audioMix
            sound.audioTimePitchAlgorithm = .spectral
            sound.alwaysCopiesSampleData = false
            try add(sound, AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000]), isPicture: false)
        }
    }

    private func add(_ output: AVAssetReaderOutput, _ input: AVAssetWriterInput, isPicture: Bool) throws {
        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(output), writer.canAdd(input) else { throw SimpleCutError("The fast export could not be set up.") }
        reader.add(output)
        writer.add(input)
        pumps.append((input, output, isPicture, DispatchQueue(label: isPicture ? "SimpleCut.export.picture" : "SimpleCut.export.sound", qos: .userInitiated)))
    }

    func cancel() {
        lock.withLock { stopped = true }
        fail()
    }
    private var isStopped: Bool { lock.withLock { stopped } }

    func run(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard writer.startWriting() else { throw writer.error ?? SimpleCutError("The fast export did not start.") }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw reader.error ?? SimpleCutError("The fast export did not start.")
        }
        writer.startSession(atSourceTime: range.start)
        await withTaskGroup(of: Void.self) { group in
            for index in pumps.indices { group.addTask { await self.pump(index, progress) } }
        }
        if isStopped || lock.withLock({ failed }) || reader.status != .completed || writer.status != .writing {
            let problem = reader.error ?? writer.error
            // Each side may still be moving one sample. Closing the reader or the file under it crashes, so wait for both first.
            pumps.forEach { $0.queue.sync {} }
            reader.cancelReading()
            writer.cancelWriting()
            throw isStopped ? CancellationError() : problem ?? SimpleCutError("The fast export did not finish.")
        }
        writer.endSession(atSourceTime: range.end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? SimpleCutError("The fast export did not finish.") }
    }

    /// Moves samples from the reader to the writer whenever the encoder has room.
    private func pump(_ index: Int, _ progress: @escaping @Sendable (Double) -> Void) async {
        let isPicture = pumps[index].isPicture
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            // Ends this side once, whichever side notices first that it is over.
            let finish = Once { done.resume() }
            let isOver = lock.withLock { endings.append(finish); return failed }
            if isOver { return finish.run() }
            nonisolated(unsafe) var reported = 0.0
            pumps[index].input.requestMediaDataWhenReady(on: pumps[index].queue) { [self] in
                let input = pumps[index].input, output = pumps[index].output
                while !finish.isDone && input.isReadyForMoreMediaData {
                    let more: Bool = autoreleasepool {
                        guard !isStopped, let sample = output.copyNextSampleBuffer() else { return false }
                        guard !FastExport.breaks, input.append(sample) else { fail(); return false }
                        let share = (CMSampleBufferGetPresentationTimeStamp(sample) - range.start).seconds / max(0.001, range.duration.seconds)
                        if isPicture, share - reported > 0.005 { reported = share; progress(min(1, share)) }
                        return true
                    }
                    if !more {
                        input.markAsFinished()
                        if isStopped || lock.withLock({ failed }) || reader.status == .failed || writer.status == .failed { fail() }
                        finish.run()
                    }
                }
            }
        }
    }

    /// Nothing more will come, so neither side may go on waiting for the other.
    private func fail() {
        let all = lock.withLock { failed = true; return endings }
        all.forEach { $0.run() }
    }
}

/// Does something the first time it is asked to, and never again.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (() -> Void)?
    init(_ work: @escaping () -> Void) { self.work = work }
    var isDone: Bool { lock.withLock { work == nil } }
    func run() { lock.withLock { let next = work; work = nil; return next }?() }
}
SIMPLECUT_END
cat > "$WORK/src/FilePreview.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Library.swift" <<'SIMPLECUT_END'
import SwiftUI
import UniformTypeIdentifiers

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, video, audio, picture
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "All"
        case .video: return "Video"
        case .audio: return "Audio"
        case .picture: return "Images"
        }
    }
    func shows(_ item: MediaItem) -> Bool { self == .all || item.kind.rawValue == rawValue }
}

enum LibraryLayout: String { case icons, list }

enum LibrarySelection {
    /// What a click selects: the file alone, with ⌘ one more or one less, with ⇧ everything from the last click to here.
    static func after(clicking id: UUID, in shown: [UUID], selected: Set<UUID>, anchor: UUID?, command: Bool, shift: Bool) -> Set<UUID> {
        if shift, let anchor, let from = shown.firstIndex(of: anchor), let to = shown.firstIndex(of: id) {
            let range = Set(shown[min(from, to)...max(from, to)])
            return command ? selected.union(range) : range
        }
        if command { return selected.symmetricDifference([id]) }
        return [id]
    }
}

extension AppModel {
    var shownLibrary: [MediaItem] { library.filter(libraryFilter.shows) }

    func clickLibrary(_ item: MediaItem) {
        let keys = NSEvent.modifierFlags
        librarySelection = LibrarySelection.after(clicking: item.id, in: shownLibrary.map(\.id), selected: librarySelection, anchor: libraryAnchor,
                                                  command: keys.contains(.command), shift: keys.contains(.shift))
        if !keys.contains(.shift) || libraryAnchor == nil { libraryAnchor = item.id }
        infoItem = librarySelection.contains(item.id) ? item : library.last { librarySelection.contains($0.id) }
        NSApp.keyWindow?.makeFirstResponder(nil)      // or the keys would go to a box that was being typed in
        watch(infoItem)
    }

    /// Files out of sight are not left selected, or Add to Timeline would add them by surprise.
    func filterLibrary(_ filter: LibraryFilter) {
        libraryFilter = filter
        librarySelection.formIntersection(shownLibrary.map(\.id))
        if let shown = preview.item, !filter.shows(shown) { backToTimeline() }
    }

    /// The file behind the clip selected on the timeline.
    var usedItem: MediaItem? { selectedClip.flatMap { project.mediaItem($0.mediaID) } }
}

extension Project {
    /// How often a file is used on the timeline. The library and the project may each have their own entry for it.
    func uses(of item: MediaItem) -> Int {
        let ids = Set(media.filter { $0.id == item.id || $0.path == item.path }.map(\.id))
        return trackIDs.flatMap { clips(on: $0) }.filter { $0.mediaID.map(ids.contains) ?? false }.count
    }
}

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preview: FilePreview

    var body: some View {
        let shown = model.shownLibrary
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Library").font(.headline)
                if model.isImporting { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                Picker("View", selection: $model.libraryLayout) {
                    Image(systemName: "square.grid.2x2").accessibilityLabel("Icons").tag(LibraryLayout.icons)
                    Image(systemName: "list.bullet").accessibilityLabel("List").tag(LibraryLayout.list)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().help("Show files as icons or as a list")
                Button("Import…") { model.chooseFiles() }
            }
            .padding(.horizontal, 8).padding(.top, 8)
            Picker("Show", selection: Binding(get: { model.libraryFilter }, set: { model.filterLibrary($0) })) {
                ForEach(LibraryFilter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(8)
            ZStack {
                ScrollView {
                    Group {
                        if model.libraryLayout == .icons {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)], spacing: 6) {
                                ForEach(shown) { cell($0) }
                            }
                        } else {
                            LazyVStack(spacing: 2) { ForEach(shown) { cell($0) } }
                        }
                    }
                    .padding(6)
                }
                .background(Color.black.opacity(0.001).onTapGesture { model.librarySelection = []; model.backToTimeline() })
                if shown.isEmpty {
                    Text(model.library.isEmpty ? "Drag video, music and pictures here,\nor click Import." : "No \(model.libraryFilter.label.lowercased()) in the library.")
                        .multilineTextAlignment(.center).foregroundColor(.secondary).allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: nil, perform: dropped)
            Button(model.librarySelection.count > 1 ? "Add \(model.librarySelection.count) to Timeline" : "Add to Timeline") {
                model.addPicked(atPlayhead: false)
            }
            .help("Adds the selected files, or the parts you marked, to the end of the timeline (E)")
            .disabled(model.librarySelection.isEmpty)
            .padding(8)
        }
    }

    // A List would not do: on macOS its rows cannot be both clicked and dragged.
    private func cell(_ item: MediaItem) -> some View {
        let used = model.usedItem
        return LibraryCell(item: item, layout: model.libraryLayout, isMissing: item.isMissing, isSelected: model.librarySelection.contains(item.id), isActive: preview.item != nil,
                           isUsed: used.map { $0.id == item.id || $0.path == item.path } ?? false)
            .contentShape(Rectangle())
            .onTapGesture { model.clickLibrary(item) }
            .onDrag { dragged(item) }
            .contextMenu {
                Button("Add to Timeline") { model.addToTimeline(chosen(item)) }
                Button("Show Info") { model.showInfo(item) }
                if item.isMissing { Button("Find File…") { model.locate(item) } }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                Divider()
                Button("Remove from Library") { model.removeFromLibrary(Set(chosen(item).map(\.id))) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.librarySelection.contains(item.id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.clickLibrary(item) }
    }

    /// The whole selection if the item belongs to it, otherwise just the item.
    private func chosen(_ item: MediaItem) -> [MediaItem] {
        model.librarySelection.contains(item.id) ? model.library.filter { model.librarySelection.contains($0.id) } : [item]
    }

    private func dragged(_ item: MediaItem) -> NSItemProvider {
        let ids = chosen(item).map(\.id.uuidString).joined(separator: ",")
        return NSItemProvider(object: (TimelineNSView.dragPrefix + ids) as NSString)
    }

    private func dropped(_ providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { done in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            await model.importFiles(urls)
        }
        return true
    }
}

struct LibraryCell: View {
    let item: MediaItem
    let layout: LibraryLayout
    let isMissing: Bool
    let isSelected: Bool
    let isActive: Bool            // the keys belong to the library now
    let isUsed: Bool              // by the clip selected on the timeline
    @ObservedObject private var facts = MediaFacts.shared

    var body: some View {
        Group {
            if layout == .icons {
                VStack(spacing: 4) {
                    MediaPoster(item: item, isMissing: isMissing).aspectRatio(16 / 9, contentMode: .fit)
                        .overlay(alignment: .bottomTrailing) {
                            if item.kind != .picture, !isMissing {
                                Text(MediaDetails.length(item.duration)).font(.caption2).monospacedDigit().foregroundColor(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 1).background(Color.black.opacity(0.65)).cornerRadius(3).padding(3)
                            }
                        }
                    Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                }
            } else {
                HStack(spacing: 8) {
                    MediaPoster(item: item, isMissing: isMissing).frame(width: 56, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Text(isMissing ? "File missing" : MediaDetails.summary(item, facts.known[item.path])).font(.caption)
                            .foregroundColor(isSelected ? .white.opacity(0.85) : .secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .foregroundColor(isSelected ? .white : .primary)
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? (isActive ? Color.accentColor : Color(white: 0.38)) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isUsed && !isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .help(isUsed ? item.path + "\nUsed by the selected clip" : item.path)
        .task(id: item.path) { facts.want(item) }
    }
}

struct MediaPoster: View {
    let item: MediaItem
    let isMissing: Bool
    @ObservedObject private var thumbnails = ThumbnailStore.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
            if let poster = thumbnails.isOn && !isMissing ? thumbnails.posters[item.path] : nil {
                Color.black
                Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: isMissing ? "exclamationmark.triangle" : icon).foregroundColor(isMissing ? .red : .secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        // Tied to the file: the same view may be given another one, and is then not announced as new.
        .task(id: "\(thumbnails.isOn) \(item.path)") { thumbnails.requestPoster(item) }
    }
    private var icon: String {
        switch item.kind {
        case .video: return "film"
        case .audio: return "music.note"
        case .picture: return "photo"
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Main.swift" <<'SIMPLECUT_END'
import AppKit
import SwiftUI

@main
enum Program {
    // Not async: SwiftUI must start directly on the main thread or the main queue would stay blocked.
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--graphics-check") {
            print(Chip.description)
            exit(GraphicsCheck.runHere().rawValue)
        }
        if let i = arguments.firstIndex(of: "--hevc-check") {
            let quality = arguments[(i + 1)...].first.flatMap(ExportQuality.init) ?? .hd
            Task.detached { exit(await HEVCCheck.runHere(quality).rawValue) }
            dispatchMain()
        }
        if arguments.contains("--colour-check") {
            Task.detached { exit(await ColourCheck.run() ? 0 : 1) }
            dispatchMain()
        }
        if let i = arguments.firstIndex(of: "--self-test") {
            let parts = Set(arguments[(i + 1)...])
            Task.detached { exit(await SelfTest.run(parts) ? 0 : 1) }
            dispatchMain()
        }
        SimpleCutApp.main()
    }
}

struct SimpleCutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject fileprivate var model = AppModel.shared
    @ObservedObject private var thumbnails = ThumbnailStore.shared

    var body: some Scene {
        Window("SimpleCut", id: "main") {
            MainView(model: model).onAppear { model.start() }
        }
        .defaultSize(width: 1360, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { model.newProject() }.keyboardShortcut("n")
                Button("Open Project…") { model.openProject() }.keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(model.recents) { recent in
                        Button(recent.name) { model.openRecent(recent) }.disabled(recent.isMissing)
                    }
                    Divider()
                    Button("Clear Menu") { model.clearRecents() }.disabled(model.recents.isEmpty)
                }
                Button("Show Start Screen") { model.pause(); model.showsStart = true }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model.showsStart)
                Divider()
                Button("Show Backups") { model.showBackups() }
                Divider()
                Button("Import…") { model.chooseFiles() }.keyboardShortcut("i")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save") { model.save() }.keyboardShortcut("s")
                Button("Save As…") { model.saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Save with All Files…") { model.saveWithFiles() }.disabled(!model.hasWork || model.showsStart)
                Divider()
                Button("Export…") { model.showsExport = true }.keyboardShortcut("e").disabled(model.project.isEmpty || model.showsStart)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { AppDelegate.undo(redo: false) }.keyboardShortcut("z")
                Button("Redo") { AppDelegate.undo(redo: true) }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandMenu("Timeline") {
                Button("Cut at Playhead") { model.cutAtPlayhead() }.keyboardShortcut("b")
                Button("Crop…") { model.startCrop() }.disabled(!model.canCrop)
                Button("Split Audio from Video") { model.splitAudio() }.disabled(!model.canSplitAudio)
                Button("Rotate") { model.turnSelection() }.disabled(!model.canFill)
                Button("Freeze Frame at Playhead") { model.freezeFrame() }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Even Out Volume") { model.evenOutVolume() }
                Button("Add or Remove Marker (M)") { model.toggleMarker() }
                Button("Remove All Markers") { model.edit { $0.markers = [] } }.disabled(model.project.markers.isEmpty)
                Button("Add Black Clip") { model.addBlank() }
                Button("Start or Stop Voice-over") { model.toggleRecording() }.keyboardShortcut("r")
                Divider()
                Toggle("Snapping", isOn: $model.snaps).keyboardShortcut("n", modifiers: [.command, .option])
                Toggle("Sound While Dragging the Playhead", isOn: $model.scrubsSound).keyboardShortcut("s", modifiers: [.command, .option])
                Toggle("Show Thumbnails", isOn: $thumbnails.isOn)
                Divider()
                Picker("Video Shape", selection: Binding(
                    get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                    ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Frames per Second", selection: Binding(
                    get: { model.project.fps },
                    set: { model.chooseFrameRate($0) })) {
                    ForEach(Project.frameRates, id: \.self) { Text("\($0)").tag($0) }
                }
                Divider()
                Button("Zoom In") { model.zoom(by: 1.6) }.keyboardShortcut("+")
                Button("Zoom Out") { model.zoom(by: 1 / 1.6) }.keyboardShortcut("-")
                Button("Taller Tracks") { model.scaleRows(by: 1.3) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Shorter Tracks") { model.scaleRows(by: 1 / 1.3) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("Show Whole Timeline") { model.fitAll() }.keyboardShortcut("0")
                Divider()
                Button("Clear Timeline…") { model.clearTimeline() }.disabled(model.project.isEmpty)
            }
            CommandMenu("Effects") {
                Button(model.showsEffects ? "Hide Tools" : "Show Tools") { model.showsEffects.toggle() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button("Add Dissolve") { model.addDissolve() }.keyboardShortcut("d").disabled(model.project.main.count < 2)
                Menu("Transitions") { effectButtons(Effect.transitions) }
                Menu("Titles") { effectButtons(Effect.titles) }
                Menu("Start and End") { effectButtons(Effect.inOut) }
                Menu("Picture Movement") { effectButtons(Effect.movements) }
                Menu("Sound") { effectButtons(Effect.sound) }
            }
            ShortcutsMenu(model: model)
            CommandMenu("Graphics") {
                Text(model.drawingMode)
                Divider()
                Button("Check Graphics Again") { model.checkGraphics(force: true) }
                Button("Draw with the Processor (Safe)") { model.useGraphics(false) }
            }
        }
    }
}

extension SimpleCutApp {
    private func effectButtons(_ effects: [Effect]) -> some View {
        ForEach(effects) { effect in
            Button(effect.label) { model.use(effect) }.disabled(!model.canUse(effect))
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { Self.handle(event) ? nil : event }
        }
    }

    /// Edit > Paste ends up here when neither the timeline nor a box for typing has the keyboard, as after coming back from Finder.
    @objc func paste(_ sender: Any?) {
        guard let window = NSApp.keyWindow, window === NSApp.mainWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { NSSound.beep(); return }
        AppModel.shared.paste()
    }

    /// While typing in a number box, undo belongs to the box. Titles are part of the project, so they use its undo.
    static func undo(redo: Bool) {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isFieldEditor, let manager = text.undoManager,
           redo ? manager.canRedo : manager.canUndo {
            redo ? manager.redo() : manager.undo()
            return
        }
        redo ? AppModel.shared.redo() : AppModel.shared.undo()
    }

    /// Returns true if the key was used. Typing in a text field and open dialogues are left alone.
    private static func handle(_ event: NSEvent) -> Bool {
        let model = AppModel.shared
        guard !model.showsStart, let window = event.window, window === NSApp.mainWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !(window.firstResponder is NSText),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        return press(event.keyCode, event.charactersIgnoringModifiers?.lowercased() ?? "", shift: event.modifierFlags.contains(.shift), isRepeat: event.isARepeat)
    }

    /// What a key does on its own. Letters go by what they type, so they work on every keyboard layout.
    static func press(_ code: UInt16, _ letter: String, shift: Bool = false, isRepeat: Bool = false) -> Bool {
        let model = AppModel.shared, step = shift ? 10 : 1
        if !shift, ["i", "o", "e", "w"].contains(letter) {
            // Start and end belong to the file in view; adding works as long as a file is selected.
            guard letter == "i" || letter == "o" ? model.isInLibrary : !model.pickedFiles.isEmpty else { return false }
            guard !isRepeat else { return true }
            switch letter {
            case "i": model.preview.markStart()
            case "o": model.preview.markEnd()
            default: model.addPicked(atPlayhead: letter == "w")
            }
            return true
        }
        switch code {
        case 49: if !isRepeat { model.viewerPlay() }
        case 53:
            guard model.isInLibrary else { return false }
            model.backToTimeline()
        case 123: model.viewerStep(by: -step)
        case 124: model.viewerStep(by: step)
        case 46: if !isRepeat { model.toggleMarker() }
        case 115: model.viewerStart()
        case 119: model.viewerEnd()
        case 51, 117:
            // Not while the library is in use, where a clip on the timeline would be deleted by surprise.
            guard !model.selected.isEmpty, !model.isInLibrary else { return false }
            model.deleteSelection()
        default: return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: { $0.pathExtension.lowercased() == "simplecut" }) { AppModel.shared.open(url) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppModel.shared.exportProgress != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "An export is still running."
        alert.informativeText = "If you quit now, the exported video will not be finished."
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.autosaveNow()
        ThumbnailStore.shared.quit()
    }
}
SIMPLECUT_END
cat > "$WORK/src/MediaInfo.swift" <<'SIMPLECUT_END'
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// What the Info tab shows about a file. Only read, never saved.
struct MediaDetails: Equatable, Sendable {
    var size = CGSize.zero        // the right way up
    var fps = 0.0
    var video: String?            // names of the formats
    var audio: String?
    var channels = 0
    var sampleRate = 0.0
    var isHDR = false
    var isTurned = false
    var bytes: Int64 = 0
    var type: String?
    var created: Date?
    var modified: Date?

    static func read(_ url: URL, kind: MediaKind) async -> MediaDetails? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .localizedTypeDescriptionKey, .creationDateKey, .contentModificationDateKey]) else { return nil }
        var found = MediaDetails()
        found.bytes = Int64(values.fileSize ?? 0)
        found.type = values.localizedTypeDescription
        found.created = values.creationDate
        found.modified = values.contentModificationDate
        if kind == .picture {
            // Reads the label of the file, not the picture itself.
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int else { return found }
            found.isTurned = (facts[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            found.size = found.isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            return found
        }
        guard let info = try? await SourceCache.shared.info(url) else { return found }
        if let track = info.video {
            let area = CGRect(origin: .zero, size: info.size).applying(info.transform)
            found.size = CGSize(width: area.width.rounded(), height: area.height.rounded())
            found.isTurned = abs(info.transform.b) > 0.5
            found.fps = info.fps
            if let format = try? await track.load(.formatDescriptions).first { found.video = name(CMFormatDescriptionGetMediaSubType(format)) }
            let transfer = try? await SourceInfo.label(track).transfer
            found.isHDR = transfer == AVVideoTransferFunction_SMPTE_ST_2084_PQ || transfer == AVVideoTransferFunction_ITU_R_2100_HLG
        }
        if let track = info.audio, let format = try? await track.load(.formatDescriptions).first {
            found.audio = name(CMFormatDescriptionGetMediaSubType(format))
            if let sound = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                found.channels = Int(sound.mChannelsPerFrame)
                found.sampleRate = sound.mSampleRate
            }
        }
        return found
    }

    // MARK: In words

    static func name(_ code: FourCharCode) -> String {
        let letters = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }
        let text = String(decoding: letters, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
        switch text {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe": return "HEVC"
        case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x", "aprn", "aprh": return "ProRes"
        case "mp4v": return "MPEG-4"
        case "jpeg", "mjpg": return "Motion JPEG"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "aac", "aach", "aacp": return "AAC"
        case ".mp3": return "MP3"
        case "lpcm", "sowt", "twos", "in24": return "Uncompressed"
        case "alac": return "Apple Lossless"
        case "ac-3", "ec-3": return "Dolby Digital"
        case "flac", "fLaC": return "FLAC"
        case "opus", "Opus": return "Opus"
        default: return letters.allSatisfy { $0 == 0 || (32..<127).contains($0) } && !text.isEmpty ? text : "Unknown"
        }
    }

    static func length(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded()))
        return whole >= 3600 ? String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60) : String(format: "%d:%02d", whole / 60, whole % 60)
    }
    static func pixels(_ size: CGSize) -> String { "\(Int(size.width)) × \(Int(size.height))" }
    /// 4K and the like, judged by the shorter side so that portrait videos count too.
    static func common(_ size: CGSize) -> String? {
        switch Int(min(size.width, size.height)) {
        case 2160: return "4K"
        case 1440: return "1440p"
        case 1080: return "1080p"
        case 720: return "720p"
        default: return nil
        }
    }
    static func rate(_ fps: Double) -> String {
        let text = abs(fps - fps.rounded()) < 0.005 ? String(Int(fps.rounded())) : String(format: "%.2f", fps)
        return text + " fps"
    }
    static func channels(_ count: Int) -> String { count == 1 ? "Mono" : count == 2 ? "Stereo" : "\(count) channels" }

    /// The most useful facts on one line, for the list. Says what is known until the file has been read.
    static func summary(_ item: MediaItem, _ details: MediaDetails?) -> String {
        var parts: [String] = item.kind == .picture ? [] : [length(item.duration)]
        if let details {
            if item.kind == .video {
                if details.size != .zero { parts.append(common(details.size) ?? pixels(details.size)) }
                if details.fps > 0 { parts.append(rate(details.fps)) }
                if details.audio == nil { parts.append("no sound") }
            }
            if item.kind == .audio, details.channels > 0 { parts.append(channels(details.channels)) }
            if item.kind == .audio, let format = details.audio { parts.append(format) }
            if item.kind == .picture, details.size != .zero { parts.append(pixels(details.size)) }
            if item.kind == .picture, details.bytes > 0 { parts.append(Collector.sizeText(details.bytes)) }
        }
        return parts.isEmpty ? "Picture" : parts.joined(separator: " · ")
    }
}

/// Reads files one at a time, when they come into view.
@MainActor
final class MediaFacts: ObservableObject {
    static let shared = MediaFacts()
    @Published private(set) var known: [String: MediaDetails] = [:]
    private var waiting: [MediaItem] = []
    private var worker: Task<Void, Never>?

    func want(_ item: MediaItem) {
        guard known[item.path] == nil, !waiting.contains(where: { $0.path == item.path }), !item.isMissing else { return }
        waiting.append(item)
        guard worker == nil else { return }
        worker = Task(priority: .utility) {
            while let next = waiting.first {
                let found = await MediaDetails.read(next.url, kind: next.kind)
                waiting.removeAll { $0.path == next.path }
                if let found { known[next.path] = found }
            }
            worker = nil
        }
    }
}

extension AppModel {
    func showInfo(_ item: MediaItem) {
        librarySelection = [item.id]
        libraryAnchor = item.id
        infoItem = item
        watch(item)
        panelTab = .info
        showsEffects = true
    }
}

/// Everything about the file clicked last, in the library or on the timeline.
struct InfoPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var facts = MediaFacts.shared

    var body: some View {
        if let item = model.infoItem {
            let isMissing = item.isMissing, details = facts.known[item.path]
            VStack(alignment: .leading, spacing: 14) {
                if item.kind != .audio { MediaPoster(item: item, isMissing: isMissing).frame(maxWidth: .infinity).frame(height: 150) }
                Text(item.name).font(.headline).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if isMissing {
                    Text("This file is missing. It may have been moved, renamed or deleted.").foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Find File…") { model.locate(item) }
                } else if let details { facts(item, details) } else { ProgressView().controlSize(.small) }
            }
            .task(id: item.path) { facts.want(item) }
        } else {
            Text("Click a file in the library, or a clip on the timeline, to see details about its file.")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func facts(_ item: MediaItem, _ details: MediaDetails) -> some View {
        if item.kind != .audio {
            section(item.kind == .video ? "Video" : "Image") {
                if item.kind == .video { row("Length", MediaDetails.length(item.duration)) }
                if details.size != .zero {
                    row("Size", MediaDetails.pixels(details.size) + (MediaDetails.common(details.size).map { item.kind == .video ? " (\($0))" : "" } ?? ""))
                }
                if details.fps > 0 { row("Frame rate", MediaDetails.rate(details.fps)) }
                if let format = details.video { row("Format", format) }
                if item.kind == .video { row("Colour", details.isHDR ? "HDR" : "Standard") }
                if details.isTurned { row("Turned", "Yes, SimpleCut shows it upright") }
            }
        }
        if item.kind != .picture {
            section("Sound") {
                if item.kind == .audio { row("Length", MediaDetails.length(item.duration)) }
                if let format = details.audio {
                    row("Format", format)
                    if details.channels > 0 { row("Channels", MediaDetails.channels(details.channels)) }
                    if details.sampleRate > 0 { row("Sample rate", String(format: "%g kHz", details.sampleRate / 1000)) }
                } else { row("Sound", "None") }
            }
        }
        section("File") {
            row("Size on disk", Collector.sizeText(details.bytes))
            if let type = details.type { row("Kind", type) }
            if let created = details.created { row("Created", created.formatted(date: .abbreviated, time: .shortened)) }
            if let modified = details.modified { row("Changed", modified.formatted(date: .abbreviated, time: .shortened)) }
            row("Folder", (item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
            let uses = model.project.uses(of: item)
            row("In this project", uses == 0 ? "Not used" : uses == 1 ? "Used once" : "Used \(uses) times")
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    }

    private func section<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.subheadline).foregroundColor(.secondary)
            content()
            Divider().padding(.top, 5)
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundColor(.secondary).frame(width: 92, alignment: .leading)
            Text(value).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
SIMPLECUT_END
cat > "$WORK/src/Model.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Motion.swift" <<'SIMPLECUT_END'
import CoreGraphics
import Foundation

/// The soft copy of a picture that fills black bars.
enum Backdrop {
    static let softness = 5.0, light: CGFloat = 0.72

    /// Small enough to be quick: about 120 pixels on the shorter side.
    static func reduction(_ size: CGSize) -> CGFloat { min(1, 120 / max(1, min(size.width, size.height))) }

    /// The processor's way: shrink, blur with plain averages, enlarge.
    static func draw(_ item: Drawing, _ transform: CGAffineTransform, _ window: CGRect, in canvas: CGContext) throws {
        let small = reduction(window.size)
        let width = max(2, Int((window.width * small).rounded())), height = max(2, Int((window.height * small).rounded()))
        guard let tiny = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: Renderer.space, bitmapInfo: Renderer.layout), let data = tiny.data else {
            throw SimpleCutError("There was not enough memory to draw the frame.")
        }
        tiny.interpolationQuality = .medium
        tiny.scaleBy(x: CGFloat(width) / window.width, y: CGFloat(height) / window.height)
        tiny.translateBy(x: -window.minX, y: -window.minY)
        var copy = item
        copy.transform = transform
        copy.window = nil
        try Renderer.place(copy, in: tiny)
        soften(data.assumingMemoryBound(to: UInt8.self), width, height, tiny.bytesPerRow)
        guard let image = tiny.makeImage() else { return }
        canvas.saveGState()
        canvas.clip(to: window)
        canvas.interpolationQuality = .high
        // A little larger, so the soft outer edge of the enlargement stays out of sight.
        canvas.draw(image, in: window.insetBy(dx: -1 / small, dy: -1 / small))
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1 - light)
        canvas.fill(window)
        canvas.restoreGState()
    }

    /// Three passes of averaging come very close to a true blur.
    private static func soften(_ base: UnsafeMutablePointer<UInt8>, _ width: Int, _ height: Int, _ row: Int) {
        let reach = 5
        var line = [Int](repeating: 0, count: max(width, height))
        func pass(_ count: Int, _ step: Int, _ start: Int) {
            for i in 0..<count { line[i] = Int(base[start + i * step]) }
            var sum = 0
            for i in -reach...reach { sum += line[min(count - 1, max(0, i))] }
            for i in 0..<count {
                base[start + i * step] = UInt8(sum / (reach * 2 + 1))
                sum += line[min(count - 1, i + reach + 1)] - line[max(0, i - reach)]
            }
        }
        for _ in 0..<3 {
            for channel in 0..<4 {
                for y in 0..<height { pass(width, 4, y * row + channel) }
                for x in 0..<width { pass(height, row, x * 4 + channel) }
            }
        }
    }
}

extension Title {
    /// The part of the text that comes after a number of words, or nil if all of it shows.
    static func hidden(in text: String, after words: Int) -> NSRange? {
        var seen = 0, inWord = false, i = text.startIndex
        while i < text.endIndex {
            let space = text[i].isWhitespace
            if !space && !inWord {
                if seen == words { return NSRange(i..<text.endIndex, in: text) }
                seen += 1
            }
            inWord = !space
            i = text.index(after: i)
        }
        return nil
    }

    /// How many words have appeared so far, or nil for titles that show everything at once.
    func wordsShown(after frame: Int, length: Int, fps: Int) -> Int? {
        guard motion == .words else { return nil }
        let count = text.split(whereSeparator: \.isWhitespace).count
        guard count > 1 else { return nil }
        // A comfortable pace, but always finished well before the title leaves.
        let pace = min(Double(fps) * 0.35, Double(length) * 0.6 / Double(count))
        let shown = 1 + Int(Double(max(0, frame)) / max(1, pace))
        return shown >= count ? nil : shown
    }
}

extension Drawing {
    /// Moves a title as it arrives.
    mutating func move(_ motion: Title.Motion, after frame: Int, fps: Int, in size: CGSize) {
        guard motion == .grow || motion == .rise else { return }
        let time = Double(frame + 1) / (Double(fps) * 0.7)
        guard time < 1 else { return }
        let left = pow(1 - max(0, time), 3)          // quick at first, then settling gently
        if motion == .rise {
            transform = transform.concatenating(CGAffineTransform(translationX: 0, y: -size.height * 0.16 * left))
        } else {
            let box = CGRect(origin: .zero, size: self.size).applying(transform), scale = 1 - 0.65 * left
            transform = transform.concatenating(CGAffineTransform(translationX: -box.midX, y: -box.midY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale)).concatenating(CGAffineTransform(translationX: box.midX, y: box.midY))
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Paste.swift" <<'SIMPLECUT_END'
import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// What another app has put on the clipboard, if SimpleCut can use it.
enum Clipboard {
    case files([URL])
    case image(Data)

    private static let images: [NSPasteboard.PasteboardType] = [.png, .tiff] + [UTType.jpeg, .heic, .gif].map { NSPasteboard.PasteboardType($0.identifier) }

    /// Files come first: for a copied file, Finder adds a picture of its icon as well.
    static func read(_ clipboard: NSPasteboard) -> Clipboard? {
        let found = clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !found.isEmpty { return .files(found.map { ($0 as NSURL).filePathURL ?? $0 }) }
        guard let type = clipboard.availableType(from: images), let data = clipboard.data(forType: type) else { return nil }
        return .image(data)
    }

    /// Looks only at the kinds of things there are, for menus.
    static func offers(_ clipboard: NSPasteboard) -> Bool { clipboard.availableType(from: [.fileURL] + images) != nil }
}

/// A copied picture that is not a file is kept in SimpleCut's own folder, so that projects find it again.
enum PastedImage {
    static let folderName = "Pasted Images"

    /// Named from its pixels, so the same picture is saved only once, whichever way it was copied.
    static func save(_ data: Data, in folder: URL) throws -> URL {
        guard let image = decode(data) else { throw SimpleCutError("The copied picture could not be read.") }
        let row = image.width * 4
        guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
                                     space: Renderer.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = canvas.data else {
            throw SimpleCutError("There was not enough memory for the copied picture.")
        }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let plain = canvas.makeImage() else { throw SimpleCutError("The copied picture could not be read.") }
        var hash = SHA256()
        hash.update(data: Data("\(image.width)x\(image.height)".utf8))
        hash.update(bufferPointer: UnsafeRawBufferPointer(start: pixels, count: row * image.height))
        let mark = hash.finalize().prefix(5).map { String(format: "%02x", $0) }.joined()

        let target = folder.appendingPathComponent("Pasted image \(mark).png"), manager = FileManager.default
        if let kept = CGImageSourceCreateWithURL(target as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }),
           kept.width == image.width, kept.height == image.height { return target }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).png")
        defer { try? manager.removeItem(at: temporary) }
        guard let file = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw SimpleCutError("The copied picture could not be saved.")
        }
        CGImageDestinationAddImage(file, plain, nil)
        guard CGImageDestinationFinalize(file) else { throw SimpleCutError("The copied picture could not be saved.") }
        try? manager.removeItem(at: target)       // damaged, or it would have been used
        try manager.moveItem(at: temporary, to: target)
        return target
    }

    /// The largest version, the right way up.
    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let images = (0..<min(CGImageSourceGetCount(source), 8)).compactMap { i in CGImageSourceCreateImageAtIndex(source, i, nil).map { (i, $0) } }
        guard let (index, image) = images.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else { return nil }
        let facts = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        guard (facts?[kCGImagePropertyOrientation] as? Int ?? 1) != 1 else { return image }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(image.width, image.height)] as CFDictionary) ?? image
    }
}

extension Project {
    /// Adds a whole file at a time in seconds: pictures and videos at the nearest join of the main track, cutting nothing,
    /// and sound on the first audio track that is free there.
    mutating func place(_ item: MediaItem, near seconds: Double) -> UUID {
        decideRate(from: [item])
        let before = self, frame = Int((seconds * Double(fps)).rounded())
        remember(item)
        let clip = newClip(for: item)
        if item.kind == .audio { insertFree(clip, near: frame, on: freeAudioTrack(at: frame, length: clip.length)) } else {
            insertMain(clip, at: mainIndex(near: frame))
            tidy()
            follow(from: before)
        }
        return clip.id
    }
}

extension AppModel {
    /// Copied clips stay available when another project is opened.
    private static var copied: Project?
    /// How many copies had been made anywhere on this Mac at that moment. If there have been more since, the clips are no longer the newest.
    private static var copiedAt = -1
    private var hasNewestClips: Bool { AppModel.copied != nil && AppModel.copiedAt == clipboard.changeCount }
    var canPaste: Bool { AppModel.copied != nil || Clipboard.offers(clipboard) }

    func copySelection() {
        guard !selected.isEmpty else { NSSound.beep(); return }
        AppModel.copied = project.copy(of: Set(selected))
        AppModel.copiedAt = clipboard.changeCount
    }

    func cutSelection() {
        guard !isInLibrary else { NSSound.beep(); return }      // the clip meant is not the one in view
        copySelection()
        if !selected.isEmpty { deleteSelection() }
    }

    /// Pastes whatever was copied last: clips from a timeline, files from Finder, or a picture.
    func paste() {
        guard !showsStart else { NSSound.beep(); return }
        // Read now, because something else may be copied before an earlier paste has finished.
        let found = hasNewestClips ? nil : Clipboard.read(clipboard)
        // Something copied since that cannot be used here, such as text, does not take the place of the clips.
        if found == nil, let copied = AppModel.copied {
            if pastesWaiting == 0 { pasteClips(copied) } else { queuePaste { [weak self] _ in self?.pasteClips(copied) } }
            return
        }
        guard let found else { NSSound.beep(); return }
        let folder = storage.folder.appendingPathComponent(PastedImage.folderName)
        queuePaste { [weak self] seconds in
            var urls: [URL] = []
            switch found {
            case .files(let files): urls = files
            case .image(let data):
                do { urls = [try await Task.detached(priority: .userInitiated) { try PastedImage.save(data, in: folder) }.value] } catch {
                    self?.errorMessage = error.localizedDescription
                    return
                }
            }
            guard let self else { return }
            let number = self.libraryNumber
            let items = await self.importFiles(urls)
            guard number == self.libraryNumber else { return }
            self.place(items, at: seconds ?? self.playheadSeconds)
        }
    }

    private var playheadSeconds: Double { Double(transport.playhead) / Double(project.fps) }

    /// Pastes happen one after another, in the order they were asked for. Each is told where to go,
    /// or nothing if it should simply follow the one before it.
    private func queuePaste(_ work: @escaping @MainActor (Double?) async -> Void) {
        pause()
        let follows = pastesWaiting > 0 && transport.playhead == playheadOfLastPaste
        let place = follows ? nil : playheadSeconds, number = libraryNumber, earlier = pasting
        pastesWaiting += 1
        playheadOfLastPaste = transport.playhead
        pasting = Task {
            await earlier?.value
            // If another project was opened meanwhile, the paste is forgotten.
            if number == libraryNumber { await work(place) }
            pastesWaiting -= 1
            playheadOfLastPaste = transport.playhead
        }
    }

    private func pasteClips(_ copied: Project) {
        let playhead = transport.playhead
        var added: [UUID] = []
        edit { added = $0.paste(copied, at: playhead) }
        select(added)
    }

    /// Every clip is a step of its own for undo. Pictures follow each other, and so do sounds.
    private func place(_ items: [MediaItem], at seconds: Double) {
        guard !items.isEmpty else { return }
        var added: [UUID] = [], next = (picture: seconds, sound: seconds), end = 0
        for item in items {
            var id: UUID?
            edit { id = $0.place(item, near: item.kind == .audio ? next.sound : next.picture) }
            guard let id, let clip = project.clip(id) else { continue }
            added.append(id)
            let finish = Double(clip.end) / Double(project.fps)
            if item.kind == .audio { next.sound = finish } else { next.picture = finish }
        }
        end = Int(((items.contains { $0.kind != .audio } ? next.picture : next.sound) * Double(project.fps)).rounded())
        select(added)
        movePlayhead(to: end)
    }
}
SIMPLECUT_END
cat > "$WORK/src/Recents.swift" <<'SIMPLECUT_END'
import AppKit
import Foundation

/// A project that was opened or saved, with just enough to show it on the start screen.
struct RecentProject: Codable, Identifiable, Equatable {
    var path: String
    var bookmark: Data?
    var date: Date
    var seconds: Double
    var clips: Int
    var picture: Data?            // a small JPEG

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isMissing: Bool { !FileManager.default.fileExists(atPath: path) }

    /// Follows a file that was moved or renamed.
    mutating func refreshLocation() {
        guard isMissing, let bookmark else { return }
        var stale = false
        if let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                                bookmarkDataIsStale: &stale), FileManager.default.fileExists(atPath: found.path) { path = found.path }
    }
}

extension Array where Element == RecentProject {
    static var limit: Int { 12 }

    /// Newest first, each project once.
    mutating func note(_ project: RecentProject) {
        var project = project
        if project.picture == nil { project.picture = first { $0.path == project.path }?.picture }
        removeAll { $0.path == project.path }
        insert(project, at: 0)
        if count > Self.limit { removeLast(count - Self.limit) }
    }
}

extension RecentProject {
    /// The folder made by Save with All Files, if this project is in one. It holds copies of videos, so it may be large.
    var ownFolder: URL? {
        let folder = url.deletingLastPathComponent()
        var isFolder: ObjCBool = false
        guard folder.lastPathComponent.precomposedStringWithCanonicalMapping == name.precomposedStringWithCanonicalMapping,
              FileManager.default.fileExists(atPath: folder.appendingPathComponent(Collector.filesFolder).path, isDirectory: &isFolder), isFolder.boolValue
        else { return nil }
        return folder
    }

    /// What is asked before the project goes to the Bin.
    func warning(isOpen: Bool, hasChanges: Bool) -> String {
        var text = "You can get it back from the Bin until you empty it. Your videos, music and pictures are not touched."
        if isOpen { text += "\n\nThis project is open, so it will be closed." + (hasChanges ? " Changes you have not saved will be lost." : "") }
        if ownFolder != nil { text += "\n\nIts folder also holds copies of the files it uses. That folder is left alone and shown in Finder, so you can decide." }
        return text
    }

    /// Moves the project file to the Bin, and nothing else. Never deletes for good: where there is no Bin, it fails and the file stays.
    func moveToBin() throws {
        let kind = try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile
        guard url.pathExtension.lowercased() == "simplecut", kind == true else { throw SimpleCutError("It is not a SimpleCut project file.") }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
}

extension Storage {
    var recentsURL: URL { folder.appendingPathComponent("Recent projects.json") }
}

extension AppModel {
    func loadRecents() {
        recents = (try? storage.loadRecents()) ?? []
        for i in recents.indices { recents[i].refreshLocation() }
    }

    /// Remembers the project just opened or saved, then adds its picture when that is ready.
    func noteRecent(_ url: URL) {
        var entry = RecentProject(path: url.path, bookmark: try? url.bookmarkData(), date: Date(),
                                  seconds: Double(project.total) / Double(project.fps),
                                  clips: project.trackIDs.reduce(0) { $0 + project.clips(on: $1).count })
        recents.note(entry)
        saveRecents()
        NSDocumentController.shared.noteNewRecentDocumentURL(url)       // for the Dock menu
        guard let clip = (project.clips(on: .main) + project.extra).first(where: { $0.kind == .video || $0.kind == .picture }),
              let item = project.mediaItem(clip.mediaID), !item.isMissing else { return }
        let seconds = clip.sourceStart + min(1, Double(clip.length) / Double(project.fps) * clip.speed / 2)
        Task {
            guard let image = await ThumbnailStore.shared.single(item, at: seconds)?.turned(clip.turns),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]),
                  let i = recents.firstIndex(where: { $0.path == entry.path }) else { return }
            entry = recents[i]
            entry.picture = data
            recents[i] = entry
            saveRecents()
        }
    }

    func forgetRecent(_ path: String) { recents.removeAll { $0.path == path }; saveRecents() }

    func isOpen(_ recent: RecentProject) -> Bool { fileURL?.standardizedFileURL.path == recent.url.standardizedFileURL.path }

    /// Asks first.
    func binRecent(_ recent: RecentProject) {
        let alert = NSAlert()
        alert.messageText = "Move “\(recent.name)” to the Bin?"
        alert.informativeText = recent.warning(isOpen: isOpen(recent), hasChanges: hasUnsavedChanges)
        alert.addButton(withTitle: "Move to Bin").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let folder = recent.ownFolder
        if binNow(recent), let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    }

    /// If anything goes wrong, the project stays where it is and in the list.
    @discardableResult
    func binNow(_ recent: RecentProject) -> Bool {
        do { try recent.moveToBin() } catch {
            errorMessage = "“\(recent.name)” was not moved to the Bin. It is still where it was.\n\(error.localizedDescription)"
            return false
        }
        if isOpen(recent) { closeProject() }
        forgetRecent(recent.path)
        return true
    }

    func clearRecents() {
        recents = []
        saveRecents()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// The list is only a convenience, so a failure to save it is not worth interrupting anyone.
    private func saveRecents() { try? storage.saveRecents(recents) }

    func openRecent(_ recent: RecentProject) {
        guard !recent.isMissing else {
            errorMessage = "“\(recent.name)” is no longer at \(recent.url.deletingLastPathComponent().path). If it is on an external drive, connect it and try again."
            return
        }
        // Already the current project: carry on with it, unsaved changes and all.
        if fileURL?.path == recent.path { showsStart = false } else { open(recent.url) }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Renderer.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/ScrubSound.swift" <<'SIMPLECUT_END'
import AVFoundation

/// Plays tiny pieces of the finished sound while the playhead is dragged or stepped.
/// The mix is read a couple of seconds at a time and kept in memory, so each piece can start at once.
@MainActor
final class ScrubSound {
    nonisolated static let rate = 44_100.0
    nonisolated static let chunk = 2.0            // seconds read at a time
    nonisolated static let piece = 0.07           // seconds heard at each place

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: ScrubSound.rate, channels: 2)!
    private var isReady = false
    private var source: (asset: AVComposition, mix: AVAudioMix)?
    private var version = 0
    private var chunks: [Int: [Float]] = [:]       // left and right in turn
    private var order: [Int] = []
    private var loading: Set<Int> = []
    private var waiting: (seconds: Double, since: Date)?
    private var queued = 0
    private var rest: Task<Void, Never>?
    private(set) var played = 0
    var loudness: Float = 1 { didSet { engine.mainMixerNode.outputVolume = loudness } }

    /// Call whenever the timeline or any volume changes.
    func use(_ built: Built?) {
        version += 1
        chunks = [:]; order = []; loading = []; waiting = nil
        source = built.flatMap { $0.composition.tracks(withMediaType: .audio).isEmpty ? nil : ($0.composition, $0.audioMix) }
    }

    func play(at seconds: Double) {
        guard source != nil, seconds >= 0 else { return }
        let i = Int(seconds / ScrubSound.chunk), inside = seconds / ScrubSound.chunk - Double(i)
        load(i)
        load(inside > 0.5 ? i + 1 : i - 1)          // the way the playhead is likely to go
        guard let samples = chunks[i] else { waiting = (seconds, Date()); return }
        waiting = nil
        // Pieces follow one another; more than two waiting would lag behind the hand.
        guard queued < 2, let buffer = buffer(ScrubSound.piece(of: samples, at: seconds - Double(i) * ScrubSound.chunk)), start() else { return }
        queued += 1
        played += 1
        node.scheduleBuffer(buffer) { [weak self] in Task { @MainActor in self?.queued -= 1 } }
        node.play()
        rest?.cancel()
        rest = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { self?.engine.pause() }
        }
    }

    private func start() -> Bool {
        if !isReady {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            isReady = true
        }
        if !engine.isRunning {
            queued = 0
            guard (try? engine.start()) != nil else { return false }       // no speakers: simply stay silent
        }
        return true
    }

    private func load(_ i: Int) {
        guard i >= 0, chunks[i] == nil, !loading.contains(i), let source else { return }
        loading.insert(i)
        let version = version
        Task {
            let samples = await Task.detached(priority: .userInitiated) {
                (try? ScrubSound.read(source.asset, mix: source.mix, from: Double(i) * ScrubSound.chunk)) ?? []
            }.value
            guard version == self.version else { return }       // the timeline changed meanwhile
            loading.remove(i)
            chunks[i] = samples
            order.append(i)
            if order.count > 24 { chunks[order.removeFirst()] = nil }
            if let waiting, Date().timeIntervalSince(waiting.since) < 0.4, Int(waiting.seconds / ScrubSound.chunk) == i { play(at: waiting.seconds) }
        }
    }

    /// The mixed sound for one chunk, with every volume, fade and speed applied.
    nonisolated static func read(_ asset: AVAsset, mix: AVAudioMix?, from: Double) throws -> [Float] {
        let tracks = asset.tracks(withMediaType: .audio), length = asset.duration.seconds
        guard !tracks.isEmpty, from < length else { return [] }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 44_100),
                                       duration: CMTime(seconds: min(chunk, length - from), preferredTimescale: 44_100))
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix
        output.audioTimePitchAlgorithm = .timeDomain
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? SimpleCutError("The sound could not be read.") }
        var result = [Float](repeating: 0, count: Int(chunk * rate) * 2)
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 4, destination: &values)
            let at = Int(((CMSampleBufferGetPresentationTimeStamp(sample).seconds - from) * rate).rounded()) * 2
            for (j, value) in values.enumerated() where at + j >= 0 && at + j < result.count { result[at + j] = value }
        }
        return result
    }

    /// A short piece with soft ends, so pieces join without clicks.
    nonisolated static func piece(of samples: [Float], at seconds: Double) -> [Float] {
        let total = samples.count / 2, first = Int(seconds * rate)
        let count = min(Int(piece * rate), total - first), soft = Int(0.006 * rate)
        guard first >= 0, count > soft * 2 else { return [] }
        var result = Array(samples[(first * 2)..<((first + count) * 2)])
        for i in 0..<soft {
            let gain = Float(i) / Float(soft), last = count - 1 - i
            result[i * 2] *= gain; result[i * 2 + 1] *= gain
            result[last * 2] *= gain; result[last * 2 + 1] *= gain
        }
        return result
    }

    private func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count / 2)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<(samples.count / 2) { channels[0][i] = samples[i * 2]; channels[1][i] = samples[i * 2 + 1] }
        return buffer
    }
}
SIMPLECUT_END
cat > "$WORK/src/SelfTest.swift" <<'SIMPLECUT_END'
import AVFoundation
import AppKit
import CoreText
import ImageIO

/// `SimpleCut --self-test` makes its own small files, edits, saves and exports them, and checks the results.
/// Parts can be named to run them separately: rules, processor, graphics. No name runs everything.
/// It never touches the user's projects or library.
enum SelfTest {
    nonisolated(unsafe) private static var failures = 0

    private static func check(_ ok: Bool, _ name: String, _ detail: String = "") {
        print((ok ? "  PASS  " : "  FAIL  ") + name + (ok || detail.isEmpty ? "" : " — " + detail))
        if !ok { failures += 1 }
    }

    static func run(_ parts: Set<String>) async -> Bool {
        func wants(_ part: String) -> Bool { parts.isEmpty || parts.contains(part) }
        setvbuf(stdout, nil, _IOLBF, 0)
        print("  INFO  Running the \(Chip.description).")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleCutTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if wants("rules") {
                editing()
                effects()
                transitions()
                snapping()
                adjusting()
                together()
                volumeLine()
                markersAndFreezing()
                try collecting(folder.appendingPathComponent("Collect"))
                try titles(folder)
                try saving(folder.appendingPathComponent("Support"))
                choosingFormats()
                library()
                marking()
                try await checkDetails(folder.appendingPathComponent("details"))
                try await checkGIFs(folder.appendingPathComponent("gifs"))
                try await checkPasting(folder.appendingPathComponent("pasting"))
            }
            if wants("formats") { try await checkFormats(folder.appendingPathComponent("formats")) }
            let graphics = wants("graphics") ? await GraphicsCheck.runSeparately() : .failed
            if wants("graphics") { print(graphics != .failed ? "  INFO  The graphics chip draws correctly and will be used."
                           : "  INFO  The graphics chip did not pass; SimpleCut will draw with the processor.") }
            if graphics == .readsOnProcessor { print("  INFO  The processor reads the video files, and the graphics chip draws them.") }
            for gpu in [false, true] where gpu ? graphics != .failed : wants("processor") {
                Renderer.shared.setGPU(gpu, readingOnProcessor: graphics == .readsOnProcessor)
                if gpu {
                    try await checkReading(folder.appendingPathComponent("reading"), "graphics chip")
                    Renderer.shared.setGPU(true, readingOnProcessor: graphics == .readsOnProcessor)
                }
                try await checkGreys(folder.appendingPathComponent(gpu ? "gpu-greys" : "cpu-greys"), gpu ? "graphics chip" : "processor")
                try await checkEffects(folder.appendingPathComponent(gpu ? "gpu-effects" : "cpu-effects"), gpu ? "graphics chip" : "processor")
                try await checkTransitions(folder.appendingPathComponent(gpu ? "gpu-moves" : "cpu-moves"), gpu ? "graphics chip" : "processor")
                try await checkShapes(folder.appendingPathComponent(gpu ? "gpu-shapes" : "cpu-shapes"), gpu ? "graphics chip" : "processor")
                try await checkAdjustments(folder.appendingPathComponent(gpu ? "gpu-adjust" : "cpu-adjust"), gpu ? "graphics chip" : "processor")
                try await checkPlacing(folder.appendingPathComponent(gpu ? "gpu-place" : "cpu-place"), gpu ? "graphics chip" : "processor")
                try await checkExtras(folder.appendingPathComponent(gpu ? "gpu-extras" : "cpu-extras"), gpu ? "graphics chip" : "processor")
                try await video(folder.appendingPathComponent(gpu ? "gpu" : "cpu"), label: gpu ? "graphics chip" : "processor")
                check(Renderer.shared.isUsingGPU == gpu, "Drawing stayed on the \(gpu ? "graphics chip" : "processor")")
            }
        } catch { check(false, "Self-test stopped early", "\(error)") }
        print(failures == 0 ? "All checks passed." : "\(failures) check(s) failed.")
        return failures == 0
    }

    // MARK: Editing rules

    private static func editing() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        check(project.total == 250, "Clip length in frames")
        let right = project.cut(clip.id, at: 100)!
        check(project.main.map(\.length) == [100, 150] && project.main[1].sourceStart == 4, "Cut at playhead")
        check(project.cut(clip.id, at: 100) == nil && project.cut(clip.id, at: 0) == nil, "No cut at a clip’s edge")
        project.trim(right, edge: .left, by: -500)
        check(project.main[1].length == 250 && project.main[1].sourceStart == 0, "Trim stops at the start of the file")
        project.trim(right, edge: .right, by: -200)
        project.trim(right, edge: .right, by: 9999)
        check(project.main[1].length == 250, "Trim stops at the end of the file")
        project.trim(right, edge: .left, by: 9999)
        check(project.main[1].length == 1, "A clip keeps at least one frame")
        project.trim(right, edge: .left, by: -9999)

        try? project.splitAudio(right)
        check(project.audio[0].first?.start == 100 && project.audio[0].first?.length == 250 && project.main[1].audioDetached,
              "Split audio keeps its place")
        project.move(right, to: .main, near: 0)
        check(project.main.first?.id == right, "Reorder clips")
        project.insertFree(Clip(kind: .picture, name: "a", length: 50), near: 0, on: .extra)
        project.insertFree(Clip(kind: .picture, name: "b", length: 50), near: 20, on: .extra)
        check(project.extra.map(\.start) == [0, 50], "Clips on extra tracks never overlap")
        let seconds = Double(project.total) / 25
        project.changeFrameRate(to: 30)
        check(abs(Double(project.total) / 30 - seconds) < 0.05 && project.extra[0].end <= project.extra[1].start,
              "Changing the frame rate keeps timing")
        project.removeAllClips()
        check(project.isEmpty && project.total == 0, "Clear timeline")
    }

    // MARK: Undo, fades and titles

    private static func effects() {
        var project = Project(), history = History()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let empty = project
        history.record(project, key: nil)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        let one = project
        history.record(project, key: nil)
        let right = project.cut(clip.id, at: 100)!
        let two = project
        let start = Date()
        for (i, letter) in ["a", "b", "c"].enumerated() {
            history.record(project, key: "typing", now: start + Double(i) * 0.2)
            project.main[0].name = letter
        }
        let typed = project
        var steps: [Project] = []
        while let previous = history.undo(from: project) { project = previous; steps.append(previous) }
        check(steps == [two, one, empty], "Undo steps back exactly, with typing as one step")
        while let next = history.redo(from: project) { project = next }
        check(project == typed, "Redo returns every step")
        _ = history.undo(from: project)
        history.record(project, key: nil)
        check(history.future.isEmpty, "A new change clears redo")

        project = two
        project.apply(.fadeFromBlack, to: clip.id, frames: 10)
        project.apply(.fadeThroughBlack, to: clip.id, frames: 20)
        check(project.main[0].fadeIn == 10 && project.main[0].fadeOut == 20 && project.main[1].fadeIn == 20,
              "Fades go on the right clips")
        check(!project.canApply(.fadeThroughBlack, to: right) && project.canApply(.fadeThroughBlack, to: right, atStart: true),
              "Through black needs a join")
        _ = project.cut(clip.id, at: 50)
        check(project.main[0].fadeIn == 10 && project.main[0].fadeOut == 0 && project.main[1].fadeIn == 0 && project.main[1].fadeOut == 20,
              "Cutting keeps fades at the outer ends")
        project.apply(.soundFadeIn, to: right, frames: 15)
        try? project.splitAudio(right)
        check(project.audio[0].first?.soundFadeIn == 15 && !project.canApply(.soundFadeIn, to: right), "Sound fades follow split audio")
        check(Clip.fitted(80, 40, length: 60) == (40, 20), "Long fades are fitted to short clips")
        var title = project.newTitle(.bottom)
        project.insertFree(title, near: 0, on: .titles)
        project.move(title.id, to: .main, near: 0)
        check(project.titles.count == 1, "Titles stay on the titles track")
        title = project.titles[0]
        project.changeFrameRate(to: 50)
        check(project.titles[0].fadeIn == title.fadeIn * 2 && project.titles[0].length == title.length * 2, "Fades keep their time at a new frame rate")
        // A Stage 1 project has no titles or fades in it.
        let old = "{\"format\":1,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.total == 9 && opened?.titles.isEmpty == true, "Projects from Stage 1 still open")
    }

    private static func transitions() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        for length in [100, 60, 80] {
            var clip = project.newClip(for: film)
            clip.length = length
            project.insertMain(clip, at: project.main.count)
        }
        let ids = project.main.map(\.id)
        project.apply(.dissolve, to: ids[0], frames: 20)
        project.apply(.fromLeft, to: ids[2], frames: 30, atStart: true)
        check(project.clips(on: .main).map(\.start) == [0, 80, 110] && project.total == 190, "Transitions overlap their two clips")
        check(project.joins == [0, 80, 110, 190] && project.mainIndex(near: 105) == 2, "Joins are found with transitions")

        let path = (0...1000).map { Layer.bounced(Double($0) / 1000) }
        let landings = zip(path, path.dropFirst()).filter { $0 < 0.004 && $1 > $0 && $1 < 0.01 }.count
        check(path[0] == 1 && path[1000] < 0.001 && path.allSatisfy { $0 >= 0 && $0 <= 1 } && path[380...].max()! < 0.23 && landings >= 3,
              "A bounce falls, bounces lower each time and comes to rest", "\(landings) \(path[380...].max()!)")
        check(project.neededFormat == 7, "Projects without new transitions still open in earlier versions")
        for effect in Effect.bounces + Effect.reveals {
            var newer = project
            newer.apply(effect, to: ids[0], frames: 20)
            let again = try? JSONDecoder().decode(Project.self, from: JSONEncoder().encode(newer))
            check(newer.neededFormat == 8 && newer.total == project.total && again?.main[1].transition?.kind == effect.transition && again == newer,
                  "\(effect.label) is saved with the project")
        }

        var cut = project
        check(cut.cut(ids[0], at: 90) == nil && cut.cut(ids[1], at: 90) == nil && cut.cut(ids[1], at: 110) == nil, "No cut inside a transition")
        let part = cut.cut(ids[1], at: 105)
        check(part != nil && cut.total == 190 && cut.overlaps == [0, 20, 0, 30], "Cutting beside transitions keeps them and the timing")

        var long = project
        long.update(ids[1]) { $0.transition?.frames = 9999 }
        long.update(ids[2]) { $0.transition?.frames = 9999 }
        let starts = long.clips(on: .main).map(\.start)
        check(starts == starts.sorted() && Set(starts).count == 3 && long.overlaps[1] + long.overlaps[2] <= 60, "Long transitions are fitted to short clips")

        var moved = project
        moved.main.swapAt(0, 2)
        moved.tidy()
        check(moved.main.allSatisfy { $0.transition == nil } && moved.total == 240, "Reordering removes transitions that no longer fit")
        var black = project
        black.apply(.fadeThroughBlack, to: ids[0], frames: 10)
        check(black.main[1].transition == nil && black.main[0].fadeOut == 10, "A new transition replaces the old one")
        var faster = project
        faster.changeFrameRate(to: 50)
        check(faster.total == 380 && faster.overlaps == [0, 40, 60], "Transitions keep their time at a new frame rate")
        var split = project
        try? split.splitAudio(ids[0])
        try? split.splitAudio(ids[1])
        var hand = split
        hand.main[0].pipPlace = Place(x: 0.1, y: 0.2)
        let kept = (try? JSONEncoder().encode(hand)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) }
        check(kept == hand, "Places are saved and opened")
        check(split.audio[0].first?.soundFadeOut == 20 && split.audio[1].first?.soundFadeIn == 20, "Split sound keeps its crossfade")

        let photo = MediaItem(name: "photo", path: "/photo", kind: .picture)
        var album = Project()
        album.fps = 25
        album.remember(photo)
        for _ in 0..<3 { album.insertMain(album.newClip(for: photo), at: 0) }
        album.insertFree(album.newClip(for: photo), near: 0, on: .extra)
        album.insertFree(album.newClip(for: photo), near: 100, on: .extra)
        album.setAllPictures(frames: 150, movements: [.zoomIn, .left])
        check(album.main.allSatisfy { $0.length == 150 } && (album.main + album.extra).allSatisfy { $0.movement != nil }
              && album.extra[0].end <= album.extra[1].start, "One length and movement for all pictures")

        let whole = Crop().shaped(ratio: 0.5)
        let smaller = whole.resized(.bottomRight, to: CGPoint(x: 0.5, y: 0.3), ratio: 0.5), wild = whole.resized(.topLeft, to: CGPoint(x: -5, y: -5), ratio: 0.5)
        check(abs(smaller.height - smaller.width / 2) < 0.0001 && wild.x >= 0 && wild.y >= 0 && whole.moved(dx: 9, dy: 9).y + whole.height <= 1.0001,
              "Crop box keeps its shape and stays inside")
        var cleared = project
        cleared.removeEffects(ids[1])
        check(project.hasEffects(ids[1]) && cleared.overlaps == [0, 0, 0] && !cleared.hasEffects(ids[1]), "Remove all effects from a clip")
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Transitions are saved and opened")
        let old = "{\"format\":2,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9,\"fadeIn\":3}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.main.first?.fadeIn == 3 && opened?.main.first?.transition == nil, "Projects from Stage 2 still open")
    }

    private static func snapping() {
        var project = Project()
        project.fps = 25
        project.insertMain(Clip(kind: .blank, name: "a", length: 100), at: 0)
        project.insertMain(Clip(kind: .blank, name: "b", length: 60), at: 1)
        let music = Clip(kind: .audio, name: "c", start: 0, length: 50)
        project.insertFree(music, near: 30, on: .audio(0))
        check(project.snapPoints(excluding: nil) == [0, 30, 80, 100, 160] && project.snapPoints(excluding: music.id) == [0, 100, 160]
              && project.snapPoints(excluding: nil, skippingMain: true) == [0, 30, 80], "Snapping finds clip edges")
        let start = Project.snap([97, 147], to: [0, 100, 160], reach: 5), end = Project.snap([112, 158], to: [0, 100, 160], reach: 5)
        check(start?.move == 3 && start?.point == 100 && end?.move == 2 && Project.snap([90], to: [0, 100], reach: 5) == nil
              && Project.snap([100], to: [100], reach: 0)?.move == 0, "Snapping uses the nearest edge within reach")

        project.shape = .portrait
        project.main[0].fills = true
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Video shape is saved and opened")
        let old = "{\"format\":3,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.shape == .landscape && opened?.main.first?.fills == false, "Projects from Stage 3 still open")
    }

    private static func adjusting() {
        var project = Project()
        project.fps = 25
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 10, fps: 25, hasAudio: true)
        project.remember(film)
        let clip = project.newClip(for: film)
        project.insertMain(clip, at: 0)
        try? project.setSpeed(clip.id, to: 2)
        check(project.total == 125 && project.available(for: project.main[0]) == 125, "Twice as fast is half as long")
        let right = project.cut(clip.id, at: 50)!
        check(project.main[1].sourceStart == 4 && project.main[1].length == 75, "Cutting a faster clip")
        project.trim(right, edge: .left, by: -999)
        check(project.main[1].length == 125 && project.main[1].sourceStart == 0, "Trimming a faster clip")
        try? project.setSpeed(right, to: 0.5)
        check(project.main[1].length == 500, "Half speed is twice as long")
        try? project.splitAudio(right)
        check(project.audio[0].first?.speed == 0.5 && project.audio[0].first?.length == 500, "Split sound keeps its speed")

        var tight = Project()
        tight.fps = 25
        tight.remember(film)
        var one = tight.newClip(for: film)
        one.length = 50
        tight.insertFree(one, near: 0, on: .audio(0))
        var two = one
        two.id = UUID()
        tight.insertFree(two, near: 60, on: .audio(0))
        let before = tight
        var refused = false
        do { try tight.setSpeed(one.id, to: 0.5) } catch { refused = true }
        check(refused && tight == before, "A slower clip never covers the next one")

        project.update(right) { $0.crop = Crop(x: 0.1, y: 0.2, width: 0.3, height: 0.4) }
        project.turn(right)
        let crop = project.main[1].crop!
        check(abs(crop.x - 0.4) < 0.001 && abs(crop.y - 0.1) < 0.001 && crop.width == 0.4 && crop.height == 0.3, "Rotating takes the crop with it")
        for _ in 0..<3 { project.turn(right) }
        check(project.main[1].turns == 0 && abs(project.main[1].crop!.x - 0.1) < 0.001, "Four quarter turns change nothing")
        project.update(right) { $0.adjustment = Adjustment(brightness: 0.2); $0.greenScreen = .blueDefault; $0.volume = 0.3; $0.lowers = true }
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Adjustments are saved and opened")
        let old = "{\"format\":4,\"shape\":\"square\",\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.shape == .square && opened?.main.first?.volume == 1 && opened?.main.first?.speed == 1, "Projects from Stage 4 still open")

        let green = GreenScreen.greenDefault.key, blue = GreenScreen.blueDefault.key
        func solid(_ key: GreenScreen.Key, _ r: Float, _ g: Float, _ b: Float) -> Float { key.apply(SIMD3(r, g, b)).1 }
        check([solid(green, 0.1, 0.75, 0.2), solid(green, 0.05, 0.35, 0.1), solid(green, 0.3, 0.9, 0.35), solid(blue, 0.1, 0.25, 0.85)].allSatisfy { $0 < 0.05 },
              "Light and dark parts of a screen vanish")
        check([solid(green, 0.85, 0.65, 0.55), solid(green, 0.35, 0.22, 0.16), solid(green, 1, 1, 1), solid(green, 0.02, 0.02, 0.02), solid(green, 0.8, 0.1, 0.1),
               solid(green, 0.1, 0.2, 0.8), solid(blue, 0.85, 0.65, 0.55), solid(blue, 0.2, 0.7, 0.2)].allSatisfy { $0 > 0.98 },
              "Skin, white, black and other colours stay")
    }

    private static func volumeLine() {
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }
        var clip = Clip(kind: .audio, name: "song", start: 50, length: 250, sourceStart: 2)      // seconds 2 to 12 of the file
        clip.volume = 0.8
        let one = clip.addPoint(at: 4), two = clip.addPoint(at: 8)
        check(one == 0 && two == 1 && near(clip.loudness(at: 3), 0.8) && near(clip.loudness(at: 6), 0.8), "New volume points change nothing until moved")
        clip.movePoint(1, to: 8, level: 0.2, room: 0.04)
        check(near(clip.loudness(at: 4), 0.8) && near(clip.loudness(at: 6), 0.5) && near(clip.loudness(at: 8), 0.2) && near(clip.loudness(at: 11), 0.2),
              "Volume runs straight between points")
        let middle = clip.addPoint(at: 6)
        check(middle == 1 && near(clip.volumePoints[1].level, 0.5), "A point added later lands on the line")
        clip.movePoint(1, to: 99, level: 9, room: 0.04)
        check(near(clip.volumePoints[1].time, 7.96) && clip.volumePoints[1].level == 2, "Points cannot pass each other or go above 200%")
        clip.volumePoints.remove(at: 1)
        let moved = clip.movedLine(at: 6, by: 0.1), end = clip.movedLine(at: 10, by: 0.1), start = clip.movedLine(at: 3, by: -5)
        check(near(moved.volumePoints[0].level, 0.9) && near(moved.volumePoints[1].level, 0.3) && near(end.volumePoints[0].level, 0.8) && near(end.volumePoints[1].level, 0.3)
              && start.volumePoints[0].level == 0 && near(start.volumePoints[1].level, 0.2), "Dragging the line moves the points beside it")
        var whole = Clip(kind: .audio, name: "song", length: 10)
        whole = whole.movedLine(at: 0, by: -0.6)
        check(near(whole.volume, 0.4) && whole.movedLine(at: 0, by: 0.59).volume == 1, "Dragging a line without points changes the whole clip")
        clip.volume = 0
        let muted = clip.movedLine(at: 6, by: 0.5)
        check(muted.volume == 1 && near(muted.volumePoints[0].level, 0.5), "A muted clip can be raised again")
        clip.volume = 1

        let song = MediaItem(name: "song", path: "/song", kind: .audio, duration: 60, hasAudio: true)
        var project = Project()
        project.fps = 25
        project.remember(song)
        clip.mediaID = song.id
        project.insertFree(clip, near: 50, on: .audio(0))
        func gain(_ project: Project, _ frame: Int) -> Double {
            let at = project.audio[0].first { $0.start <= frame && $0.end > frame }!
            return at.loudness(at: at.moment(atFrame: Double(frame), fps: project.fps))
        }
        let before = gain(project, 160)
        var cut = project
        let right = cut.cut(clip.id, at: 150)!
        check(near(gain(cut, 160), before) && near(gain(cut, 149), gain(project, 149)), "Cutting keeps the volume line")
        cut.trim(right, edge: .left, by: 5)
        check(near(gain(cut, 160), before), "Trimming keeps the volume line on the same sound")
        var fast = project
        try? fast.setSpeed(clip.id, to: 2)
        check(near(gain(fast, 50 + 55), before), "Changing speed keeps the volume line on the same sound", "\(gain(fast, 105)) \(before)")
        let points = Envelope(project.audio[0][0], ducking: nil, fps: 25).points
        check(points.map(\.frame) == [50, 100, 200, 300] && near(points[1].gain, 0.8) && near(points[2].gain, 0.2), "Points become sound levels", "\(points)")
        let data = try? JSONEncoder().encode(project)
        check(data.flatMap { try? JSONDecoder().decode(Project.self, from: $0) } == project, "Volume points are saved and opened")
        var louder = project
        louder.audio[0][0].volume = 0.3
        louder.audio[0][0].volumePoints = []
        var later = project
        later.audio[0][0].start = 60
        check(louder.withoutLoudness == project.withoutLoudness && later.withoutLoudness != project.withoutLoudness, "Only volume can change without stopping playback")
        let old = "{\"format\":5,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9,\"volume\":0.5}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.main.first?.volume == 0.5 && opened?.main.first?.volumePoints.isEmpty == true, "Projects from version 0.7 still open")
    }

    private static func markersAndFreezing() {
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let photo = MediaItem(name: "still", path: "/still", kind: .picture)
        var project = Project()
        project.fps = 25
        project.remember(film)
        for _ in 0..<2 {
            var clip = project.newClip(for: film)
            clip.length = 100
            project.insertMain(clip, at: project.main.count)
        }
        for frame in [80, 20, 50, 20] { project.toggleMarker(at: frame) }
        check(project.markers == [50, 80] && project.snapPoints(excluding: nil).contains(50), "Markers are set, removed and snapped to")
        var faster = project
        faster.changeFrameRate(to: 50)
        check(faster.markers == [100, 160] && project.withoutLooks == project.withoutMarkers.withoutLooks, "Markers keep their time and disturb nothing")

        let first = project.main[0].id
        project.main[0].fills = true
        var early = project.newTitle(.centre), late = project.newTitle(.centre)
        early.length = 10; late.length = 10
        project.insertFree(early, near: 10, on: .titles)
        project.insertFree(late, near: 70, on: .titles)
        let before = project
        let still = project.freeze(first, at: 40, with: photo, frames: 50)
        project.tidy()
        project.follow(from: before)
        let main = project.clips(on: .main)
        check(still == main[1].id && main.map(\.start) == [0, 40, 90, 150] && main[1].fills && main[1].kind == .picture && abs(main[2].sourceStart - 1.6) < 0.001,
              "A freeze frame goes in at the playhead", "\(main.map(\.start))")
        check(project.titles.map(\.start) == [10, 120], "Later titles move along with a freeze frame", "\(project.titles.map(\.start))")
        var atStart = before
        _ = atStart.freeze(before.main[1].id, at: 100, with: photo, frames: 25)
        check(atStart.main.count == 3 && atStart.clips(on: .main)[1].kind == .picture, "A freeze frame at a clip’s first frame")
        var side = before
        var inset = side.newClip(for: film)
        inset.length = 60
        side.insertFree(inset, near: 0, on: .extra)
        _ = side.freeze(inset.id, at: 20, with: photo, frames: 30)
        check(side.extra.map(\.start) == [0, 20, 50] && side.extra.last?.end == 90, "A freeze frame on the extra track", "\(side.extra.map(\.start))")

        var clip = Clip(kind: .audio, name: "a", length: 100)
        let quiet = Waveform(peaks: (0..<400).map { $0 % 40 < 20 ? 0 : 51 })          // speech at 20%, with pauses
        let level = Loudness.level(of: clip, in: quiet, fps: 25)
        check(level.map { abs($0 - 0.2) < 0.01 } == true && Loudness.volume(for: 0.2) == 2 && abs(Loudness.volume(for: 0.8) - 0.625) < 0.001
              && Loudness.volume(for: 0.505) == 1 && Loudness.level(of: clip, in: Waveform(peaks: [0, 0]), fps: 25) == nil, "Loudness ignores pauses and stays within limits")
        clip.volumePoints = [VolumePoint(time: 0, level: 0.5)]
        check(Loudness.level(of: clip, in: quiet, fps: 25).map { abs($0 - 0.1) < 0.01 } == true, "Loudness counts your own volume points")

        var title = Title(text: "Bună ziua,\n România  frumoasă")
        title.motion = .words
        let text = title.text as NSString
        check(Title.hidden(in: title.text, after: 2).map { text.substring(with: $0) } == "România  frumoasă" && Title.hidden(in: title.text, after: 4) == nil
              && (0..<100).map { title.wordsShown(after: $0, length: 100, fps: 25) ?? 4 }.allSatisfy { (1...4).contains($0) }
              && title.wordsShown(after: 0, length: 100, fps: 25) == 1 && title.wordsShown(after: 61, length: 100, fps: 25) == nil, "Words appear one by one, in time")
        let old = "{\"format\":6,\"fps\":25,\"main\":[{\"id\":\"\(UUID())\",\"kind\":\"blank\",\"length\":9}],\"extra\":[],\"titles\":[],\"audio\":[[],[],[]],\"media\":[]}"
        let opened = try? JSONDecoder().decode(Project.self, from: Data(old.utf8))
        check(opened?.markers == [] && opened?.main.first?.blursBehind == false, "Projects from version 0.9 still open")
    }

    /// A project saved with its files must open after the whole folder has moved and the originals are gone.
    private static func collecting(_ folder: URL) throws {
        let manager = FileManager.default, storage = Storage(folder: folder.appendingPathComponent("Support"))
        func write(_ path: String, _ text: String) throws -> URL {
            let url = folder.appendingPathComponent(path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }
        var project = Project()
        project.fps = 25
        // Two different files with the same name, and one used twice.
        let files = [try write("A/Mamă.mov", "one"), try write("B/Mamă.mov", "two"), try write("C/muzică.m4a", "three")]
        for (i, url) in (files + [files[0]]).enumerated() {
            let item = MediaItem(name: url.lastPathComponent, path: url.path, kind: i == 2 ? .audio : .video, duration: 4, fps: 25)
            project.remember(item)
            if i == 2 { project.insertFree(project.newClip(for: item), near: 0, on: .audio(0)) } else { project.insertMain(project.newClip(for: item), at: i) }
        }
        let target = folder.appendingPathComponent("Vacanță")
        let file = try Collector.collect(project, named: "Vacanță", into: target, storage: storage)
        let copies = try manager.contentsOfDirectory(atPath: target.appendingPathComponent("Files").path).filter { !$0.hasPrefix(".") }.map { $0.precomposedStringWithCanonicalMapping }.sorted()
        check(copies == ["Mamă 2.mov", "Mamă.mov", "muzică.m4a"], "Every file is copied once, without mixing up names", "\(copies)")

        let moved = folder.appendingPathComponent("Alt Mac/Vacanță")
        try manager.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: target, to: moved)
        for name in ["A", "B", "C"] { try manager.removeItem(at: folder.appendingPathComponent(name)) }
        let opened = try storage.loadProject(moved.appendingPathComponent("Vacanță.simplecut"))
        let contents = try opened.media.map { try String(contentsOf: $0.url, encoding: .utf8) }
        check(contents == ["one", "two", "three", "one"] && opened.media.allSatisfy { !$0.isMissing && $0.relative == nil } && opened.main.map(\.id) == project.main.map(\.id),
              "The folder opens on another Mac without the originals", "\(contents)")
        _ = file

        // A file that only waits in the library is copied too; one that is gone does not stand in the way.
        var waiting = Project()
        let spare = try write("F/rezervă.png", "six")
        waiting.library = [MediaItem(name: "rezervă.png", path: spare.path, kind: .picture), MediaItem(name: "lost", path: "/lost.mov", kind: .video)]
        let shelf = folder.appendingPathComponent("Raft")
        var kept = try storage.loadProject(try Collector.collect(waiting, named: "Raft", into: shelf, storage: storage))
        let shown = kept.takeLibrary()
        check(shown.count == 2 && shown[0].path.hasPrefix(shelf.path) && !shown[0].isMissing && shown[1].isMissing, "Files waiting in the library are copied as well", "\(shown.map(\.path))")

        // Adding a file later and saving again copies only the new one.
        var more = opened
        let extra = try write("D/nou.png", "four")
        let item = MediaItem(name: "nou.png", path: extra.path, kind: .picture)
        more.remember(item)
        more.insertMain(more.newClip(for: item), at: 0)
        _ = try Collector.collect(more, named: "Vacanță", into: moved, storage: storage)
        check(try manager.contentsOfDirectory(atPath: moved.appendingPathComponent("Files").path).filter { !$0.hasPrefix(".") }.count == 4, "Saving again adds only what is new")

        let stopped = folder.appendingPathComponent("Stopped")
        var cancelled = false, calls = 0
        more.media.append(MediaItem(name: "x", path: try write("E/x.mov", "five").path, kind: .video))
        do { _ = try Collector.collect(more, named: "Stopped", into: stopped, storage: storage) { _, _ in calls += 1; return calls < 3 } } catch is CancellationError { cancelled = true }
        check(cancelled && !manager.fileExists(atPath: stopped.path) && manager.fileExists(atPath: extra.path), "Cancelling leaves nothing behind")
        try manager.removeItem(at: extra)
        var refused = false
        do { _ = try Collector.collect(more, named: "Missing", into: folder.appendingPathComponent("Missing"), storage: storage) } catch { refused = true }
        check(refused && !manager.fileExists(atPath: folder.appendingPathComponent("Missing").path), "It refuses when a file is missing")
    }

    private static func together() {
        let film = MediaItem(name: "film", path: "/film", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let other = MediaItem(name: "other", path: "/other", kind: .video, duration: 20, fps: 25, hasAudio: true)
        let song = MediaItem(name: "song", path: "/song", kind: .audio, duration: 60, hasAudio: true)
        var start = Project()
        start.fps = 25
        [film, other, song].forEach { start.remember($0) }
        for item in [film, other, film] {
            var clip = start.newClip(for: item)
            clip.length = 100
            clip.sourceStart = 2
            start.insertMain(clip, at: start.main.count)
        }
        let video = start.main.map(\.id)
        var title = start.newTitle(.centre)
        title.length = 40
        start.insertFree(title, near: 130, on: .titles)         // 30 frames into the second clip
        var music = start.newClip(for: song)
        music.length = 280
        start.insertFree(music, near: 0, on: .audio(0))
        var effect = start.newClip(for: song)
        effect.length = 20
        start.insertFree(effect, near: 220, on: .audio(1))      // 20 frames into the third clip
        /// Makes a change the way the app does.
        func after(_ project: Project, _ change: (inout Project) -> Void) -> Project {
            var copy = project
            change(&copy)
            copy.tidy()
            copy.follow(from: project)
            return copy
        }
        func places(_ p: Project) -> [Int] { [p.clip(title.id)?.start ?? -1, p.clip(music.id)?.start ?? -1, p.clip(effect.id)?.start ?? -1] }

        let shorter = after(start) { $0.trim(video[0], edge: .right, by: -40) }
        check(places(shorter) == [90, 0, 180], "Titles and sounds follow when a clip before them gets shorter", "\(places(shorter))")
        let trimmed = after(start) { $0.trim(video[1], edge: .left, by: 10) }
        check(places(trimmed) == [120, 0, 210], "They stay with the same moment when its start is trimmed", "\(places(trimmed))")
        let dissolved = after(start) { $0.apply(.dissolve, to: video[0], frames: 25) }
        check(places(dissolved) == [105, 0, 195], "They follow when a transition is added", "\(places(dissolved))")
        let swapped = after(start) { $0.moveMain([video[2]], toJoin: 0) }
        check(places(swapped) == [230, 0, 20] && swapped.main.map(\.id) == [video[2], video[0], video[1]], "They follow when clips are reordered", "\(places(swapped))")
        let cut = after(start) { $0.cut(video[1], at: 120) }
        check(places(cut) == [130, 0, 220] && places(after(cut) { $0.trim(video[1], edge: .right, by: -5) }) == [125, 0, 215], "They follow after a cut", "\(places(cut))")
        let gone = after(start) { $0.remove(video[1]) }
        check(places(gone) == [100, 0, 120], "They close up when their video is deleted", "\(places(gone))")
        let fast = after(start) { try? $0.setSpeed(video[1], to: 2) }
        check(places(fast) == [115, 0, 170], "They follow a change of speed", "\(places(fast))")
        var pinned = start
        pinned.update(title.id) { $0.follows = false }
        pinned.update(music.id) { $0.follows = true }
        let intro = after(pinned) { $0.insertMain(Clip(kind: .blank, name: "intro", length: 50), at: 0) }
        check(places(intro) == [130, 50, 270], "Following can be chosen for each clip", "\(places(intro))")

        var split = start
        try? split.splitAudio(video[1])
        let sound = split.audio.joined().first { $0.mediaID == other.id }!
        let inTime = after(split) { $0.trim(video[1], edge: .left, by: 10) }
        let moved = inTime.clip(sound.id)!
        // Picture and sound must show and play the same moment of the file at any frame.
        let picture = inTime.clips(on: .main)[1]
        check(moved.start - Int(moved.sourceStart * 25) == picture.start - Int(picture.sourceStart * 25), "Split sound stays in time when its video is trimmed")

        // Several at once
        let group: Set<UUID> = [title.id, effect.id]
        check(start.possibleShift(group, wanted: 15) == 15 && start.possibleShift(group, wanted: -500) == -130, "Several clips move together")
        var blocked = start
        var wall = effect
        wall.id = UUID()
        blocked.insertFree(wall, near: 260, on: .audio(1))
        check(blocked.possibleShift(group, wanted: 30) == 20, "Moving several never covers another clip", "\(blocked.possibleShift(group, wanted: 30))")
        var block = start
        block.moveMain([video[0], video[2]], toJoin: 3)
        check(block.main.map(\.id) == [video[1], video[0], video[2]], "Several main clips move as one")

        let copied = start.copy(of: [video[1], title.id])
        check(copied.main.count == 1 && copied.titles.first?.start == 30 && copied.audio.joined().isEmpty, "Copy keeps distances", "\(copied.titles.first?.start ?? -1)")
        var pasted = start
        let added = pasted.paste(copied, at: 300)
        check(added.count == 2 && pasted.main.count == 4 && pasted.titles.map(\.start) == [130, 330] && Set(pasted.main.map(\.id)).count == 4, "Paste at the playhead", "\(pasted.titles.map(\.start))")
        var middle = start
        _ = middle.paste(copied, at: 100)
        check(middle.titles.map(\.start) == [130, 230] && places(middle)[2] == 320, "Pasting in the middle moves the rest along", "\(middle.titles.map(\.start)) \(places(middle))")
        var joined = start
        joined.apply(.dissolve, to: video[0], frames: 20)
        var elsewhere = Project()
        elsewhere.fps = 50
        _ = elsewhere.paste(joined.copy(of: Set(video)), at: 0)
        check(elsewhere.overlaps == [0, 40, 0] && elsewhere.total == 560 && elsewhere.media.count == 2, "Copy to another project with its transitions", "\(elsewhere.overlaps) \(elsewhere.total)")
    }

    private static func titles(_ folder: URL) throws {
        let letters = Array("ĂÂÎȘȚăâîșț".utf16)
        for face in Title.Face.allCases {
            var glyphs = [CGGlyph](repeating: 0, count: letters.count)
            check(CTFontGetGlyphsForCharacters(Renderer.font(face, size: 40), letters, &glyphs, letters.count),
                  "Romanian letters in the \(face.rawValue) font")
        }
        let frame = CGSize(width: 1280, height: 720)
        func draw(_ text: String) -> CGImage? {
            guard case .picture(let picture)? = Renderer.shared.title(Title(text: text), frame: frame)?.content else { return nil }
            return picture.bitmap
        }
        let comma = draw("ș ț ă"), plain = draw("s t a")
        check(comma != nil && comma?.dataProvider?.data as Data? != plain?.dataProvider?.data as Data?, "Accents are really drawn")
        for shape in [FrameShape.portrait, .square] {
            let tall = shape.previewSize
            guard case .picture(let picture)? = Renderer.shared.title(Title(text: "Vacanță în București", size: 0.13), frame: tall)?.content
            else { check(false, "Title in \(shape.rawValue)"); continue }
            // One line of this size is about a sixth of the width high; three or more lines would mean broken words.
            check(CGFloat(picture.bitmap.width) <= tall.width && CGFloat(picture.bitmap.height) < tall.width * 0.5, "Title suits a \(shape.rawValue) video")
        }
        let long = draw(String(repeating: "Bună ziua, România! ", count: 60))
        check((long?.height ?? 9999) <= 720, "Very long titles still fit the frame")
    }

    // MARK: Saving

    private static func saving(_ folder: URL) throws {
        let storage = Storage(folder: folder)
        try storage.prepare()
        var project = Project()
        project.insertMain(Clip(kind: .blank, name: "Țară, școală, mâine", length: 40), at: 0)
        let good = folder.appendingPathComponent("Good.simplecut")
        try storage.saveProject(project, to: good)
        check(try storage.loadProject(good) == project, "Save and open a project, with Romanian letters")
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: good)) as? [String: Any]
        check(written?["format"] as? Int == 7, "A plain project is written so that SimpleCut 1.1 can open it")
        for length in 1...25 { project.main[0].length = length; try storage.saveProject(project, to: good) }
        check(try FileManager.default.contentsOfDirectory(atPath: storage.backupsURL.path).count == Storage.backupLimit,
              "Backups are made and old ones tidied")

        let newer = folder.appendingPathComponent("Newer.simplecut")
        for (url, text) in [(folder.appendingPathComponent("Damaged.simplecut"), "{ damaged"), (newer, "{\"format\": 99}")] {
            try Data(text.utf8).write(to: url)
            var loadFailed = false, saveFailed = false
            do { _ = try storage.loadProject(url) } catch { loadFailed = true }
            do { try storage.saveProject(project, to: url) } catch { saveFailed = true }
            check(loadFailed && saveFailed && (try? Data(contentsOf: url)) == Data(text.utf8),
                  "\(url.lastPathComponent) is refused and never overwritten")
        }
        // A project keeps its whole library, whether the files are used or not.
        let here = folder.appendingPathComponent("here.mov")
        try Data([1]).write(to: here)
        let used = MediaItem(name: "here", path: here.path, kind: .video, duration: 4, fps: 25), idle = MediaItem(name: "idle", path: here.path + "2", kind: .audio, duration: 3),
            gone = MediaItem(name: "gone", path: "/gone.mov", kind: .video, duration: 4, fps: 25)
        var full = Project()
        [used, gone].forEach { full.remember($0); full.insertMain(full.newClip(for: $0), at: 0) }
        var whole = full
        whole.library = [used, idle]
        let shelf = folder.appendingPathComponent("Shelf.simplecut")
        try storage.saveProject(whole, to: shelf)
        var opened = try storage.loadProject(shelf)
        let taken = opened.takeLibrary()
        check(taken.map(\.name) == ["here", "idle", "gone"] && opened.library == nil && opened == full, "A project is saved with its own library, and missing files can be found again",
              "\(taken.map(\.name))")
        var bare = Project()
        bare.library = []
        try storage.saveProject(bare, to: shelf)
        var emptied = try storage.loadProject(shelf), older = full
        older.remember(MediaItem(name: "again", path: here.path, kind: .video))
        check(emptied.takeLibrary().isEmpty && older.takeLibrary().map(\.name) == ["here", "gone"], "An empty library stays empty, and older projects list each file they use once")
        // What the start screen says and does before a project goes to the Bin. Nothing is put in the real Bin here.
        let gathered = folder.appendingPathComponent("Vacanță/Vacanță.simplecut")
        try FileManager.default.createDirectory(at: gathered.deletingLastPathComponent().appendingPathComponent("Files"), withIntermediateDirectories: true)
        try storage.saveProject(Project(), to: gathered)
        func entry(_ url: URL) -> RecentProject { RecentProject(path: url.path, date: Date(), seconds: 1, clips: 1) }
        check(entry(gathered).ownFolder?.lastPathComponent.precomposedStringWithCanonicalMapping == "Vacanță" && entry(good).ownFolder == nil, "A project saved with its files knows its folder")
        let calm = entry(good).warning(isOpen: false, hasChanges: true), open = entry(gathered).warning(isOpen: true, hasChanges: true)
        check(!calm.contains("open") && !calm.contains("lost") && open.contains("will be lost") && open.contains("left alone") && !entry(good).warning(isOpen: true, hasChanges: false).contains("lost"),
              "The question about the Bin fits the project")
        var spared = 0
        for url in [here, gathered.deletingLastPathComponent(), folder.appendingPathComponent("None.simplecut")] {
            do { try entry(url).moveToBin() } catch { spared += 1 }
        }
        check(spared == 3 && FileManager.default.fileExists(atPath: here.path) && FileManager.default.fileExists(atPath: gathered.path), "Only project files can go to the Bin")
        var recents: [RecentProject] = []
        func recent(_ name: String, picture: Data? = nil) -> RecentProject {
            RecentProject(path: folder.appendingPathComponent(name).path, date: Date(), seconds: 90, clips: 3, picture: picture)
        }
        for i in 0..<15 { recents.note(recent("Proiect \(i).simplecut", picture: Data([1]))) }
        recents.note(recent("Proiect 8.simplecut"))
        check(recents.count == [RecentProject].limit && recents[0].name == "Proiect 8" && recents[0].picture == Data([1]) && recents.filter { $0.name == "Proiect 8" }.count == 1
              && recents.last?.name == "Proiect 3", "Recent projects are listed once, newest first", "\(recents.map(\.name))")
        try storage.saveRecents(recents)
        check(try storage.loadRecents() == recents && recents[0].isMissing, "The list of recent projects is kept")
        // A project that is moved must still be found.
        var moved = RecentProject(path: good.path, bookmark: try good.bookmarkData(), date: Date(), seconds: 1, clips: 1)
        let elsewhere = folder.appendingPathComponent("Mutat aici.simplecut")
        try FileManager.default.moveItem(at: good, to: elsewhere)
        moved.refreshLocation()
        check(moved.name == "Mutat aici" && !moved.isMissing, "A recent project is found after it is moved", moved.path)
        try Data("bad".utf8).write(to: storage.recentsURL)
        check((try? storage.loadRecents()) == nil && !FileManager.default.fileExists(atPath: storage.recentsURL.path), "A damaged list never gets in the way")

        try Data("bad".utf8).write(to: storage.recoveryURL)
        do { _ = try storage.loadRecovery() } catch {}
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("Unreadable") }
        check(kept, "A damaged autosave is kept aside")
    }

    // MARK: Playback and export

    private static func video(_ folder: URL, label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ramp = folder.appendingPathComponent("ramp.mov"), sideways = folder.appendingPathComponent("sideways.mov")
        let tone = folder.appendingPathComponent("tone.wav"), picture = folder.appendingPathComponent("picture.png")
        // Neighbouring frames differ by at least 47 levels, so a wrong frame cannot be mistaken for compression.
        try await Filler.writeVideo(to: ramp, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 53 % 200) }
        try await Filler.writeVideo(to: sideways, size: CGSize(width: 640, height: 360), fps: 30, frames: 60,
                                    transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)) { _ in 200 }
        try writeTone(tone, seconds: 1)
        try writePicture(picture)

        var items: [MediaItem] = []
        for url in [ramp, sideways, tone, picture] { items.append(try await Importer.item(for: url)) }
        check(items.map(\.kind) == [.video, .video, .audio, .picture], "Import video, sound and pictures (\(label))")

        // 0–20 ramp, 20–40 ramp cut to its last part, 40–50 black, 50–75 picture, 75–100 sideways video.
        var project = Project()
        project.fps = 25
        items.forEach { project.remember($0) }
        let first = project.newClip(for: items[0])
        project.insertMain(first, at: 0)
        let second = project.cut(first.id, at: 30)!
        project.trim(first.id, edge: .right, by: -10)
        project.insertMain(Clip(kind: .blank, name: "Black", length: 10), at: 2)
        project.insertMain(Clip(kind: .picture, mediaID: items[3].id, name: "Picture", length: 25), at: 3)
        project.insertMain(Clip(kind: .video, mediaID: items[1].id, name: "Sideways", length: 25), at: 4)
        var inset = Clip(kind: .picture, mediaID: items[3].id, name: "Inset", length: 10)
        inset.layout = .pictureInPicture
        inset.corner = .topRight
        project.insertFree(inset, near: 40, on: .extra)
        project.insertFree(project.newClip(for: items[2]), near: 50, on: .audio(1))
        project.insertFree(project.newClip(for: items[2]), near: 75, on: .audio(2))
        check(project.main[1].id == second && project.total == 100, "Build a timeline (\(label))")

        let built = try await Builder.build(project, size: CGSize(width: 1280, height: 720), highQuality: false)
        check(abs(built.composition.duration.seconds - 4) < 0.001, "Timeline duration (\(label))")
        try await checkFrames(built.composition, built.videoComposition, "preview, \(label)", size: CGSize(width: 1280, height: 720))

        let output = folder.appendingPathComponent("out.mp4")
        let begun = Date()
        try await Exporter().export(project, quality: .hd, to: output) { _ in }
        print(String(format: "  INFO  1080p export of 4 seconds took %.1f seconds (%@).", Date().timeIntervalSince(begun), label))
        let result = AVURLAsset(url: output)
        let size = try await result.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        check(size == CGSize(width: 1920, height: 1080), "1080p size (\(label))", "\(String(describing: size))")
        check(abs(try await result.load(.duration).seconds - 4) < 0.1, "Exported duration (\(label))")
        try await checkFrames(result, nil, "export, \(label)", size: CGSize(width: 1920, height: 1080))
        let loud = try await level(result, from: 2.2, to: 2.8), quiet = try await level(result, from: 0.5, to: 1.5)
        let other = try await level(result, from: 3.2, to: 3.8)
        check(loud > 0.1 && quiet < 0.01, "Sound is in the right place (\(label))", "\(loud) / \(quiet)")
        let audioTracks = try await result.loadTracks(withMediaType: .audio).count
        check(audioTracks == 1 && other > 0.1, "All audio tracks are mixed into one (\(label))", "\(audioTracks) tracks, \(other)")

        // The export has both picture and sound, so use it to test splitting, and test 4K.
        let both = try await Importer.item(for: output)
        var next = Project()
        next.fps = 25
        next.remember(both)
        let clip = next.newClip(for: both)
        next.insertMain(clip, at: 0)
        try next.splitAudio(clip.id)
        next.update(next.audio[0][0].id) { $0.start = 25 }       // move the sound one second later
        let large = folder.appendingPathComponent("large.mp4")
        try await Exporter().export(next, quality: .uhd, to: large) { _ in }
        let largeAsset = AVURLAsset(url: large)
        let largeSize = try await largeAsset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        check(largeSize == CGSize(width: 3840, height: 2160), "4K size (\(label))", "\(String(describing: largeSize))")
        let before = try await level(largeAsset, from: 2.2, to: 2.8), after = try await level(largeAsset, from: 3.2, to: 3.8)
        check(before < 0.01 && after > 0.1, "Split sound moves on its own (\(label))", "\(before) / \(after)")
    }

    private static func library() {
        let ids = (0..<5).map { _ in UUID() }
        func click(_ i: Int, _ selected: [Int] = [], from anchor: Int? = nil, command: Bool = false, shift: Bool = false) -> Set<Int> {
            Set(LibrarySelection.after(clicking: ids[i], in: ids, selected: Set(selected.map { ids[$0] }), anchor: anchor.map { ids[$0] }, command: command, shift: shift)
                .compactMap { ids.firstIndex(of: $0) })
        }
        check(click(2) == [2] && click(2, [0, 1]) == [2] && click(2, [2]) == [2], "A click in the library selects that file alone")
        check(click(2, [0], command: true) == [0, 2] && click(0, [0, 2], command: true) == [2], "⌘-click adds a file or takes it away")
        check(click(3, [1], from: 1, shift: true) == [1, 2, 3] && click(0, [2], from: 2, shift: true) == [0, 1, 2]
              && click(4, [0], from: 3, command: true, shift: true) == [0, 3, 4] && click(4, shift: true) == [4], "⇧-click selects everything in between")

        let film = MediaItem(name: "a", path: "/a", kind: .video, duration: 75, fps: 25, hasAudio: true), song = MediaItem(name: "b", path: "/b", kind: .audio, duration: 3725),
            photo = MediaItem(name: "c", path: "/c", kind: .picture)
        check(LibraryFilter.allCases.map { filter in [film, song, photo].filter(filter.shows).map(\.name).joined() } == ["abc", "a", "b", "c"], "The library can be filtered")
        var wide = MediaDetails(), tall = MediaDetails(), sound = MediaDetails(), image = MediaDetails()
        wide.size = CGSize(width: 3840, height: 2160); wide.fps = 29.97; wide.audio = "AAC"
        tall.size = CGSize(width: 1080, height: 1920); tall.fps = 30
        sound.channels = 2; sound.audio = "MP3"
        image.size = CGSize(width: 4032, height: 3024)
        let lines = [MediaDetails.summary(film, nil), MediaDetails.summary(film, wide), MediaDetails.summary(film, tall), MediaDetails.summary(song, sound), MediaDetails.summary(photo, image)]
        check(lines == ["1:15", "1:15 · 4K · 29.97 fps", "1:15 · 1080p · 30 fps · no sound", "1:02:05 · Stereo · MP3", "4032 × 3024"], "The list shows the key facts", "\(lines)")

        var project = Project()
        [film, song].forEach { project.remember($0) }
        for _ in 0..<2 { project.insertMain(project.newClip(for: film), at: 0) }
        let twin = MediaItem(name: "a", path: "/a", kind: .video)      // the same file, entered separately
        check(project.uses(of: film) == 2 && project.uses(of: twin) == 2 && project.uses(of: song) == 0, "The Info tab counts how often a file is used")
    }

    private struct GIFFrame {
        var rect: (x: Int, y: Int, width: Int, height: Int)
        var delay: Int                // hundredths of a second
        var disposal = 1              // 1 leaves it for the next frame to draw on, 2 rubs it out
        var colour: (Int, Int) -> UInt8
    }

    /// Writes a GIF by hand, so that partial and see-through frames are exactly as wanted.
    /// Colours: 0 see-through, 1 red, 2 green, 3 blue, 4 black.
    private static func writeGIF(_ url: URL, _ width: Int, _ height: Int, _ frames: [GIFFrame]) throws {
        func short(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        var out: [UInt8] = Array("GIF89a".utf8) + short(width) + short(height) + [0xF7, 0, 0]
        let colours: [[UInt8]] = [[255, 0, 255], [220, 40, 40], [40, 200, 40], [40, 40, 220], [0, 0, 0]]
        for i in 0..<256 { out += i < colours.count ? colours[i] : [0, 0, 0] }
        for frame in frames {
            out += [0x21, 0xF9, 4, UInt8(frame.disposal << 2 | 1)] + short(frame.delay) + [0, 0]
            out += [0x2C] + short(frame.rect.x) + short(frame.rect.y) + short(frame.rect.width) + short(frame.rect.height) + [0, 8]
            // Nine-bit codes, starting afresh often enough that they never need to grow.
            var bits = 0, held = 0, data: [UInt8] = []
            func put(_ code: Int) {
                held |= code << bits; bits += 9
                while bits >= 8 { data.append(UInt8(held & 255)); held >>= 8; bits -= 8 }
            }
            for i in 0..<(frame.rect.width * frame.rect.height) {
                if i % 200 == 0 { put(256) }
                put(Int(frame.colour(i % frame.rect.width, i / frame.rect.width)))
            }
            put(257)
            if bits > 0 { data.append(UInt8(held & 255)) }
            for start in stride(from: 0, to: data.count, by: 255) {
                let piece = data[start..<min(start + 255, data.count)]
                out += [UInt8(piece.count)] + piece
            }
            out.append(0)
        }
        try Data(out + [0x3B]).write(to: url)
    }

    /// When each frame of a video begins, in seconds.
    private static func frameTimes(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
        }
        return times.sorted()
    }

    /// With a model, folder and clipboard of its own, so that nothing of the user's is read or changed.
    @MainActor
    private static func checkPasting(_ folder: URL) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        var models = 0
        func fresh() -> AppModel {
            models += 1
            let model = AppModel(storage: Storage(folder: folder.appendingPathComponent("Support \(models)")), clipboard: clipboard)
            model.showsStart = false
            return model
        }
        func copy(_ urls: URL...) { 
            clipboard.clearContents()
            clipboard.writeObjects(urls.map { url in
                let item = NSPasteboardItem()
                item.setString(url.absoluteString, forType: .fileURL)
                return item
            })
        }
        func copy(_ data: Data, _ type: NSPasteboard.PasteboardType) { clipboard.clearContents(); clipboard.setData(data, forType: type) }
        func names(_ model: AppModel, _ clips: [Clip]) -> [String] { clips.map { model.project.mediaItem($0.mediaID)?.name ?? "?" } }

        let picture = file("poză.png"), other = file("alta.png"), film = file("film.mov"), tone = file("ton.wav"), gif = file("pisică.gif")
        try writePicture(picture)
        try writePicture(other, sideways: true)
        try writeTone(tone, seconds: 2)
        try await Filler.writeVideo(to: film, size: CGSize(width: 320, height: 180), fps: 30, frames: 60) { _ in 90 }
        let whole = (x: 0, y: 0, width: 160, height: 120)
        try writeGIF(gif, 160, 120, [GIFFrame(rect: whole, delay: 50) { _, _ in 1 }, GIFFrame(rect: whole, delay: 50) { _, _ in 2 }])

        var model = fresh()
        copy(picture)
        for turn in 1...3 {
            model.paste()
            await model.pasting?.value
            check(model.project.main.count == turn && model.selected == [model.project.main.last!.id] && model.transport.playhead == model.project.total,
                  "Paste \(turn) selects the new clip and moves the playhead to its end", "\(model.project.main.count) \(model.transport.playhead) of \(model.project.total)")
        }
        check(model.library.count == 1 && model.project.media.count == 1 && Set(model.project.main.map(\.id)).count == 3, "One file pasted three times: three clips, one library entry", "\(model.library.count)")
        let second = model.project.main[1].id
        model.edit { $0.update(second) { $0.fadeIn = 12 } }
        check(model.project.main.filter { $0.fadeIn == 12 }.count == 1, "Each pasted clip has its own settings")
        model.undo()
        model.undo()
        check(model.project.main.count == 2, "Undo removes one pasted clip at a time", "\(model.project.main.count)")

        // At the nearest join, without cutting.
        copy(other)
        model.movePlayhead(to: model.project.main[0].length + 10)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png", "poză.png"] && Set(model.project.main.map(\.length)).count == 1, "A paste goes to the join nearest the playhead and cuts nothing", "\(names(model, model.project.main))")

        // Pressed again and again before the first import is done; the last press is for another file.
        model = fresh()
        copy(film)
        for _ in 1...4 { model.paste() }
        copy(picture)
        model.paste()
        check(model.library.isEmpty && model.pastesWaiting == 5, "All five pastes are asked for before anything is imported")
        await model.pasting?.value
        check(names(model, model.project.main) == Array(repeating: "film.mov", count: 4) + ["poză.png"] && model.library.count == 2 && model.pastesWaiting == 0,
              "Quick pastes give the right clips in order, with one library entry each", "\(names(model, model.project.main)) \(model.library.count)")
        for _ in 1...5 { model.undo() }
        check(model.project.main.isEmpty, "Each quick paste is undone on its own")

        // Several files at once.
        model = fresh()
        copy(picture, tone, other)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png"] && names(model, model.project.audio[0]) == ["ton.wav"] && model.selected.count == 3, "Several files are pasted in order, sound on an audio track")
        model.undo()
        check(model.project.main.count == 1 && model.project.audio[0].count == 1, "Undo takes several files back one by one")

        // A picture that is not a file: the same one as PNG and as TIFF is saved and imported once.
        model = fresh()
        let bitmap = NSBitmapImageRep(data: try Data(contentsOf: picture))!
        copy(bitmap.representation(using: .png, properties: [:])!, .png)
        model.paste()
        model.paste()
        await model.pasting?.value
        copy(bitmap.tiffRepresentation!, .tiff)
        model.paste()
        await model.pasting?.value
        let shelf = model.storage.folder.appendingPathComponent(PastedImage.folderName), saved = (try? manager.contentsOfDirectory(atPath: shelf.path)) ?? []
        let kept = model.library.first.flatMap { NSBitmapImageRep(data: (try? Data(contentsOf: $0.url)) ?? Data()) }
        check(model.project.main.count == 3 && model.library.count == 1 && saved.count == 1 && saved[0].hasSuffix(".png") && kept?.pixelsWide == 300 && kept?.pixelsHigh == 400,
              "A copied picture is saved as one PNG and imported once", "\(model.project.main.count) \(model.library.count) \(saved)")
        let green = kept?.colorAt(x: 150, y: 50)?.usingColorSpace(.sRGB)
        check((green?.greenComponent ?? 0) > 0.7 && (green?.redComponent ?? 1) < 0.25, "The saved picture keeps its colours and is the right way up", "\(String(describing: green))")
        copy(try Data(contentsOf: other), .png)
        model.paste()
        await model.pasting?.value
        check(model.library.count == 2 && Set(model.library.map(\.path)).count == 2, "Another copied picture gets a file of its own")
        // Finder adds a picture of the icon to a copied file.
        let both = NSPasteboardItem()
        both.setString(film.absoluteString, forType: .fileURL)
        both.setData(try Data(contentsOf: other), forType: .png)
        clipboard.clearContents()
        clipboard.writeObjects([both])
        if case .files(let urls)? = Clipboard.read(clipboard) { check(urls.map(\.lastPathComponent) == ["film.mov"], "A copied file comes before the picture of its icon") }
        else { check(false, "A copied file comes before the picture of its icon") }

        // Sound: at the playhead, on the first track that is free there.
        model = fresh()
        copy(picture)
        model.paste()
        await model.pasting?.value
        copy(tone)
        for _ in 1...2 {
            model.movePlayhead(to: 20)
            model.paste()
            await model.pasting?.value
        }
        let audio = model.project.audio, end = audio[1].first?.end ?? 0
        check(audio[0].map(\.start) == [20] && audio[1].map(\.start) == [20] && model.project.main.count == 1 && model.transport.playhead == end && model.library.count == 2,
              "Sound goes at the playhead, on the first free audio track", "\(audio.map { $0.map(\.start) }) \(model.transport.playhead)")
        model.paste()
        await model.pasting?.value
        check(model.project.audio[0].map(\.start) == [20, end], "The next sound follows the one before", "\(model.project.audio.map { $0.map(\.start) })")

        // The newest copy wins, whichever it is.
        model = fresh()
        copy(picture)
        model.paste()
        await model.pasting?.value
        model.copySelection()
        copy(other)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png"], "A file copied after clips is pasted instead of them", "\(names(model, model.project.main))")
        model.select([model.project.main[0].id])
        model.copySelection()
        model.movePlayhead(to: model.project.total)
        model.paste()
        await model.pasting?.value
        check(names(model, model.project.main) == ["poză.png", "alta.png", "poză.png"], "Clips copied after a file are pasted instead of it", "\(names(model, model.project.main))")
        clipboard.clearContents()
        clipboard.setString("text", forType: .string)
        check(Clipboard.read(clipboard) == nil && !Clipboard.offers(clipboard), "Copied text is not something to paste on the timeline")

        // A file that cannot be read.
        try Data("not a film".utf8).write(to: file("stricat.mov"))
        copy(file("stricat.mov"))
        let clips = model.project.main.count
        model.paste()
        await model.pasting?.value
        check(model.errorMessage != nil && model.project.main.count == clips && model.library.count == 2, "A file that cannot be read shows an error and changes nothing", "\(model.errorMessage ?? "no error")")

        // Another project is opened while the file is still being imported, and before a second paste has begun.
        model = fresh()
        copy(film)
        model.paste()
        model.paste()
        while !model.isImporting { await Task.yield() }
        let before = model.libraryNumber
        model.newProject()
        await model.pasting?.value
        check(model.libraryNumber == before + 1 && model.project.isEmpty && model.library.isEmpty && model.pastesWaiting == 0, "A paste is dropped when another project is opened", "\(model.project.main.count) \(model.library.count)")

        // The first real video decides the frame rate.
        model = fresh()
        copy(gif)
        model.paste()
        await model.pasting?.value
        check(model.project.main.count == 1 && model.library.first?.isMovingGIF == true && model.project.fps == 25, "A moving GIF does not choose the frame rate", "\(model.project.fps)")
        let seconds = Double(model.project.total) / Double(model.project.fps)
        copy(film)
        model.paste()
        await model.pasting?.value
        check(model.project.fps == 30 && names(model, model.project.main) == ["pisică.gif", "film.mov"] && abs(Double(model.project.main[0].length) / 30 - seconds) < 0.05,
              "A GIF first, then a 30 fps video: the project is 30 fps", "\(model.project.fps) \(names(model, model.project.main))")
        let films = await model.importFiles([gif, film])
        model = fresh()
        model.addToTimeline([films[0]])
        model.addToTimeline([films[1]])
        check(model.project.fps == 30, "The same when they are added from the library", "\(model.project.fps)")
        model = fresh()
        model.chooseFrameRate(24)
        model.addToTimeline(films)
        check(model.project.fps == 24, "A frame rate chosen by hand stays", "\(model.project.fps)")

        // Only files in the library, nothing on the timeline.
        model = fresh()
        check(!model.hasWork, "An empty project has nothing to save with its files")
        _ = await model.importFiles([picture, tone])
        check(model.project.isEmpty && model.hasWork, "Files in the library are enough for Save with All Files")
        let target = folder.appendingPathComponent("Doar bibliotecă")
        var opened = try model.storage.loadProject(try Collector.collect(model.wholeProject, named: "Doar bibliotecă", into: target, storage: model.storage))
        let shown = opened.takeLibrary()
        check(opened.isEmpty && shown.map(\.name) == ["poză.png", "ton.wav"] && shown.allSatisfy { !$0.isMissing && $0.path.hasPrefix(target.path) }, "A library-only project is saved with all its files", "\(shown.map(\.path))")
    }

    private static func checkGIFs(_ folder: URL) async throws {
        let manager = FileManager.default, store = folder.appendingPathComponent("Converted")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func movies(_ folder: URL) -> [String] { ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != ".DS_Store" } }
        func near(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 12 } }
        let red = [220, 40, 40], green = [40, 200, 40], blue = [40, 40, 220], white = [255, 255, 255]
        let whole = (x: 0, y: 0, width: 160, height: 120)

        // Red with a see-through right half; then only a green square; then a blue one that is rubbed out before the fourth frame.
        let uneven = file("Pisică.gif")
        try writeGIF(uneven, 160, 120, [
            GIFFrame(rect: whole, delay: 5) { x, _ in x < 80 ? 1 : 0 },
            GIFFrame(rect: (100, 20, 40, 40), delay: 20) { _, _ in 2 },
            GIFFrame(rect: (20, 60, 40, 40), delay: 50, disposal: 2) { _, _ in 3 },
            GIFFrame(rect: (150, 110, 10, 10), delay: 40) { _, _ in 4 }])
        let item = try await Importer.item(for: uneven, converted: store)
        check(item.kind == .video && item.name == "Pisică.gif" && item.path.hasPrefix(store.path) && !item.hasAudio && abs(item.duration - 3.45) < 0.005,
              "A moving GIF is imported as a video of whole repeats, at least 3 seconds long", "\(item.kind) \(item.duration)")
        var codec: CMVideoCodecType?
        if let track = try await AVURLAsset(url: item.url).loadTracks(withMediaType: .video).first { codec = try await HEVCCheck.codec(of: track) }
        check(codec == ExportCodec.h264.type, "The video is H.264")
        let wanted = (0..<3).flatMap { turn in [0, 5, 25, 75].map { Double(turn * 115 + $0) / 100 } }, times = try await frameTimes(item.url)
        check(times.count == wanted.count && zip(times, wanted).allSatisfy { abs($0 - $1) < 0.001 }, "Every frame keeps its own time", "\(times)")

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: item.url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // Frame takes the time as a frame number, so at 100 a second it is hundredths of a second.
        let one = try await Frame(generator, 2, fps: 100), two = try await Frame(generator, 15, fps: 100), three = try await Frame(generator, 50, fps: 100),
            four = try await Frame(generator, 90, fps: 100), again = try await Frame(generator, 115 + 50, fps: 100)
        check(near(one.at(0.25, 0.3), red) && near(one.at(0.75, 0.3), white), "White is put behind see-through parts", "\(one.at(0.25, 0.3)) \(one.at(0.75, 0.3))")
        check(near(two.at(0.75, 0.33), green) && near(two.at(0.25, 0.3), red) && near(two.at(0.7, 0.8), white), "Frames that change only a part are completed", "\(two.at(0.75, 0.33)) \(two.at(0.25, 0.3))")
        check(near(three.at(0.25, 0.66), blue) && near(three.at(0.75, 0.33), green) && near(four.at(0.25, 0.66), white) && near(four.at(0.25, 0.2), red) && near(again.at(0.25, 0.66), blue),
              "Parts that are rubbed out show white again, in every repeat", "\(three.at(0.25, 0.66)) \(four.at(0.25, 0.66))")

        // The same through the timeline, which is what is played and exported.
        var project = Project()
        project.fps = 25
        project.remember(item)
        project.insertMain(project.newClip(for: item), at: 0)
        let built = try await preview(project), early = try await Frame(built, 0), later = try await Frame(built, 3), late = try await Frame(built, 12)
        func inside(_ frame: Frame, _ x: Double, _ y: Double) -> [Int] { frame.at(0.125 + x * 0.75, y) }     // 4:3 inside 16:9
        check(project.total == 86 && near(inside(early, 0.75, 0.33), white) && near(inside(later, 0.75, 0.33), green) && near(inside(late, 0.25, 0.66), blue),
              "A moving GIF plays correctly on the timeline", "\(project.total) \(inside(early, 0.75, 0.33)) \(inside(later, 0.75, 0.33)) \(inside(late, 0.25, 0.66))")

        let plain = { (colour: UInt8) in { (_: Int, _: Int) -> UInt8 in colour } }
        try writeGIF(file("fast.gif"), 160, 120, [GIFFrame(rect: whole, delay: 0, colour: plain(1)), GIFFrame(rect: whole, delay: 1, colour: plain(2)), GIFFrame(rect: whole, delay: 2, colour: plain(3))])
        try writeGIF(file("long.gif"), 160, 120, [GIFFrame(rect: whole, delay: 210, colour: plain(1)), GIFFrame(rect: whole, delay: 195, colour: plain(2))])
        try writeGIF(file("three.gif"), 160, 120, [GIFFrame(rect: whole, delay: 150, colour: plain(1)), GIFFrame(rect: whole, delay: 150, colour: plain(2))])
        let fast = try await Importer.item(for: file("fast.gif"), converted: store), long = try await Importer.item(for: file("long.gif"), converted: store),
            three3 = try await Importer.item(for: file("three.gif"), converted: store)
        let fastTimes = try await frameTimes(fast.url).prefix(4), longTimes = try await frameTimes(long.url)
        check(zip(fastTimes, [0, 0.1, 0.2, 0.22]).allSatisfy { abs($0 - $1) < 0.001 } && abs(fast.duration - 3.08) < 0.005, "Frames without a time last as long as in a web browser", "\(Array(fastTimes)) \(fast.duration)")
        check(longTimes == [0, 2.1] && abs(long.duration - 4.05) < 0.005 && abs(three3.duration - 3) < 0.005, "GIFs of 3 seconds or more are not repeated", "\(longTimes) \(long.duration) \(three3.duration)")

        try writeGIF(file("still.gif"), 160, 120, [GIFFrame(rect: whole, delay: 10, colour: plain(1))])
        let count = movies(store).count, still = try await Importer.item(for: file("still.gif"), converted: store), asked = try await Importer.item(for: uneven, asPicture: true, converted: store)
        check(still.kind == .picture && still.path == file("still.gif").path && asked.kind == .picture && movies(store).count == count, "A GIF with one frame stays a picture")

        for (width, height) in [(1, 1), (16, 16), (161, 121), (333, 20)] {
            let small = file("size \(width)x\(height).gif"), all = (x: 0, y: 0, width: width, height: height)
            try writeGIF(small, width, height, [GIFFrame(rect: all, delay: 50, colour: plain(2)), GIFFrame(rect: all, delay: 50, colour: plain(3))])
            let made = try await Importer.item(for: small, converted: store)
            let maker = AVAssetImageGenerator(asset: AVURLAsset(url: made.url)), picture = try await Frame(maker, 10, fps: 100)
            let size = try await SourceCache.shared.info(made.url).size, ratio = Double(size.width / size.height) / (Double(width) / Double(height))
            check(abs(made.duration - 3) < 0.005 && abs(ratio - 1) < 0.02 && [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999)].allSatisfy { near(picture.at($0.0, $0.1), green) },
                  "A GIF of \(width) × \(height) keeps its shape, with clean edges", "\(size) \(picture.at(0.9999, 0.9999))")
        }

        // Converted once, however often it is imported, and even if it has been renamed.
        let before = movies(store).count
        try manager.copyItem(at: uneven, to: Self.file("copie/Pisică.gif", in: folder))
        let second = try await Importer.item(for: Self.file("copie/Pisică.gif", in: folder), converted: store)
        check(second.path == item.path && movies(store).count == before && movies(store).allSatisfy { !$0.hasPrefix(".") }, "The same GIF is converted only once", "\(movies(store))")
        // A damaged video is made again.
        let other = folder.appendingPathComponent("Other")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: other.appendingPathComponent(item.url.lastPathComponent))
        let mended = try await Importer.item(for: uneven, converted: other)
        check(abs(mended.duration - 3.45) < 0.005 && movies(other).count == 1, "A damaged video is made again")

        // Neither saved projects nor Save with All Files need the GIF any more.
        try manager.removeItem(at: uneven)
        let storage = Storage(folder: folder.appendingPathComponent("Support")), saved = folder.appendingPathComponent("Cu GIF.simplecut")
        try storage.saveProject(project, to: saved)
        let opened = try storage.loadProject(saved)
        check(opened == project && opened.media.allSatisfy { !$0.isMissing }, "A saved project keeps its moving GIF without the original")
        let moved = try storage.loadProject(try Collector.collect(project, named: "Cu GIF", into: folder.appendingPathComponent("Cu GIF"), storage: storage))
        try manager.removeItem(at: store)
        let copy = moved.media.first
        let copied = copy != nil ? try await frameTimes(copy!.url).count : 0
        check(copy?.isMissing == false && copy?.path.hasPrefix(folder.appendingPathComponent("Cu GIF/Files").path) == true && copied == 12, "Save with All Files includes the converted video", "\(copy?.path ?? "none")")
    }

    private static func file(_ path: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    private static func marking() {
        var marks = Marks()
        marks.setStart(2); marks.setEnd(5)
        check(marks == Marks(start: 2, end: 5) && marks.length(of: 10) == 3 && marks.length(of: 4) == 2, "Start and end mark a part of a file")
        var early = marks, late = marks
        early.setEnd(1); late.setStart(6)
        check(early == Marks(start: nil, end: 1) && late == Marks(start: 6, end: nil) && Marks().length(of: 10) == 10, "A mark on the wrong side replaces the other one")

        let film = MediaItem(name: "a", path: "/a", kind: .video, duration: 10, fps: 25, hasAudio: true), other = MediaItem(name: "b", path: "/b", kind: .video, duration: 8, fps: 25),
            song = MediaItem(name: "c", path: "/c", kind: .audio, duration: 4), photo = MediaItem(name: "d", path: "/d", kind: .picture)
        var project = Project()
        project.fps = 25
        [film, other, song, photo].forEach { project.remember($0) }
        let part = project.newClip(for: other, marks: marks), tail = project.newClip(for: other, marks: Marks(start: 7, end: 20)), whole = project.newClip(for: other, marks: nil)
        check(part.sourceStart == 2 && part.length == 75 && tail.length == 25 && whole.length == 200 && whole.sourceStart == 0
              && project.newClip(for: photo, marks: marks).length == 100,
              "Only the marked part becomes a clip", "\(part.length) \(tail.length)")

        // film 0–250 with one title over each half; the marked part goes in at 100.
        project.insertMain(project.newClip(for: film), at: 0)
        var left = project.newTitle(.centre), right = project.newTitle(.centre)
        left.length = 20; right.length = 20
        project.insertFree(left, near: 40, on: .titles); project.insertFree(right, near: 150, on: .titles)
        var inserted = project
        let end = inserted.insertMain([part], cuttingAt: 100)
        inserted.tidy(); inserted.follow(from: project)
        let clips = inserted.clips(on: .main)
        check(end == 175 && clips.map(\.start) == [0, 100, 175] && clips.map(\.length) == [100, 75, 150] && clips[1].id == part.id && clips[2].sourceStart == 4,
              "Inserting cuts the clip at the playhead", "\(end) \(clips.map(\.start)) \(clips.map(\.length))")
        check(inserted.clip(left.id)?.start == 40 && inserted.clip(right.id)?.start == 225, "Titles stay with their part of the picture",
              "\(inserted.clip(left.id)?.start ?? -1) \(inserted.clip(right.id)?.start ?? -1)")
        var atEnd = project, atStart = project
        check(atEnd.insertMain([part], cuttingAt: 400) == 325 && atEnd.main.last?.id == part.id && atStart.insertMain([part], cuttingAt: 0) == 75 && atStart.main.count == 2
              && atStart.main[0].id == part.id, "At either end nothing is cut")
        var joined = project
        joined.insertMain(joined.newClip(for: other), at: 1)
        joined.apply(.dissolve, to: joined.main[0].id, frames: 20)
        let count = joined.main.count
        _ = joined.insertMain([part], cuttingAt: 240)
        check(joined.main.count == count + 1 && joined.main[1].id == part.id, "Inside a transition it goes to the join")

        var music = project
        check(music.freeAudioTrack(at: 0, length: 100) == .audio(0), "Sound goes on the first free track")
        music.insertFree(music.newClip(for: song), near: 50, on: .audio(0))
        check(music.freeAudioTrack(at: 100, length: 100) == .audio(1) && music.freeAudioTrack(at: 150, length: 100) == .audio(0), "Sound avoids a track that is taken")
    }

    private static func checkDetails(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try await Filler.writeVideo(to: file("phone.mov"), size: CGSize(width: 1280, height: 720), fps: 30, frames: 15,
                                    transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 720, ty: 0)) { _ in 90 }
        try writeTone(file("tone.wav"), seconds: 1)
        try writePicture(file("tall.png"))
        let phone = await MediaDetails.read(file("phone.mov"), kind: .video), tone = await MediaDetails.read(file("tone.wav"), kind: .audio),
            picture = await MediaDetails.read(file("tall.png"), kind: .picture), none = await MediaDetails.read(file("no.mov"), kind: .video)
        check(phone?.size == CGSize(width: 720, height: 1280) && phone?.isTurned == true && phone?.video == "H.264" && phone?.audio == nil
              && abs((phone?.fps ?? 0) - 30) < 0.5 && phone?.isHDR == false && (phone?.bytes ?? 0) > 0, "Details of a video filmed upright", "\(String(describing: phone))")
        check(tone?.channels == 1 && tone?.sampleRate == 44_100 && tone?.audio == "Uncompressed", "Details of a sound", "\(String(describing: tone))")
        let real = Renderer.shared.picture(file("tall.png"), maxPixels: 5000)?.bitmap
        check(picture?.size == CGSize(width: real?.width ?? 0, height: real?.height ?? 0) && picture?.type != nil && none == nil, "Details of a picture, and none for a missing file",
              "\(String(describing: picture))")
    }

    private static func choosingFormats() {
        let all = HEVCSupport(hd: .hardware, uhd: .processor), small = HEVCSupport(hd: .processor, uhd: .none), none = HEVCSupport()
        check(all.usable(.hevc, .hd) == .hevc && all.usable(.hevc, .uhd) == .hevc && all.usable(.h264, .hd) == .h264,
              "HEVC is used when it is chosen and works")
        check(ExportEstimate(bytes: 20_000_000, seconds: 5, most: 75_000_000).text.contains(" to ") && !ExportEstimate(bytes: 20_000_000, seconds: 5).text.contains(" to "),
              "The size estimate shows a range when it is unsure")
        check(small.usable(.hevc, .hd) == .hevc && small.usable(.hevc, .uhd) == .h264 && none.usable(.hevc, .hd) == .h264,
              "H.264 is used where HEVC does not work")
    }

    /// Every format and size: the right codec, size, length, picture and sound.
    private static func checkFormats(_ folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let begun = Date(), support = await HEVCCheck.runSeparately()
        for quality in ExportQuality.allCases {
            switch support.result(quality) {
            case .hardware: print("  INFO  HEVC in \(quality.label) works, and this Mac has hardware for it.")
            case .processor: print("  INFO  HEVC in \(quality.label) works, but without hardware for it, so it is slow.")
            case .none: print("  INFO  HEVC in \(quality.label) does not work on this Mac, so only H.264 is offered.")
            }
        }
        print(String(format: "  INFO  Trying HEVC took %.1f seconds. This happens once.", Date().timeIntervalSince(begun)))

        // Two seconds that get lighter, with sound in the second half only.
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 50) { UInt8(40 + $0 * 3) }
        try writeTone(file("tone.wav"), seconds: 1)
        let film = try await Importer.item(for: file("ramp.mov")), tone = try await Importer.item(for: file("tone.wav"))
        var project = Project()
        project.fps = 25
        project.remember(film); project.remember(tone)
        project.insertMain(project.newClip(for: film), at: 0)
        project.insertFree(project.newClip(for: tone), near: 25, on: .audio(0))
        let shapes: [(FrameShape, ExportQuality)] = [(.landscape, .hd), (.landscape, .uhd), (.portrait, .hd), (.square, .hd)]
        for codec in ExportCodec.allCases {
            for (shape, quality) in shapes where codec == .h264 || support.result(quality) != .none {
                project.shape = shape
                project.main[0].fills = true
                let name = "\(codec.label), \(quality.label), \(shape.label)", output = file("\(codec.rawValue)-\(shape.rawValue)-\(quality.rawValue).mp4")
                let begun = Date()
                try await Exporter().export(project, quality: quality, codec: codec, to: output) { _ in }
                let time = Date().timeIntervalSince(begun), asset = AVURLAsset(url: output)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { check(false, "\(name): there is a picture"); continue }
                let found = try await HEVCCheck.codec(of: track), size = try await track.load(.naturalSize)
                check(found == codec.type, "\(name): the right codec", "\(String(describing: found))")
                check(size == quality.size(shape), "\(name): the right size", "\(size)")
                let length = try await asset.load(.duration).seconds, picture = try await track.load(.timeRange).duration.seconds
                check(abs(length - 2) < 0.05 && abs(picture - 2) < 0.05, "\(name): the right length", "\(length) \(picture)")
                let generator = AVAssetImageGenerator(asset: asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                var shades: [Int] = []
                for frame in [5, 25, 45] { shades.append(try await Frame(generator, frame).at(0.5, 0.5)[0]) }
                check(zip(shades, [55, 115, 175]).allSatisfy { abs($0 - $1) <= 6 }, "\(name): the right picture at the right time", "\(shades)")
                let sounds = try await asset.loadTracks(withMediaType: .audio).count
                let quiet = try await level(asset, from: 0.1, to: 0.8), loud = try await level(asset, from: 1.2, to: 1.8)
                check(sounds == 1 && quiet < 0.01 && loud > 0.1, "\(name): the sound is in the right place", "\(sounds) \(quiet) \(loud)")
                if shape == .landscape { print(String(format: "  INFO  %@ %@: 2 seconds took %.1f seconds.", codec.label, quality.label, time)) }
            }
        }
        project.shape = .landscape
        if FastExport.suits(.hevc) { try await checkFastExport(project, folder) }
        else { print("  INFO  Fast HEVC is only for Apple silicon, so the usual exporter is used here.") }
        // Dark greys once came out nearly black on an older Mac, so HEVC is checked for that too.
        guard support.hd != .none else { return }
        let wanted = ColourCheck.greys.map(Int.init)
        for labelled in [true, false] {
            let source = file("greys-\(labelled).mov")
            try await ColourCheck.write(source, labelled: labelled)
            let made = try await ColourCheck.export(source, codec: .hevc, to: file("greys-\(labelled).mp4"))
            check(zip(made.greys, wanted).allSatisfy { abs($0 - $1) <= 8 } && made.label == AVVideoTransferFunction_ITU_R_709_2,
                  "HEVC keeps greys right, video \(labelled ? "with" : "without") a colour label", "\(made)")
        }
    }

    /// The fast route must match the usual one, stop when told to, and step aside when it fails.
    private static func checkFastExport(_ project: Project, _ folder: URL) async throws {
        func shades(_ url: URL) async throws -> [Int] {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var found: [Int] = []
            for frame in [0, 1, 24, 25, 48, 49] { found.append(try await Frame(generator, frame).at(0.5, 0.5)[0]) }
            return found
        }
        let quick = folder.appendingPathComponent("quick.mp4"), usual = folder.appendingPathComponent("usual.mp4")
        final class Steps: @unchecked Sendable { let lock = NSLock(); var all: [Double] = [] }
        let steps = Steps()
        try await Exporter().export(project, quality: .hd, codec: .hevc, to: quick) { value in steps.lock.withLock { steps.all.append(value) } }
        check(steps.all.count > 10 && steps.all == steps.all.sorted() && (steps.all.last ?? 0) > 0.9 && (steps.all.last ?? 2) <= 1,
              "Fast HEVC reports its progress", "\(steps.all.count) steps, last \(steps.all.last ?? -1)")
        try await Exporter().export(project, quality: .hd, codec: .hevc, allowsFast: false, to: usual) { _ in }
        let one = try await shades(quick), other = try await shades(usual)
        check(zip(one, other).allSatisfy { abs($0 - $1) <= 3 }, "Fast HEVC has the same picture on the same frames", "\(one) \(other)")

        // Cancelled at once and part of the way through; an existing file must survive.
        let kept = folder.appendingPathComponent("kept.mp4")
        try Data("old".utf8).write(to: kept)
        for wait in [0, 60_000_000] as [UInt64] {
            let job = Exporter()
            let running = Task { try await job.export(project, quality: .uhd, codec: .hevc, to: kept) { _ in } }
            try await Task.sleep(nanoseconds: wait)
            job.cancel()
            var stopped = false
            do { try await running.value } catch is CancellationError { stopped = true }
            check(stopped && (try? Data(contentsOf: kept)) == Data("old".utf8), "Cancelling fast HEVC leaves the old file alone (after \(wait / 1_000_000) ms)")
        }
        FastExport.breaks = true
        defer { FastExport.breaks = false }
        let saved = folder.appendingPathComponent("saved.mp4")
        try await Exporter().export(project, quality: .hd, codec: .hevc, to: saved) { _ in }
        let rescued = try await shades(saved)
        check(zip(rescued, other).allSatisfy { abs($0 - $1) <= 3 }, "The usual exporter takes over if fast HEVC fails", "\(rescued)")
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".SimpleCut") }
        check(left.isEmpty, "No unfinished files are left behind", "\(left)")
    }

    private static func checkEffects(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // 0–25 white film fading in for 10 frames, 25–50 the same film fading out for 10; loud sound with fades; a title.
        let film = folder.appendingPathComponent("white.mov"), tone = folder.appendingPathComponent("long.wav")
        try await Filler.writeVideo(to: film, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { _ in 200 }
        try writeTone(tone, seconds: 2)
        var project = Project()
        project.fps = 25
        let picture = try await Importer.item(for: film), sound = try await Importer.item(for: tone)
        project.remember(picture); project.remember(sound)
        let clip = project.newClip(for: picture), music = project.newClip(for: sound)
        project.insertMain(clip, at: 0)
        let right = project.cut(clip.id, at: 25)!
        project.apply(.fadeFromBlack, to: clip.id, frames: 10)
        project.apply(.fadeToBlack, to: right, frames: 10)
        project.insertFree(music, near: 0, on: .audio(0))
        project.apply(.soundFadeIn, to: music.id, frames: 20)
        project.apply(.soundFadeOut, to: music.id, frames: 20)
        var title = project.newTitle(.bottom)
        title.length = 10
        title.fadeIn = 0
        title.fadeOut = 0
        title.title = Title(text: "ȘȚĂÎ", position: .bottom, colour: .black, size: 0.15)
        project.insertFree(title, near: 20, on: .titles)

        let output = folder.appendingPathComponent("effects.mp4")
        try await Exporter().export(project, quality: .hd, to: output) { _ in }
        let result = AVURLAsset(url: output)
        let generator = AVAssetImageGenerator(asset: result)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        /// Lowest and highest brightness within part of a frame; y is measured from the top.
        func range(_ frame: Int, y: ClosedRange<Double>) async throws -> ClosedRange<Int> {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: 50)).image
            let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            var low = 255, high = 0
            for line in stride(from: Int(y.lowerBound * Double(image.height)), to: Int(y.upperBound * Double(image.height)), by: 3) {
                for x in stride(from: 100, to: image.width - 100, by: 3) {
                    let value = Int(data[line * bitmap.bytesPerRow + x * 4])
                    low = min(low, value); high = max(high, value)
                }
            }
            return low...high
        }
        let middle = 0.4...0.6
        let levels = [try await range(0, y: middle), try await range(5, y: middle), try await range(15, y: middle),
                      try await range(44, y: middle), try await range(49, y: middle)].map(\.upperBound)
        check(zip(levels, [0, 100, 200, 100, 0]).allSatisfy { abs($0 - $1) <= 8 }, "Fade from and to black (\(label))", "\(levels)")
        let shown = try await range(24, y: 0.7...0.95), above = try await range(24, y: 0.05...0.6), after = try await range(33, y: 0.7...0.95)
        check(shown.lowerBound < 40 && above.lowerBound > 185 && after.lowerBound > 185, "Title appears in its place and time (\(label))",
              "\(shown) \(above) \(after)")
        let start = try await level(result, from: 0.0, to: 0.1), full = try await level(result, from: 0.9, to: 1.1),
            half = try await level(result, from: 0.35, to: 0.45), end = try await level(result, from: 1.9, to: 2.0)
        check(start < full * 0.2 && end < full * 0.2 && half > full * 0.35 && half < full * 0.65 && full > 0.1,
              "Sound fades in and out (\(label))", "\(start) \(half) \(full) \(end)")
    }

    /// Reads colours out of a frame; x and y are shares measured from the top left.
    private struct Frame {
        let bitmap: CGContext
        init(_ generator: AVAssetImageGenerator, _ frame: Int, fps: Int = 25) async throws {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: CMTimeScale(fps * 2))).image
            bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        func at(_ x: Double, _ y: Double) -> [Int] {
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let start = min(bitmap.height - 1, Int(y * Double(bitmap.height))) * bitmap.bytesPerRow + min(bitmap.width - 1, Int(x * Double(bitmap.width))) * 4
            return (0..<3).map { Int(data[start + $0]) }
        }
    }

    private static func preview(_ project: Project) async throws -> AVAssetImageGenerator {
        let built = try await Builder.build(project, size: project.shape.previewSize, highQuality: false)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    private static func checkTransitions(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let full = CGSize(width: 1920, height: 1080)
        try await Filler.writeVideo(to: file("light.mov"), size: full, fps: 25, frames: 60) { _ in 200 }
        try await Filler.writeVideo(to: file("dark.mov"), size: full, fps: 25, frames: 60) { _ in 80 }
        try writePicture(file("tall.png"))
        try writePicture(file("wide.png"), sideways: true)
        try writeTone(file("tone.wav"), seconds: 2)
        var project = Project()
        project.fps = 25
        var items: [MediaItem] = []
        for name in ["light.mov", "dark.mov", "tall.png", "wide.png", "tone.wav"] { items.append(try await Importer.item(for: file(name))) }
        items.forEach { project.remember($0) }

        // Light 0–60, dark 40–100, with a 20-frame transition over 40–60.
        var pair = project
        pair.insertMain(pair.newClip(for: items[0]), at: 0)
        pair.insertMain(pair.newClip(for: items[1]), at: 1)
        let first = pair.main[0].id
        func transition(_ effect: Effect, at frame: Int) async throws -> Frame {
            var changed = pair
            changed.apply(effect, to: first, frames: 20)
            return try await Frame(try await preview(changed), frame)
        }
        func close(_ found: Int, _ wanted: Int) -> Bool { abs(found - wanted) <= 6 }
        // Frame 49 is 10/21 of the way through.
        let before = try await transition(.dissolve, at: 39).at(0.5, 0.5)[0], middle = try await transition(.dissolve, at: 49).at(0.5, 0.5)[0],
            after = try await transition(.dissolve, at: 60).at(0.5, 0.5)[0]
        check(close(before, 200) && close(middle, 143) && close(after, 80), "Cross-dissolve (\(label))", "\(before) \(middle) \(after)")
        for (effect, new, old) in [(Effect.fromLeft, (0.1, 0.5), (0.9, 0.5)), (.fromRight, (0.9, 0.5), (0.1, 0.5)),
                                   (.fromTop, (0.5, 0.1), (0.5, 0.9)), (.fromBottom, (0.5, 0.9), (0.5, 0.1))] {
            let frame = try await transition(effect, at: 49)
            // No dark gap may show where the two clips meet.
            let line = stride(from: 0.01, to: 1, by: 0.002).map { effect == .fromLeft || effect == .fromRight ? frame.at($0, 0.5)[0] : frame.at(0.5, $0)[0] }
            check(close(frame.at(new.0, new.1)[0], 80) && close(frame.at(old.0, old.1)[0], 200) && line.allSatisfy { $0 > 70 },
                  "Slide \(effect.label.lowercased()) (\(label))", "\(frame.at(new.0, new.1)) \(frame.at(old.0, old.1)) \(line.min() ?? 0)")
        }

        // Bounces: part of the way down at frame 43, risen again at 49, at rest from 60. "Far" is the side it moves towards.
        for (effect, far, near) in [(Effect.bounceTop, (0.5, 0.95), (0.5, 0.1)), (.bounceLeft, (0.95, 0.5), (0.1, 0.5)), (.bounceRight, (0.05, 0.5), (0.9, 0.5))] {
            let falling = try await transition(effect, at: 43), risen = try await transition(effect, at: 49), still = try await transition(effect, at: 60)
            check(close(falling.at(near.0, near.1)[0], 80) && close(falling.at(0.5, 0.5)[0], 200) && close(risen.at(0.5, 0.5)[0], 80)
                  && close(risen.at(far.0, far.1)[0], 200) && close(still.at(far.0, far.1)[0], 80),
                  "\(effect.label) (\(label))", "\(falling.at(near.0, near.1)) \(falling.at(0.5, 0.5)) \(risen.at(0.5, 0.5)) \(risen.at(far.0, far.1))")
        }
        // Each other one at frame 49: a place that shows the new clip, and one that still shows the old.
        for (effect, new, old) in [(Effect.circle, (0.7, 0.5), (0.8, 0.5)), (.wipeLeft, (0.4, 0.5), (0.53, 0.5)), (.wipeRight, (0.6, 0.5), (0.47, 0.5))] {
            let frame = try await transition(effect, at: 49)
            // Every pixel of many rows. A thin dark rim is only a little darker than the new clip, so the limit is tight.
            let line = stride(from: 200, to: 900, by: 13).flatMap { row in
                (0..<1920).map { frame.at((Double($0) + 0.5) / 1920, (Double(row) + 0.5) / 1080)[0] }
            }
            check(close(frame.at(new.0, new.1)[0], 80) && close(frame.at(old.0, old.1)[0], 200) && line.allSatisfy { $0 >= 77 },
                  "\(effect.label) (\(label))", "\(frame.at(new.0, new.1)) \(frame.at(old.0, old.1)) \(line.min() ?? 0)")
        }
        var zoomed: [[Int]] = []
        for number in [43, 48, 50, 58] {
            let frame = try await transition(.zoomThrough, at: number)
            zoomed.append([(0.5, 0.5), (0.001, 0.001), (0.999, 0.999)].map { frame.at($0.0, $0.1)[0] })
        }
        check(zoomed[0].allSatisfy { close($0, 200) } && zoomed[3].allSatisfy { close($0, 80) } && zoomed.joined().allSatisfy { $0 > 70 && $0 < 210 }
              && zoomed[1][0] > zoomed[2][0], "Zoom always fills the frame (\(label))", "\(zoomed)")
        // A tall picture has black at its sides, and the old clip must not show through there.
        var tall = project
        tall.insertMain(tall.newClip(for: items[0]), at: 0)
        tall.insertMain(tall.newClip(for: items[2]), at: 1)
        for effect in Effect.bounces + Effect.reveals {
            tall.apply(effect, to: tall.main[0].id, frames: 20)
            let frame = try await Frame(try await preview(tall), 58)
            check(frame.at(0.1, 0.3).max()! < 12 && frame.at(0.9, 0.3).max()! < 12 && frame.at(0.5, 0.3).max()! > 120,
                  "\(effect.label) brings its own black bars (\(label))", "\(frame.at(0.1, 0.3)) \(frame.at(0.9, 0.3))")
        }
        // Speed, with real frames of both films in every picture.
        var slowest = (rate: Double.infinity, name: "")
        for effect in [Effect.bounceTop, .circle, .wipeLeft, .zoomThrough] {
            var changed = pair
            changed.apply(effect, to: first, frames: 20)
            let built = try await Builder.build(changed, size: full, highQuality: false)
            let reader = try AVAssetReader(asset: built.composition)
            reader.timeRange = CMTimeRange(start: CMTime(value: 40, timescale: 25), duration: CMTime(value: 20, timescale: 25))
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
            output.videoComposition = built.videoComposition
            reader.add(output)
            guard reader.startReading(), output.copyNextSampleBuffer() != nil else { throw reader.error ?? SimpleCutError("Nothing could be read.") }
            let begun = Date()
            var count = 0
            while output.copyNextSampleBuffer() != nil { count += 1 }
            let rate = Double(count) / Date().timeIntervalSince(begun)
            if rate < slowest.rate { slowest = (rate, effect.label) }
        }
        print(String(format: "  INFO  Slowest new transition: %@, %.0f frames a second (%@). 25 or more plays smoothly.", slowest.name, slowest.rate, label))

        // Pictures: green then blue, from top to bottom (tall) or left to right (wide).
        for movement in Movement.allCases {
            var fills = true, ends: [[Int]] = []
            for item in [items[2], items[3]] {
                var moving = project
                var clip = moving.newClip(for: item)
                clip.length = 30
                clip.movement = movement
                moving.insertMain(clip, at: 0)
                let generator = try await preview(moving)
                for number in [0, 15, 29] {
                    let frame = try await Frame(generator, number)
                    for (x, y) in [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999), (0.5, 0.0), (0.0, 0.5)] where frame.at(x, y).max()! < 120 { fills = false }
                    if number != 15 { ends.append(frame.at(0.5, 0.5)) }
                }
            }
            // ends: tall first, tall last, wide first, wide last.
            func green(_ i: Int) -> Bool { ends[i][1] > ends[i][2] }
            var right = true
            switch movement {
            case .up: right = green(0) && !green(1)
            case .down: right = !green(0) && green(1)
            case .left: right = green(2) && !green(3)
            case .right: right = !green(2) && green(3)
            case .zoomIn, .zoomOut: break
            }
            check(fills && right, "\(movement.label) fills the frame (\(label))", "fills \(fills), \(ends)")
        }

        // Keep only the blue lower half of the tall picture, in the shape of the frame.
        var cropped = project
        var clip = cropped.newClip(for: items[2])
        clip.crop = Crop(x: 0, y: 0.55, width: 1, height: 0.421875)
        cropped.insertMain(clip, at: 0)
        let kept = try await Frame(try await preview(cropped), 5)
        check([(0.01, 0.02), (0.99, 0.02), (0.5, 0.5), (0.01, 0.98), (0.99, 0.98)].allSatisfy { kept.at($0.0, $0.1)[2] > 150 && kept.at($0.0, $0.1)[1] < 90 },
              "Crop shows only the chosen part (\(label))", "\(kept.at(0.5, 0.02)) \(kept.at(0.01, 0.5))")

        // A slide on an extra clip, and sound crossfading between two clips that both have it.
        var sliding = project
        var extra = sliding.newClip(for: items[0])
        extra.slideIn = Slide(edge: .left, frames: 20)
        sliding.insertFree(extra, near: 0, on: .extra)
        let entering = try await Frame(try await preview(sliding), 9)
        check(close(entering.at(0.1, 0.5)[0], 200) && entering.at(0.9, 0.5)[0] < 8, "Slide in on extra video (\(label))")

        var sounding = pair
        sounding.apply(.dissolve, to: first, frames: 20)
        sounding.insertFree(sounding.newClip(for: items[4]), near: 0, on: .audio(0))
        let joined = file("joined.mp4")
        try await Exporter().export(sounding, quality: .hd, to: joined) { _ in }
        let both = try await Importer.item(for: joined)
        var speech = Project()
        speech.fps = 25
        speech.remember(both)
        for i in 0..<2 {
            var part = speech.newClip(for: both)
            part.length = 50
            speech.insertMain(part, at: i)
        }
        let plain = speech
        speech.apply(.dissolve, to: speech.main[0].id, frames: 25)
        let output = file("speech.mp4")
        try await Exporter().export(speech, quality: .hd, to: output) { _ in }
        let asset = AVURLAsset(url: output)
        let alone = try await level(asset, from: 0.3, to: 0.7), start = try await level(asset, from: 1.0, to: 1.06), end = try await level(asset, from: 2.3, to: 2.7)
        let length = try await asset.load(.duration).seconds, tracks = try await asset.loadTracks(withMediaType: .audio).count
        check(plain.total == 100 && abs(length - 3) < 0.1 && tracks == 1 && alone > 0.1 && abs(start - alone) < alone * 0.2 && abs(end - alone) < alone * 0.2,
              "Transition exports with its sound (\(label))", "\(length) \(tracks) \(alone) \(start) \(end)")

        // A fade in straight after another sound must start silent.
        var fading = project
        var one = fading.newClip(for: items[4]), two = one
        one.length = 25
        two.id = UUID()
        two.length = 50
        two.soundFadeIn = 25
        fading.insertFree(one, near: 0, on: .audio(0))
        fading.insertFree(two, near: 25, on: .audio(0))
        let faded = file("faded.mp4")
        try await Exporter().export(fading, quality: .hd, to: faded) { _ in }
        let loud = try await level(AVURLAsset(url: faded), from: 0.3, to: 0.7), quiet = try await level(AVURLAsset(url: faded), from: 1.02, to: 1.08)
        check(loud > 0.1 && quiet < loud * 0.15, "No click where a sound fades in (\(label))", "\(loud) \(quiet)")

        let wave = try await Waveform.measure(joined)
        check(wave.peak(from: 0.5, to: 1) > 0.4 && wave.peak(from: 0.5, to: 1) < 0.6 && wave.peak(from: 2.5, to: 3.5) < 0.05,
              "Waveform matches the sound (\(label))", "\(wave.peak(from: 0.5, to: 1)) \(wave.peak(from: 2.5, to: 3.5))")

        // How quickly two 1080p clips can be dissolved for the preview; 25 a second or more plays smoothly.
        var speed = pair
        speed.apply(.dissolve, to: first, frames: 50)
        let built = try await Builder.build(speed, size: CGSize(width: 1280, height: 720), highQuality: false)
        let reader = try AVAssetReader(asset: built.composition)
        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
        frames.videoComposition = built.videoComposition
        reader.add(frames)
        let begun = Date()
        reader.startReading()
        var count = 0
        while frames.copyNextSampleBuffer() != nil { count += 1 }
        print(String(format: "  INFO  Dissolving two 1080p clips: %.0f frames a second (%@). 25 or more plays smoothly.",
                     Double(count) / Date().timeIntervalSince(begun), label))
    }

    private static func checkShapes(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let film = folder.appendingPathComponent("film.mov"), photo = folder.appendingPathComponent("tall.png")
        // Dark for two seconds, then light, so a thumbnail from the wrong moment is obvious.
        try await Filler.writeVideo(to: film, size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { $0 < 50 ? 60 : 200 }
        try writePicture(photo)
        let video = try await Importer.item(for: film)
        for shape in FrameShape.allCases {
            var project = Project()
            project.fps = 25
            project.shape = shape
            project.remember(video)
            var clip = project.newClip(for: video)
            clip.length = 10
            clip.sourceStart = 2
            project.insertMain(clip, at: 0)
            let fitted = try await Frame(try await preview(project), 4)
            project.main[0].fills = true
            let filled = try await Frame(try await preview(project), 4)
            let bars = shape == .landscape ? 200 : 0
            check(abs(fitted.at(0.5, 0.03)[0] - bars) <= 6 && abs(fitted.at(0.5, 0.5)[0] - 200) <= 6
                  && [(0.0, 0.0), (0.9999, 0.0), (0.0, 0.9999), (0.9999, 0.9999)].allSatisfy { filled.at($0.0, $0.1)[0] > 190 },
                  "\(shape.label) fits and fills (\(label))", "\(fitted.at(0.5, 0.03)) \(filled.at(0, 0))")
            for quality in ExportQuality.allCases {
                let output = folder.appendingPathComponent("\(shape.rawValue)-\(quality.rawValue).mp4")
                try await Exporter().export(project, quality: quality, to: output) { _ in }
                let asset = AVURLAsset(url: output)
                let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                let frame = try await Frame(generator, 4)
                check(size == quality.size(shape) && [(0.01, 0.01), (0.99, 0.99), (0.5, 0.5)].allSatisfy { abs(frame.at($0.0, $0.1)[0] - 200) <= 8 },
                      "\(shape.label) exports in \(quality.label) (\(label))", "\(String(describing: size)) \(frame.at(0.01, 0.01))")
            }
        }

        let dark = await Thumbnail.make(film, kind: .video, seconds: 0.5, tolerance: 0.125), light = await Thumbnail.make(film, kind: .video, seconds: 3, tolerance: 0.125),
            tall = await Thumbnail.make(photo, kind: .picture, seconds: 0, tolerance: 0), none = await Thumbnail.make(folder.appendingPathComponent("no.mov"), kind: .video, seconds: 0, tolerance: 1)
        func shade(_ image: CGImage?) -> Int {
            guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return -1 }
            return Int(bytes[image.height / 2 * image.bytesPerRow + image.width / 2 * 4])
        }
        check(abs(shade(dark) - 60) <= 8 && abs(shade(light) - 200) <= 8 && (light?.height ?? 999) <= ThumbnailStore.height
              && (tall?.height ?? 0) > (tall?.width ?? 0) && none == nil, "Thumbnails show the right moment (\(label))", "\(shade(dark)) \(shade(light))")
        let begun = Date()
        for second in 0..<8 { _ = await Thumbnail.make(film, kind: .video, seconds: Double(second) * 0.5, tolerance: 0.125) }
        print(String(format: "  INFO  Making a thumbnail takes %.0f thousandths of a second (%@).", Date().timeIntervalSince(begun) / 8 * 1000, label))
    }

    private static func checkAdjustments(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 4) }
        try await Filler.writeVideo(to: file("grey.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { _ in 100 }
        try writePicture(file("tall.png"))
        try writeTone(file("music.wav"), seconds: 4)
        try writeTone(file("voice.wav"), seconds: 1)
        var base = Project()
        base.fps = 25
        var items: [String: MediaItem] = [:]
        for name in ["ramp.mov", "grey.mov", "tall.png", "music.wav", "voice.wav"] {
            let item = try await Importer.item(for: file(name))
            items[name] = item
            base.remember(item)
        }
        func alone(_ name: String, _ change: (inout Clip) -> Void) async throws -> AVAssetImageGenerator {
            var project = base
            var clip = project.newClip(for: items[name]!)
            change(&clip)
            project.insertMain(clip, at: 0)
            return try await preview(project)
        }
        func close(_ a: Int, _ b: Int, _ by: Int = 6) -> Bool { abs(a - b) <= by }

        // Twice as fast: frame 10 of the timeline is frame 20 or 21 of the file. Half speed: frame 30 is frame 15.
        let fast = try await Frame(try await alone("ramp.mov") { $0.speed = 2; $0.length = 25 }, 10).at(0.5, 0.5)[0]
        let slow = try await Frame(try await alone("ramp.mov") { $0.speed = 0.5; $0.length = 100 }, 30).at(0.5, 0.5)[0]
        check(close(fast, 102, 5) && close(slow, 80, 5), "Speed shows the right moment (\(label))", "\(fast) \(slow)")

        // Grey 100 of 255: +50% brightness adds 51, +50% contrast moves it from 100 to 86.
        let bright = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(brightness: 0.5) }, 5).at(0.5, 0.5)
        let hard = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(contrast: 0.5) }, 5).at(0.5, 0.5)
        let warm = try await Frame(try await alone("grey.mov") { $0.adjustment = Adjustment(warmth: 1) }, 5).at(0.5, 0.5)
        let plainGreen = try await Frame(try await alone("tall.png") { _ in }, 5).at(0.5, 0.25)
        let noColour = try await Frame(try await alone("tall.png") { $0.adjustment = Adjustment(colour: -1) }, 5).at(0.5, 0.25)
        check(close(bright[0], 151) && close(hard[0], 86) && warm[0] > warm[1] + 15 && warm[1] > warm[2] + 15,
              "Brightness, contrast and warmth (\(label))", "\(bright) \(hard) \(warm)")
        check(plainGreen[1] > plainGreen[0] + 80 && close(noColour[0], noColour[1]) && close(noColour[1], noColour[2]) && close(noColour[0], 153, 10),
              "Colour can be removed (\(label))", "\(plainGreen) \(noColour)")

        // Green on top; a quarter turn clockwise puts it on the right.
        let turned = try await Frame(try await alone("tall.png") { $0.turns = 1 }, 5)
        check(turned.at(0.6, 0.5)[1] > 120 && turned.at(0.4, 0.5)[2] > 120, "Rotate (\(label))", "\(turned.at(0.4, 0.5)) \(turned.at(0.6, 0.5))")

        // The green half of the picture vanishes and shows the grey video below; the blue half stays.
        var keyed = base
        keyed.insertMain(keyed.newClip(for: items["grey.mov"]!), at: 0)
        var actor = keyed.newClip(for: items["tall.png"]!)
        actor.greenScreen = .greenDefault
        keyed.insertFree(actor, near: 0, on: .extra)
        let screen = try await Frame(try await preview(keyed), 5)
        let gone = screen.at(0.5, 0.25), kept = screen.at(0.5, 0.75)
        check(close(gone[0], 100) && close(gone[1], 100) && kept[2] > 180 && kept[1] < 60, "Green screen (\(label))", "\(gone) \(kept)")

        // Music for 4 seconds, a voice from 1.5 to 2.5.
        var mix = base
        var music = mix.newClip(for: items["music.wav"]!)
        music.lowers = true
        mix.insertFree(music, near: 0, on: .audio(0))
        var quiet = mix
        mix.insertFree(mix.newClip(for: items["voice.wav"]!), near: 38, on: .audio(1))
        let waves = [items["voice.wav"]!.path: try await Waveform.measure(file("voice.wav"))]
        let ducking = Ducking(mix, waves: waves)
        check(ducking.ranges.count == 1 && abs(ducking.ranges[0].lowerBound - 38) <= 1 && ducking.gain(at: 50) == Ducking.level && ducking.gain(at: 5) == 1,
              "Speech is found (\(label))", "\(ducking.ranges)")
        // A voice turned almost all the way down no longer counts as speech, so the music stays at full volume.
        mix.audio[1][0].volume = 0.02
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("mix.m4a")) { _ in }
        let sound = AVURLAsset(url: file("mix.m4a"))
        let videoTracks = try await sound.loadTracks(withMediaType: .video).count
        let open = try await level(sound, from: 0.2, to: 0.8), late = try await level(sound, from: 3.3, to: 3.8)
        let soundLength = try await sound.load(.duration).seconds
        check(videoTracks == 0 && abs(soundLength - 4) < 0.15 && open > 0.3 && late > 0.3, "Sound-only export (\(label))", "\(open) \(late)")

        mix.audio[1][0].volume = 1
        mix.audio[1][0].sourceStart = 0
        // Voice and lowered music together are quieter than voice and full music would be.
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("lowered.m4a")) { _ in }
        mix.audio[0][0].lowers = false
        try await Exporter().export(mix, quality: .hd, soundOnly: true, to: file("both.m4a")) { _ in }
        mix.audio[0][0].lowers = true
        let lowered = try await level(AVURLAsset(url: file("lowered.m4a")), from: 1.8, to: 2.3), both = try await level(AVURLAsset(url: file("both.m4a")), from: 1.8, to: 2.3)
        check(lowered < both * 0.85 && lowered > open * 0.7, "Lowered music in an export (\(label))", "\(lowered) \(both)")
        let points = Envelope(mix.audio[0][0], ducking: ducking, fps: 25).points
        check(points.contains { $0.gain == Ducking.level } && points.first?.gain == 1 && points.last?.gain == 1, "Music is lowered under speech and comes back (\(label))")
        quiet.audio[0][0].lowers = false
        quiet.audio[0][0].volume = 0.5
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("half.m4a")) { _ in }
        quiet.audio[0][0].volume = 1.8
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("double.m4a")) { _ in }
        let half = try await level(AVURLAsset(url: file("half.m4a")), from: 1, to: 2), double = try await level(AVURLAsset(url: file("double.m4a")), from: 1, to: 2)
        check(abs(half / open - 0.5) < 0.08 && abs(double / open - 1.8) < 0.25, "Volume from silent to 200% (\(label))", "\(half / open) \(double / open)")
        // Full until 1 second, down to a tenth at 2, up again at 3; changed the quick way, as while dragging.
        quiet.audio[0][0].volume = 1
        let steady = try await Builder.build(quiet, size: CGSize(width: 320, height: 180), highQuality: false)
        quiet.audio[0][0].volumePoints = [VolumePoint(time: 1, level: 1), VolumePoint(time: 2, level: 0.1), VolumePoint(time: 3, level: 1)]
        let live = Builder.redraw(steady, for: quiet)
        try await Exporter().export(quiet, quality: .hd, soundOnly: true, to: file("line.m4a")) { _ in }
        let line = AVURLAsset(url: file("line.m4a"))
        let early = try await level(line, from: 0.3, to: 0.7), halfway = try await level(line, from: 1.45, to: 1.55), low = try await level(line, from: 1.98, to: 2.02),
            again = try await level(line, from: 3.4, to: 3.7)
        check(abs(early / open - 1) < 0.06 && abs(halfway / open - 0.55) < 0.08 && low / open < 0.16 && abs(again / open - 1) < 0.06, "The volume line is heard in an export (\(label))",
              "\(early / open) \(halfway / open) \(low / open) \(again / open)")
        var from: Float = 0, to: Float = 0, range = CMTimeRange.zero
        let hasRamp = live.audioMix.inputParameters.first?.getVolumeRamp(for: CMTime(seconds: 1.5, preferredTimescale: 600), startVolume: &from, endVolume: &to, timeRange: &range) == true
        // Dragging the playhead must play the same mix: full early on, quiet at 2 seconds, silent past the end.
        func strength(_ samples: [Float]) -> Double { (samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, samples.count))).squareRoot() }
        let firstChunk = try ScrubSound.read(live.composition, mix: live.audioMix, from: 0), secondChunk = try ScrubSound.read(live.composition, mix: live.audioMix, from: 2)
        let pastEnd = try ScrubSound.read(live.composition, mix: live.audioMix, from: 40)
        let heardEarly = ScrubSound.piece(of: firstChunk, at: 0.5), heardLow = ScrubSound.piece(of: secondChunk, at: 0.01), heardLate = ScrubSound.piece(of: secondChunk, at: 1.5)
        check(abs(strength(heardEarly) / strength(heardLate) - 1) < 0.1 && strength(heardLow) < strength(heardEarly) * 0.2 && strength(heardEarly) > 0.2
              && heardEarly.first == 0 && heardEarly.count == Int(ScrubSound.piece * ScrubSound.rate) * 2 && pastEnd.isEmpty,
              "Sound while dragging the playhead (\(label))", "\(strength(heardEarly)) \(strength(heardLow)) \(strength(heardLate))")
        let readBegun = Date()
        for i in 0..<4 { _ = try ScrubSound.read(live.composition, mix: live.audioMix, from: Double(i) * 0.5) }
        print(String(format: "  INFO  Reading sound for dragging takes %.0f thousandths of a second (%@). 150 or less feels immediate.", Date().timeIntervalSince(readBegun) / 4 * 1000, label))
        check(hasRamp && from == 1 && abs(to - 0.1) < 0.001 && live.composition === steady.composition, "Volume changes without rebuilding (\(label))", "\(from) \(to)")
        var silent = base
        silent.insertMain(Clip(kind: .blank, name: "Black", length: 20), at: 0)
        var refused = false
        do { try await Exporter().export(silent, quality: .hd, soundOnly: true, to: file("none.m4a")) { _ in } } catch { refused = true }
        check(refused, "Sound-only export explains when there is no sound (\(label))")

        try await Exporter.exportFrame(keyed, frame: 5, quality: .uhd, to: file("frame.png"))
        let picture = CGImageSourceCreateWithURL(file("frame.png") as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        check(picture?.width == 3840 && picture?.height == 2160, "One picture export (\(label))", "\(picture?.width ?? 0)")

        var heavy = keyed
        heavy.extra[0].adjustment = Adjustment(contrast: 0.2, colour: 0.2)
        heavy.extra[0].fills = true
        heavy.extra[0].length = 100
        let built = try await Builder.build(heavy, size: CGSize(width: 1280, height: 720), highQuality: false)
        let reader = try AVAssetReader(asset: built.composition)
        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video), videoSettings: nil)
        frames.videoComposition = built.videoComposition
        reader.add(frames)
        let begun = Date()
        reader.startReading()
        var count = 0
        while frames.copyNextSampleBuffer() != nil { count += 1 }
        print(String(format: "  INFO  Green screen with colours: %.0f frames a second (%@). 25 or more plays smoothly.",
                     Double(count) / Date().timeIntervalSince(begun), label))
    }

    private static func checkPlacing(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let film = folder.appendingPathComponent("grey.mov"), light = folder.appendingPathComponent("light.mov")
        try await Filler.writeVideo(to: film, size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { _ in 60 }
        try await Filler.writeVideo(to: light, size: CGSize(width: 360, height: 640), fps: 25, frames: 50) { _ in 200 }
        let below = try await Importer.item(for: film), above = try await Importer.item(for: light)
        var project = Project()
        project.fps = 25
        project.remember(below); project.remember(above)
        project.insertMain(project.newClip(for: below), at: 0)
        var inset = project.newClip(for: above)
        inset.layout = .pictureInPicture
        inset.pipSize = 0.4
        project.insertFree(inset, near: 0, on: .extra)
        var title = project.newTitle(.centre)
        title.length = 50
        title.fadeIn = 0
        title.fadeOut = 0
        title.title = Title(text: "IIII", size: 0.12)
        project.insertFree(title, near: 0, on: .titles)
        let size = project.shape.previewSize
        let made = try await Builder.build(project, size: size, highQuality: false)
        let looks = project.withoutLooks
        project.extra[0].pipPlace = Place(x: 0.25, y: 0.6)
        project.titles[0].title?.place = Place(x: 0.7, y: 0.3)
        // Changed the quick way, as while dragging, and compared with where the box says each item is.
        let quick = Builder.redraw(made, for: project)
        func generator(_ built: Built) -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: built.composition)
            generator.videoComposition = built.videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return generator
        }
        let frame = try await Frame(generator(quick), 10)
        func box(_ id: UUID) -> CGRect {
            let box = quick.layers[id]?.restingBox(in: size) ?? .zero
            return CGRect(x: box.minX / size.width, y: 1 - box.maxY / size.height, width: box.width / size.width, height: box.height / size.height)
        }
        /// The outline of everything brighter than the background inside part of the frame.
        func found(_ area: CGRect) -> CGRect {
            var xs: [Double] = [], ys: [Double] = []
            for y in stride(from: area.minY, to: area.maxY, by: 0.004) {
                for x in stride(from: area.minX, to: area.maxX, by: 0.003) where frame.at(x, y)[0] > 130 { xs.append(x); ys.append(y) }
            }
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return .zero }
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        let insetBox = box(inset.id), insetSeen = found(CGRect(x: 0, y: 0, width: 0.45, height: 1))
        check(abs(insetBox.midX - 0.25) < 0.003 && abs(insetBox.midY - 0.6) < 0.003 && abs(insetSeen.minX - insetBox.minX) < 0.008 && abs(insetSeen.maxX - insetBox.maxX) < 0.008
              && abs(insetSeen.minY - insetBox.minY) < 0.01 && abs(insetSeen.maxY - insetBox.maxY) < 0.01, "Corner picture goes where it is put (\(label))", "\(insetBox) \(insetSeen)")
        let titleBox = box(title.id), titleSeen = found(CGRect(x: 0.45, y: 0, width: 0.55, height: 0.6))
        check(abs(titleBox.midX - 0.7) < 0.003 && abs(titleBox.midY - 0.3) < 0.003 && abs(titleSeen.midX - 0.7) < 0.01 && abs(titleSeen.midY - 0.3) < 0.02
              && titleBox.insetBy(dx: -0.002, dy: -0.002).contains(titleSeen) && titleBox.width - titleSeen.width < 0.08, "Title goes where it is put, in a close box (\(label))", "\(titleBox) \(titleSeen)")
        let full = try await Frame(generator(try await Builder.build(project, size: size, highQuality: false)), 10)
        let same = stride(from: 0.02, to: 1, by: 0.07).allSatisfy { x in stride(from: 0.02, to: 1, by: 0.07).allSatisfy { y in frame.at(x, y) == full.at(x, y) } }
        var louder = project
        louder.main[0].speed = 2
        check(same && project.withoutLooks == looks && louder.withoutLooks != looks, "Quick redrawing matches a full rebuild (\(label))")

        let viewer = generator(quick)
        _ = try await viewer.image(at: CMTime(value: 21, timescale: 50))
        var slowest = 0.0, begun = Date()
        for i in 0..<20 {
            project.titles[0].title?.place = Place(x: 0.3 + Double(i) * 0.02, y: 0.5)
            viewer.videoComposition = Builder.redraw(quick, for: project).videoComposition
            _ = try await viewer.image(at: CMTime(value: 21, timescale: 50))
            slowest = max(slowest, Date().timeIntervalSince(begun))
            begun = Date()
        }
        print(String(format: "  INFO  Dragging on the picture redraws in at most %.0f thousandths of a second (%@). 60 or less feels smooth.", slowest * 1000, label))
    }

    private static func checkGreys(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wanted = ColourCheck.greys.map(Int.init)
        for labelled in [true, false] {
            let url = folder.appendingPathComponent("\(labelled).mov")
            try await ColourCheck.write(url, labelled: labelled)
            let shown = try await ColourCheck.preview(url)
            check(zip(shown, wanted).allSatisfy { abs($0 - $1) <= 6 }, "Greys keep their brightness, video \(labelled ? "with" : "without") a colour label (\(label))", "\(shown), wanted \(wanted)")
            let made = try await ColourCheck.export(url, to: folder.appendingPathComponent("\(labelled).mp4"))
            check(zip(made.greys, wanted).allSatisfy { abs($0 - $1) <= 8 } && made.label == AVVideoTransferFunction_ITU_R_709_2,
                  "They stay right in an export, which is labelled (\(labelled ? "with" : "without") a label, \(label))", "\(made)")
        }
    }

    /// Both ways of reading decoded video must agree, in brightness and in colour.
    private static func checkReading(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writePicture(folder.appendingPathComponent("tall.png"))
        let picture = try await Importer.item(for: folder.appendingPathComponent("tall.png"))
        var project = Project()
        project.fps = 25
        project.remember(picture)
        var clip = project.newClip(for: picture)
        clip.length = 10
        clip.fills = true
        project.insertMain(clip, at: 0)
        let made = folder.appendingPathComponent("colours.mp4")
        try await Exporter().export(project, quality: .hd, to: made) { _ in }
        let film = try await Importer.item(for: made)
        var second = Project()
        second.fps = 25
        second.remember(film)
        second.insertMain(second.newClip(for: film), at: 0)
        var results: [[Int]] = []
        for processor in [false, true] {
            Renderer.shared.setGPU(true, readingOnProcessor: processor)
            let frame = try await Frame(try await preview(second), 4)
            results.append(frame.at(0.5, 0.2) + frame.at(0.5, 0.8))
        }
        let wanted = [26, 204, 26, 26, 26, 204]
        check(results.allSatisfy { zip($0, wanted).allSatisfy { abs($0 - $1) <= 8 } }, "Colours are read correctly from video, both ways (\(label))", "\(results), wanted \(wanted)")
    }

    private static func checkExtras(_ folder: URL, _ label: String) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        try writePicture(file("tall.png"))
        try await Filler.writeVideo(to: file("ramp.mov"), size: CGSize(width: 640, height: 360), fps: 25, frames: 50) { UInt8(20 + $0 * 4) }
        try await Filler.writeVideo(to: file("dark.mov"), size: CGSize(width: 1280, height: 720), fps: 25, frames: 100) { _ in 40 }
        let tall = try await Importer.item(for: file("tall.png")), ramp = try await Importer.item(for: file("ramp.mov")), dark = try await Importer.item(for: file("dark.mov"))
        var base = Project()
        base.fps = 25
        [tall, ramp, dark].forEach { base.remember($0) }

        // Green above, blue below, with bars at the sides that must now be soft green and soft blue.
        var blurred = base
        var clip = blurred.newClip(for: tall)
        clip.length = 40
        clip.blursBehind = true
        blurred.insertMain(clip, at: 0)
        let frame = try await Frame(try await preview(blurred), 5)
        let top = frame.at(0.06, 0.12), bottom = frame.at(0.94, 0.88), middle = frame.at(0.5, 0.25), edge = [frame.at(0, 0), frame.at(0.9999, 0.9999)]
        // Softness: where the colours meet, the sides change gradually, unlike the sharp picture in the middle.
        let steps = stride(from: 0.4, to: 0.6, by: 0.004).map { frame.at(0.06, $0)[1] }
        let jump = zip(steps, steps.dropFirst()).map { abs($0 - $1) }.max() ?? 999
        check(top[1] > 90 && top[1] > top[2] + 50 && bottom[2] > 90 && bottom[2] > bottom[1] + 50 && middle[1] > 180 && edge.allSatisfy { $0.max()! > 60 } && jump < 30,
              "Blurred background instead of bars (\(label))", "\(top) \(bottom) \(middle) \(edge) jump \(jump)")
        var fading = blurred
        var next = fading.newClip(for: dark)
        next.length = 40
        fading.insertMain(next, at: 1)
        fading.apply(.dissolve, to: clip.id, frames: 20)
        // Two thirds towards the dark clip nothing may be brighter than the picture was; doubled layers would be.
        let mix = try await Frame(try await preview(fading), 33)
        check(mix.at(0.5, 0.25)[1] < middle[1] - 60 && mix.at(0.06, 0.12)[1] < top[1] - 10, "A blurred background dissolves cleanly (\(label))", "\(mix.at(0.5, 0.25)) \(mix.at(0.06, 0.12))")

        // A freeze frame must be the same shade as the video around it.
        var frozen = base
        let film = frozen.newClip(for: ramp)
        frozen.insertMain(film, at: 0)
        let url = try await FreezeFrame.make(frozen.main[0], at: 20, in: frozen, folder: file("Freeze"))
        let still = try await Importer.item(for: url)
        _ = frozen.freeze(film.id, at: 20, with: still, frames: 25)
        let shown = try await preview(frozen)
        let shades = [try await Frame(shown, 19).at(0.5, 0.5)[0], try await Frame(shown, 21).at(0.5, 0.5)[0], try await Frame(shown, 43).at(0.5, 0.5)[0], try await Frame(shown, 45).at(0.5, 0.5)[0]]
        check(abs(shades[0] - 96) <= 4 && abs(shades[1] - 100) <= 4 && shades[1] == shades[2] && abs(shades[3] - 100) <= 4, "A freeze frame matches its video exactly (\(label))", "\(shades)")

        // Titles that arrive in different ways, over a dark video.
        func brightness(_ motion: Title.Motion, _ number: Int, _ area: CGRect) async throws -> (count: Int, middle: Double) {
            var project = base
            var under = project.newClip(for: dark)
            under.length = 100
            project.insertMain(under, at: 0)
            var title = project.newTitle(.centre)
            title.length = 100; title.fadeIn = 0; title.fadeOut = 0
            title.title = Title(text: "UNU DOI TREI", size: 0.12, motion: motion)
            project.insertFree(title, near: 0, on: .titles)
            let frame = try await Frame(try await preview(project), number)
            var count = 0, sum = 0.0
            for y in stride(from: area.minY, to: area.maxY, by: 0.006) {
                for x in stride(from: area.minX, to: area.maxX, by: 0.004) where frame.at(x, y)[0] > 150 { count += 1; sum += y }
            }
            return (count, count == 0 ? 0 : sum / Double(count))
        }
        let all = CGRect(x: 0, y: 0, width: 1, height: 1), right = CGRect(x: 0.58, y: 0, width: 0.42, height: 1)
        let oneWord = try await brightness(.words, 1, all).count, lastHidden = try await brightness(.words, 1, right).count
        let allWords = try await brightness(.words, 70, all).count, plain = try await brightness(.still, 1, all)
        check(oneWord > 20 && lastHidden == 0 && allWords == plain.count && oneWord < plain.count / 2, "Words appear one by one (\(label))", "\(oneWord) \(lastHidden) \(allWords) \(plain.count)")
        let small = try await brightness(.grow, 0, all).count, low = try await brightness(.rise, 0, all).middle
        let grown = try await brightness(.grow, 30, all).count, risen = try await brightness(.rise, 30, all).middle
        check(small < plain.count / 2 && grown == plain.count && low > plain.middle + 0.08 && abs(risen - plain.middle) < 0.004, "Titles grow and rise into place (\(label))",
              "\(small) \(grown) of \(plain.count), \(low) \(risen) \(plain.middle)")

        // The estimate against the real thing.
        var movie = base
        for i in 0..<4 { movie.insertMain(movie.newClip(for: i % 2 == 0 ? ramp : dark), at: i) }
        let guess = try await Exporter.estimate(movie, quality: .hd, soundOnly: false)
        try await Exporter().export(movie, quality: .hd, to: file("movie.mp4")) { _ in }
        let real = (try FileManager.default.attributesOfItem(atPath: file("movie.mp4").path)[.size] as? NSNumber)?.doubleValue ?? 0
        check(guess.most == 0 || real <= Double(guess.most) * 1.1, "The film is no larger than the estimate allows (\(label))", "\(real) for \(guess.most)")
        check(guess.bytes > 0 && Double(guess.bytes) / real > 0.4 && Double(guess.bytes) / real < 2.5, "The size estimate is close (\(label))", "\(guess.bytes) for \(real)")
        print(String(format: "  INFO  Size estimate was %.0f%% of the real size (%@).", Double(guess.bytes) / real * 100, label))
        let speed = try await Builder.build(blurred, size: CGSize(width: 1280, height: 720), highQuality: false)
        let viewer = AVAssetImageGenerator(asset: speed.composition)
        viewer.videoComposition = speed.videoComposition
        _ = try await viewer.image(at: .zero)
        let begun = Date()
        for i in 1..<20 { _ = try await viewer.image(at: CMTime(value: CMTimeValue(i), timescale: 25)) }
        print(String(format: "  INFO  A blurred background takes %.0f thousandths of a second a frame (%@). 40 or less plays smoothly.", Date().timeIntervalSince(begun) / 19 * 1000, label))
    }

    private static func checkFrames(_ asset: AVAsset, _ composition: AVVideoComposition?, _ label: String, size: CGSize) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.appliesPreferredTrackTransform = true
        func colour(_ frame: Int, _ x: Double, _ y: Double) async throws -> [Int] {
            let image = try await generator.image(at: CMTime(value: CMTimeValue(frame * 2 + 1), timescale: 50)).image
            let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let start = Int(y * Double(image.height)) * bitmap.bytesPerRow + Int(x * Double(image.width)) * 4
            return (0..<3).map { Int(data[start + $0]) }
        }
        func near(_ a: [Int], _ b: [Int], _ tolerance: Int) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= tolerance } }
        let shades = [try await colour(0, 0.5, 0.5)[0], try await colour(10, 0.5, 0.5)[0], try await colour(19, 0.5, 0.5)[0],
                      try await colour(20, 0.5, 0.5)[0], try await colour(39, 0.5, 0.5)[0]]
        let expected = [20, 150, 27, 210, 217]
        check(zip(shades, expected).allSatisfy { abs($0 - $1) <= 20 }, "Exact frames around cuts (\(label))", "\(shades)")
        let black = try await colour(45, 0.3, 0.7), corner = try await colour(45, 0.85, 0.15)
        check(near(black, [0, 0, 0], 6) && corner[1] > 120 && corner[0] < 110, "Black clip and picture in picture (\(label))", "\(black) \(corner)")
        let top = try await colour(60, 0.5, 0.25), bottom = try await colour(60, 0.5, 0.75), side = try await colour(60, 0.02, 0.5)
        check(top[1] > 120 && top[2] < 110 && bottom[2] > 120 && bottom[1] < 110 && near(side, [0, 0, 0], 6),
              "Picture the right way up (\(label))", "\(top) \(bottom) \(side)")
        let middle = try await colour(90, 0.5, 0.5), left = try await colour(90, 0.25, 0.5)
        check(middle[0] > 185 && near(left, [0, 0, 0], 6), "Phone video rotated correctly (\(label))", "\(middle) \(left)")
    }

    /// Average loudness between two times.
    private static func level(_ asset: AVAsset, from: Double, to: Double) async throws -> Double {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? SimpleCutError("Sound could not be read.") }
        var sum = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 4, destination: &values)
            sum += values.reduce(0) { $0 + Double($1 * $1) }
            count += values.count
        }
        return count == 0 ? 0 : (sum / Double(count)).squareRoot()
    }

    private static func writeTone(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44_100 * seconds))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 440 * 2 * .pi / 44_100) * 0.5) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// Green above, blue below, taller than it is wide; or sideways, with green on the left.
    private static func writePicture(_ url: URL, sideways: Bool = false) throws {
        let bitmap = CGContext(data: nil, width: sideways ? 400 : 300, height: sideways ? 300 : 400, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(red: 0.1, green: 0.8, blue: 0.1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: sideways ? 0 : 200, width: sideways ? 200 : 300, height: sideways ? 300 : 200))
        bitmap.setFillColor(red: 0.1, green: 0.1, blue: 0.8, alpha: 1)
        bitmap.fill(CGRect(x: sideways ? 200 : 0, y: 0, width: sideways ? 200 : 300, height: sideways ? 300 : 200))
        try NSBitmapImageRep(cgImage: bitmap.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
    }
}
SIMPLECUT_END
cat > "$WORK/src/Shortcuts.swift" <<'SIMPLECUT_END'
import SwiftUI

/// The Shortcuts menu: every shortcut in one place. Choosing an entry does the same as pressing its keys.
struct ShortcutsMenu: Commands {
    let model: AppModel

    private struct Entry: Identifiable {
        let name: String, keys: String
        let action: (@MainActor () -> Void)?
        var id: String { name }
        init(_ name: String, _ keys: String, _ action: (@MainActor () -> Void)? = nil) {
            self.name = name; self.keys = keys; self.action = action
        }
    }

    var body: some Commands {
        CommandMenu("Shortcuts") {
            section("Play and move", [
                Entry("Play or pause", "Space") { model.viewerPlay() },
                Entry("Back one frame", "←") { model.viewerStep(by: -1) },
                Entry("Forward one frame", "→") { model.viewerStep(by: 1) },
                Entry("Back ten frames", "⇧←") { model.viewerStep(by: -10) },
                Entry("Forward ten frames", "⇧→") { model.viewerStep(by: 10) },
                Entry("Go to start", "Home or fn←") { model.viewerStart() },
                Entry("Go to end", "End or fn→") { model.viewerEnd() }])
            section("Library file in the viewer", [
                Entry("Start using it here", "I") { model.preview.markStart() },
                Entry("Stop using it here", "O") { model.preview.markEnd() },
                Entry("Add to the end of the timeline", "E") { model.addPicked(atPlayhead: false) },
                Entry("Insert at the timeline’s playhead", "W") { model.addPicked(atPlayhead: true) },
                Entry("Back to the timeline", "esc") { model.backToTimeline() }])
            section("Edit", [
                Entry("Cut at playhead", "⌘B") { model.cutAtPlayhead() },
                Entry("Add dissolve", "⌘D") { model.addDissolve() },
                Entry("Add or remove a marker", "M") { model.toggleMarker() },
                Entry("Freeze frame", "⇧⌘F") { model.freezeFrame() },
                Entry("Start or stop voice-over", "⌘R") { model.toggleRecording() },
                Entry("Delete selected clips", "⌫") { model.deleteSelection() },
                Entry("Copy clips", "⌘C") { model.copySelection() },
                Entry("Remove clips to paste elsewhere", "⌘X") { model.cutSelection() },
                Entry("Paste clips, files or a picture", "⌘V") { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) },
                Entry("Undo", "⌘Z") { model.undo() },
                Entry("Redo", "⇧⌘Z") { model.redo() },
                Entry("Select all clips", "⌘A") { model.selectAll() },
                Entry("Snapping on or off", "⌥⌘N") { model.snaps.toggle() },
                Entry("Sound while dragging the playhead", "⌥⌘S") { model.scrubsSound.toggle() }])
            section("View", [
                Entry("Zoom in", "⌘+") { model.zoom(by: 1.6) },
                Entry("Zoom out", "⌘−") { model.zoom(by: 1 / 1.6) },
                Entry("Taller tracks", "⌥⌘↑") { model.scaleRows(by: 1.3) },
                Entry("Shorter tracks", "⌥⌘↓") { model.scaleRows(by: 1 / 1.3) },
                Entry("Show whole timeline", "⌘0") { model.fitAll() },
                Entry("Show or hide side panel", "⇧⌘E") { model.showsEffects.toggle() }])
            section("Project", [
                Entry("New", "⌘N") { model.newProject() },
                Entry("Open", "⌘O") { model.openProject() },
                Entry("Start screen", "⇧⌘O") { model.pause(); model.showsStart = true },
                Entry("Save", "⌘S") { model.save() },
                Entry("Save as", "⇧⌘S") { model.saveAs() },
                Entry("Import", "⌘I") { model.chooseFiles() },
                Entry("Export", "⌘E") { if !model.project.isEmpty { model.showsExport = true } }])
            section("With the mouse", [
                Entry("Select several clips", "⌘-click"),
                Entry("Select clips with a box", "drag from an empty place"),
                Entry("Fade picture or sound", "drag the dots at a clip’s corners"),
                Entry("Change volume", "drag the line on a clip"),
                Entry("Add or remove a volume point", "⌘-click the line or point"),
                Entry("Move a title or corner picture", "drag it on the picture"),
                Entry("Edit a title’s words", "double-click it on the picture"),
                Entry("Drag without snapping", "hold ⌘"),
                Entry("Zoom along the video", "pinch, or ⌘-scroll"),
                Entry("Make tracks taller", "⌘-pinch, or ⌥-scroll"),
                Entry("Crop and quick effects", "right-click a clip")])
        }
    }

    private func section(_ title: String, _ entries: [Entry]) -> some View {
        Section(title) {
            ForEach(entries) { entry in
                Button("\(entry.name)   \(entry.keys)") { entry.action?() }.disabled(entry.action == nil)
            }
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Sound.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/StartView.swift" <<'SIMPLECUT_END'
import SwiftUI

/// What SimpleCut opens with: carry on, start something new, or pick a recent project.
struct StartView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
                Text("SimpleCut").font(.system(size: 30, weight: .bold))
                Spacer().frame(height: 8)
                if model.hasWork {
                    button("Continue Editing", model.hasUnsavedChanges ? "\(model.projectName), with unsaved changes" : model.projectName,
                           "play.fill", main: true) { model.showsStart = false }
                }
                button("New Project", "Start with an empty timeline and library", "plus", main: !model.hasWork) { model.newProject() }
                button("Open Project…", "Find a project on this Mac", "folder") { model.openProject() }
                Spacer()
                Toggle("Show this when SimpleCut opens", isOn: $model.startsWithStart).font(.callout).foregroundColor(.secondary)
            }
            .padding(32).frame(width: 340, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent projects").font(.title2).padding(.horizontal, 24).padding(.top, 32).padding(.bottom, 12)
                if model.recents.isEmpty {
                    Spacer()
                    Text("Projects you save or open will appear here.").foregroundColor(.secondary).frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    ScrollView {
                        VStack(spacing: 4) { ForEach(model.recents) { recent in RecentRow(model: model, recent: recent) } }
                            .padding(.horizontal, 16).padding(.bottom, 16)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 860, minHeight: 560)
    }

    private func button(_ title: String, _ detail: String, _ icon: String, main: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold)).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.caption).opacity(0.75).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 9).fill(main ? Color.accentColor : Color.white.opacity(0.08)))
            .foregroundColor(.white).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RecentRow: View {
    @ObservedObject var model: AppModel
    let recent: RecentProject

    var body: some View {
        let missing = recent.isMissing
        HStack(spacing: 4) {
            Button { model.openRecent(recent) } label: {
                HStack(spacing: 14) {
                    ZStack {
                        Color.black
                        if let data = recent.picture, let image = NSImage(data: data) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        } else { Image(systemName: "film").foregroundColor(.secondary) }
                    }
                    .frame(width: 112, height: 63).clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(recent.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(missing ? "File not found" : "\(length) · \(recent.clips) clip\(recent.clips == 1 ? "" : "s")")
                            .font(.callout).foregroundColor(missing ? .red : .secondary)
                        Text(folder).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text(when).font(.callout).foregroundColor(.secondary)
                }
                .opacity(missing ? 0.6 : 1).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(recent.path)
            Menu { choices(missing) } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 34, height: 34)
                .help("Find, hide or delete this project").accessibilityLabel("More for \(recent.name)")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
        .contextMenu { choices(missing) }
    }

    @ViewBuilder private func choices(_ missing: Bool) -> some View {
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([recent.url]) }.disabled(missing)
        Button("Remove from This List") { model.forgetRecent(recent.path) }
        Divider()
        Button("Move to Bin…", role: .destructive) { model.binRecent(recent) }.disabled(missing)
    }

    private var length: String {
        let seconds = Int(recent.seconds.rounded())
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    private var folder: String { (recent.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }
    private var when: String {
        if Date().timeIntervalSince(recent.date) < 60 { return "Just now" }
        let format = RelativeDateTimeFormatter()
        format.locale = Locale(identifier: "en_GB")
        return format.localizedString(for: recent.date, relativeTo: Date())
    }
}
SIMPLECUT_END
cat > "$WORK/src/Storage.swift" <<'SIMPLECUT_END'
import Foundation

/// The working copy that is restored at the next launch, including unsaved changes.
struct Recovery: Codable {
    var project: Project
    var filePath: String?
    var hasUnsavedChanges: Bool
}

struct Storage {
    let folder: URL
    static let backupLimit = 20

    /// SIMPLECUT_SUPPORT lets a test copy run without touching the real library and projects.
    static let standard = Storage(folder: ProcessInfo.processInfo.environment["SIMPLECUT_SUPPORT"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("SimpleCut"))

    var libraryURL: URL { folder.appendingPathComponent("Library.json") }
    var recoveryURL: URL { folder.appendingPathComponent("Autosave.json") }
    var backupsURL: URL { folder.appendingPathComponent("Backups") }

    func prepare() throws {
        try FileManager.default.createDirectory(at: backupsURL, withIntermediateDirectories: true)
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(value)
    }

    // MARK: Named projects

    func loadProject(_ url: URL) throws -> Project {
        var project: Project
        do {
            project = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
        } catch let error as SimpleCutError {
            throw error
        } catch {
            throw SimpleCutError("“\(url.lastPathComponent)” could not be read. The file has been left exactly as it was.\n\n\(error.localizedDescription)")
        }
        project.findFiles(besides: url.deletingLastPathComponent())
        return project
    }

    /// Refuses to replace a file that cannot be read as a project, and backs up any file it does replace.
    func saveProject(_ project: Project, to url: URL) throws {
        try prepare()
        if FileManager.default.fileExists(atPath: url.path) {
            do { _ = try loadProject(url) } catch {
                throw SimpleCutError("“\(url.lastPathComponent)” already exists but SimpleCut cannot read it, so it was not replaced. Save under a different name.")
            }
            try backUp(url, name: url.deletingPathExtension().lastPathComponent)
        }
        try encode(project.notingPlaces(besides: url.deletingLastPathComponent())).write(to: url, options: .atomic)
    }

    func backUp(_ url: URL, name: String) throws {
        try prepare()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let prefix = name + " — "
        var moment = Date()
        var target: URL
        repeat {        // two saves within the same millisecond must not clash
            target = backupsURL.appendingPathComponent(prefix + format.string(from: moment) + ".simplecut")
            moment += 0.001
        } while FileManager.default.fileExists(atPath: target.path)
        try FileManager.default.copyItem(at: url, to: target)
        let old = try FileManager.default.contentsOfDirectory(atPath: backupsURL.path)
            .filter { $0.hasPrefix(prefix) }.sorted().dropLast(Storage.backupLimit)
        for file in old { try? FileManager.default.removeItem(at: backupsURL.appendingPathComponent(file)) }
    }

    func isBackup(_ url: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL.path == backupsURL.standardizedFileURL.path
    }

    // MARK: Library and autosave

    func saveLibrary(_ items: [MediaItem]) throws {
        try prepare()
        try encode(items).write(to: libraryURL, options: .atomic)
    }

    func saveRecovery(_ recovery: Recovery) throws {
        try prepare()
        try encode(recovery).write(to: recoveryURL, options: .atomic)
    }

    /// Also keeps a dated copy of the working project as an ordinary project file.
    func backUpWorkingCopy(_ project: Project, name: String) throws {
        try prepare()
        let temporary = folder.appendingPathComponent("Working.tmp")
        try encode(project).write(to: temporary, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try backUp(temporary, name: name + " (autosave)")
    }

    func loadRecents() throws -> [RecentProject]? { try load([RecentProject].self, from: recentsURL) }
    func saveRecents(_ recents: [RecentProject]) throws {
        try prepare()
        try encode(recents).write(to: recentsURL, options: .atomic)
    }
    func loadLibrary() throws -> [MediaItem]? { try load([MediaItem].self, from: libraryURL) }
    func loadRecovery() throws -> Recovery? { try load(Recovery.self, from: recoveryURL) }

    /// An unreadable file is moved aside, never overwritten.
    private func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch {
            let aside = folder.appendingPathComponent("Unreadable \(Int(Date().timeIntervalSince1970)) \(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: aside)
            throw SimpleCutError("\(url.lastPathComponent) could not be read. It was kept as “\(aside.lastPathComponent)” in SimpleCut’s support folder.")
        }
    }
}
SIMPLECUT_END
cat > "$WORK/src/Thumbnails.swift" <<'SIMPLECUT_END'
import AVFoundation
import AppKit
import ImageIO
import ImageIO

/// Small pictures for the timeline and library. Made one at a time in the background, never during playback or export.
/// If the app ever closes unexpectedly while making one, thumbnails are switched off at the next launch.
@MainActor
final class ThumbnailStore: ObservableObject {
    static let shared = ThumbnailStore()
    nonisolated static let height = 180

    @Published private(set) var posters: [String: CGImage] = [:]        // library, by path
    @Published var isOn: Bool {
        didSet {
            UserDefaults.standard.set(isOn, forKey: "showsThumbnails")
            changed()
        }
    }
    private(set) var stoppedAfterCrash = false
    var changed: () -> Void = {}
    var isBusy: () -> Bool = { false }

    private struct Request: Equatable { var url: URL; var kind: MediaKind; var time: Int; var tolerance: Double; var isPoster: Bool }
    private var images: [String: [Int: CGImage]] = [:]                  // by path, then thousandths of a second
    private var order: [(path: String, time: Int)] = []
    private var failed: Set<String> = []
    private var wanted: [Request] = []
    private var posterRequests: [Request] = []
    private var worker: Task<Void, Never>?
    private let marker = Storage.standard.folder.appendingPathComponent("Making thumbnails")

    init() {
        isOn = UserDefaults.standard.object(forKey: "showsThumbnails") as? Bool ?? true
        if FileManager.default.fileExists(atPath: marker.path) {
            try? FileManager.default.removeItem(at: marker)
            stoppedAfterCrash = isOn
            isOn = false
            UserDefaults.standard.set(false, forKey: "showsThumbnails")
        }
    }

    /// Call before drawing the timeline; only what is then asked for will be made.
    func beginDrawing() { wanted = [] }

    /// The picture nearest to a time, and a request for a better one if needed.
    func image(_ item: MediaItem, at seconds: Double, step: Double) -> CGImage? {
        guard isOn else { return nil }
        let time = item.kind == .picture ? 0 : Int(((seconds / step).rounded(.down) * step * 1000).rounded())
        let known = images[item.path] ?? [:]
        if let exact = known[time] { return exact }
        if !failed.contains("\(item.path) \(time)") {
            wanted.append(Request(url: item.url, kind: item.kind, time: time, tolerance: step / 2, isPoster: false))
            work()
        }
        return known.min { abs($0.key - time) < abs($1.key - time) }?.value
    }

    func requestPoster(_ item: MediaItem) {
        guard isOn, item.kind != .audio, posters[item.path] == nil, !failed.contains("poster \(item.path)"), !item.isMissing else { return }
        // A little way in, because many videos start black.
        let time = item.kind == .picture ? 0 : Int(min(1, item.duration / 4) * 1000)
        let request = Request(url: item.url, kind: item.kind, time: time, tolerance: 1, isPoster: true)
        if !posterRequests.contains(request) { posterRequests.append(request); work() }
    }

    /// One picture for the start screen, made with the same care.
    func single(_ item: MediaItem, at seconds: Double) async -> CGImage? {
        guard isOn else { return nil }
        while worker != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: marker) }
        return await Thumbnail.make(item.url, kind: item.kind, seconds: seconds, tolerance: 1)
    }

    private func work() {
        guard worker == nil else { return }
        worker = Task(priority: .utility) {
            try? Storage.standard.prepare()
            while isOn, let next = posterRequests.first ?? wanted.first {
                if isBusy() { try? await Task.sleep(nanoseconds: 400_000_000); continue }
                FileManager.default.createFile(atPath: marker.path, contents: nil)
                let image = await Thumbnail.make(next.url, kind: next.kind, seconds: Double(next.time) / 1000, tolerance: next.tolerance)
                try? FileManager.default.removeItem(at: marker)
                store(image, for: next)
            }
            worker = nil
        }
    }

    private func store(_ image: CGImage?, for request: Request) {
        posterRequests.removeAll { $0 == request }
        wanted.removeAll { $0 == request }
        let path = request.url.path
        guard let image else {
            failed.insert(request.isPoster ? "poster \(path)" : "\(path) \(request.time)")
            return
        }
        if request.isPoster { posters[path] = image; return }
        images[path, default: [:]][request.time] = image
        order.append((path, request.time))
        // About 90 MB at most.
        if order.count > 400 { let old = order.removeFirst(); images[old.path]?[old.time] = nil }
        changed()
    }

    /// An ordinary quit is not a crash.
    func quit() {
        wanted = []
        posterRequests = []
        try? FileManager.default.removeItem(at: marker)
    }
}

enum Thumbnail {
    static func make(_ url: URL, kind: MediaKind, seconds: Double, tolerance: Double) async -> CGImage? {
        if kind == .picture {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 360] as CFDictionary) else { return nil }
            return plain(image)
        }
        guard let info = try? await SourceCache.shared.info(url), info.video != nil else { return nil }
        let generator = AVAssetImageGenerator(asset: info.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: ThumbnailStore.height)
        // Nearby frames are much quicker to find than exact ones.
        generator.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
        let time = info.start + CMTime(seconds: min(seconds, max(0, info.duration - 0.05)), preferredTimescale: 90_000)
        guard let image = try? await generator.image(at: time).image else { return nil }
        return plain(image)
    }

    /// Copies into ordinary memory, so nothing holds on to video or graphics buffers.
    private static func plain(_ image: CGImage) -> CGImage? {
        let scale = min(1, CGFloat(ThumbnailStore.height) / CGFloat(image.height))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        canvas?.interpolationQuality = .medium
        canvas?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return canvas?.makeImage()
    }
}
SIMPLECUT_END
cat > "$WORK/src/TimelineView.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Together.swift" <<'SIMPLECUT_END'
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
        // The clips were fitted to this frame rate, so a later video must not change it.
        if rateSource == .undecided, piece.main.contains(where: { piece.isRealVideo($0) }) { rateSource = .video }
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
    // MARK: Following the video

    var followable: [Clip] { selected.filter { project.track(of: $0) != .main }.compactMap { project.clip($0) } }
    var isFollowing: Bool { !followable.isEmpty && followable.allSatisfy(project.followsVideo) }

    func toggleFollowing() {
        let ids = followable.map(\.id), on = !isFollowing
        edit { project in ids.forEach { project.update($0) { $0.follows = on } } }
    }
}
SIMPLECUT_END
cat > "$WORK/src/VideoValues.swift" <<'SIMPLECUT_END'
import AVFoundation
import CoreGraphics

/// Turns the decoder's own values (brightness plus two colour differences) into ordinary red, green and blue.
/// Doing this here, and not in macOS, means files without a colour label are never "corrected" by a wrong guess.
enum VideoValues {
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    static func isOriginal(_ buffer: CVPixelBuffer) -> Bool { CVPixelBufferGetPixelFormatType(buffer) == format }

    /// On the processor, sharing the rows between its cores.
    static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let light = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let tint = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let target = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let lightRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), tintRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let targetRow = canvas.bytesPerRow
        // Old standard-definition files mix their colours differently and are marked so. Whole numbers, 65536 = 1.
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let old = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let redV: Int32 = old ? 104_597 : 117_489, greenU: Int32 = old ? 25_675 : 13_975
        let greenV: Int32 = old ? 53_279 : 34_925, blueU: Int32 = old ? 132_201 : 138_438
        nonisolated(unsafe) let from = (light: light, tint: tint), to = target
        let strips = 8
        DispatchQueue.concurrentPerform(iterations: strips) { strip in
            for y in (height * strip / strips)..<(height * (strip + 1) / strips) {
                let lightLine = from.light + y * lightRow, tintLine = from.tint + (y / 2) * tintRow
                var pixel = to + y * targetRow
                for x in 0..<width {
                    let pair = x / 2 * 2
                    var u = Int32(tintLine[pair]), v = Int32(tintLine[pair + 1])
                    if x % 2 == 1 && pair + 3 < width {       // halfway to the next colour sample
                        u = (u + Int32(tintLine[pair + 2]) + 1) / 2
                        v = (v + Int32(tintLine[pair + 3]) + 1) / 2
                    }
                    u -= 128; v -= 128
                    let base: Int32 = (Int32(lightLine[x]) - 16) * 76_309 + 32_768
                    let red: Int32 = (base + redV * v) >> 16
                    let green: Int32 = (base - greenU * u - greenV * v) >> 16
                    let blue: Int32 = (base + blueU * u) >> 16
                    pixel[0] = UInt8(truncatingIfNeeded: max(0, min(255, blue)))
                    pixel[1] = UInt8(truncatingIfNeeded: max(0, min(255, green)))
                    pixel[2] = UInt8(truncatingIfNeeded: max(0, min(255, red)))
                    pixel[3] = 255
                    pixel += 4
                }
            }
        }
        return canvas.makeImage()
    }
}

/// Used when no video needs converting: receives frames exactly as decoded.
final class OriginalCompositor: Compositor, @unchecked Sendable {
    override var sourcePixelBufferAttributes: [String: Any]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(VideoValues.format),
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
         kCVPixelBufferMetalCompatibilityKey as String: true]
    }
}
SIMPLECUT_END
cat > "$WORK/src/Viewer.swift" <<'SIMPLECUT_END'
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
SIMPLECUT_END
cat > "$WORK/src/Views.swift" <<'SIMPLECUT_END'
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct PlayerArea: NSViewRepresentable {
    let model: AppModel
    final class PlayerNSView: NSView {
        let playerLayer = AVPlayerLayer()
        let fileLayer = AVPlayerLayer()       // a library file, over everything else
        var watching: AnyCancellable?
        var overlay: ViewerOverlay? { didSet { if let overlay { addSubview(overlay) } } }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor     // so the edges of the frame can be seen
            layer?.contentsGravity = .resizeAspect
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
            fileLayer.videoGravity = .resizeAspect
            fileLayer.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
            fileLayer.isHidden = true
            layer?.addSublayer(fileLayer)
        }
        required init?(coder: NSCoder) { fatalError("not used") }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            fileLayer.frame = bounds
            overlay?.frame = bounds
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.playerLayer.player = model.player
        view.overlay = ViewerOverlay(model: model)
        view.fileLayer.player = model.preview.player
        view.watching = model.preview.$isReady.removeDuplicates().sink { [weak view] shows in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view?.fileLayer.isHidden = !shows
            CATransaction.commit()
            view?.overlay?.isHidden = shows      // its boxes belong to the timeline
        }
        // Sits behind the player and shows through while a new version of the timeline is loading.
        model.showStill = { [weak view] image in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view?.layer?.contents = image
            CATransaction.commit()
        }
        return view
    }
    func updateNSView(_ view: PlayerNSView, context: Context) {}
}

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if model.showsStart { StartView(model: model) } else {
                HSplitView {
                    editor.frame(minWidth: 940).layoutPriority(1)      // spare room goes to the picture and the timeline
                    if model.showsEffects { EffectsPanel(model: model).frame(minWidth: 312, idealWidth: 312, maxWidth: 380) }
                }
            }
        }
        .frame(minWidth: model.showsEffects ? 1254 : 980, minHeight: 640)
        .navigationTitle(model.showsStart ? "SimpleCut" : model.projectName + (model.hasUnsavedChanges ? " — Edited" : ""))
        .alert("SimpleCut", isPresented: Binding(get: { model.errorMessage != nil },
                                                 set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .sheet(isPresented: $model.showsExport) { ExportView(model: model) }
        .sheet(isPresented: Binding(get: { model.copying != nil }, set: { _ in })) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Copying files").font(.title2)
                ProgressView(value: min(1, max(0, model.copying?.done ?? 0)))
                Text(model.copying?.name ?? "").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                HStack { Spacer(); Button("Cancel") { model.copyStopper?.stop() } }
            }
            .padding(20).frame(width: 380).interactiveDismissDisabled()
        }
        .sheet(item: $model.cropEditor) { CropView(model: model, editor: $0) }
        .preferredColorScheme(.dark)
    }

    private var editor: some View {
        VSplitView {
            HSplitView {
                LibraryView(model: model, preview: model.preview).frame(minWidth: 272, idealWidth: 290, maxWidth: 420)
                VStack(spacing: 0) {
                    PlayerArea(model: model).frame(minWidth: 620, minHeight: 240)
                        .overlay(PreviewOverlay(model: model, preview: model.preview))
                    TransportBar(model: model, transport: model.transport, recorder: model.recorder, preview: model.preview)
                }
                .layoutPriority(1)
            }
            .frame(minHeight: 300)
            VStack(spacing: 0) {
                TimelineBar(model: model)
                ClipBar(model: model)
                TimelineArea(model: model)
            }
            .frame(minHeight: 290, idealHeight: 400)
        }
    }
}

// MARK: - Bars

struct TransportBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transport: Transport
    @ObservedObject var recorder: VoiceRecorder
    @ObservedObject var preview: FilePreview

    var body: some View {
        // In a narrow window the Record button keeps only its picture.
        ViewThatFits(in: .horizontal) { bar(isWide: true); bar(isWide: false) }.frame(height: 38)
    }

    private func bar(isWide: Bool) -> some View {
        let file = preview.item != nil, isPlaying = file ? preview.isPlaying : transport.isPlaying
        return HStack(spacing: 10) {
            Text(file ? timecode(preview.playhead, fps: preview.fps) : timecode(transport.playhead, fps: model.project.fps)).monospacedDigit()
                .foregroundColor(file ? .accentColor : .primary).frame(width: 68, alignment: .leading)
            Picker("Video shape", selection: Binding(
                get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden().frame(width: 132).help("The shape of the finished video")
            Picker("Frames per second", selection: Binding(get: { model.project.fps }, set: { model.chooseFrameRate($0) })) {
                ForEach(Project.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
            }
            .labelsHidden().frame(width: 78)
            .help("Frames per second of the finished video. Unless you choose, the first video you add decides. 60 needs a faster Mac.")
            Spacer(minLength: 0)
            HStack(spacing: isWide ? 12 : 6) {
                button("backward.end.fill", "Go to start") { model.viewerStart() }
                button("backward.frame.fill", "Back one frame (←)") { model.viewerStep(by: -1) }
                button(isPlaying ? "pause.fill" : "play.fill", "Play or pause (Space)") { model.viewerPlay() }.font(.title2)
                button("forward.frame.fill", "Forward one frame (→)") { model.viewerStep(by: 1) }
                button("forward.end.fill", "Go to end") { model.viewerEnd() }
            }
            Spacer(minLength: 0)
            Button { model.toggleRecording() } label: {
                HStack(spacing: 4) {
                    Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic.fill")
                    if isWide { Text(recorder.isRecording ? "Stop" : "Record") }
                }
                .foregroundColor(recorder.isRecording ? .red : .primary)
            }
            .fixedSize().accessibilityLabel(recorder.isRecording ? "Stop" : "Record")
            .help(recorder.isRecording ? "Stop recording (Space)" : "Record a voice-over from the playhead. The video plays silently while you speak.")
            Text(file ? timecode(preview.total, fps: preview.fps) : timecode(model.project.total, fps: model.project.fps)).monospacedDigit()
                .foregroundColor(.secondary).frame(width: 68, alignment: .trailing)
        }
        .padding(.horizontal, 12)
    }

    private func button(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 24, height: 24) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// Both zooms in one place, so the toolbar stays short.
struct ZoomPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            row("Along the video", "pinch, ⌘+ and ⌘−", "minus.magnifyingglass", "plus.magnifyingglass",
                Binding(get: { log(model.pixelsPerFrame) }, set: { model.pixelsPerFrame = exp($0) }), log(Zoom.smallest)...log(Zoom.largest)) { model.zoom(by: $0 ? 1.6 : 1 / 1.6) }
            row("Track height", "⌘-pinch, ⌥⌘↑ and ⌥⌘↓", "rectangle.compress.vertical", "rectangle.expand.vertical",
                Binding(get: { log(model.rowScale) }, set: { model.rowScale = exp($0) }), log(Zoom.lowest)...log(Zoom.tallest)) { model.scaleRows(by: $0 ? 1.3 : 1 / 1.3) }
            Button("Fit Everything") { model.fitAll() }.frame(maxWidth: .infinity)
        }
        .padding(16).frame(width: 300)
    }

    private func row(_ name: String, _ keys: String, _ less: String, _ more: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                     step: @escaping (Bool) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(name); Spacer(); Text(keys).font(.caption).foregroundColor(.secondary) }
            HStack {
                Button { step(false) } label: { Image(systemName: less) }.accessibilityLabel(name + ", less")
                Slider(value: value, in: range).accessibilityLabel(name)
                Button { step(true) } label: { Image(systemName: more) }.accessibilityLabel(name + ", more")
            }
        }
    }
}

struct TimelineBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(model.history.past.isEmpty).help("Undo (⌘Z)").accessibilityLabel("Undo")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(model.history.future.isEmpty).help("Redo (⇧⌘Z)").accessibilityLabel("Redo")
            Button { model.cutAtPlayhead() } label: { Label("Cut", systemImage: "scissors") }
                .help("Cut at the playhead (⌘B)")
            Button { model.addBlank() } label: { Label("Add Black", systemImage: "rectangle.fill") }
                .help("Add an empty black clip near the playhead")
            Button("Clear Timeline…") { model.clearTimeline() }.disabled(model.project.isEmpty)
            Spacer()
            Toggle(isOn: $model.snaps) { Image(systemName: "arrow.right.and.line.vertical.and.arrow.left") }
                .toggleStyle(.button).help("Snapping: clips line up with each other and the playhead. Hold ⌘ while dragging to skip it.")
                .accessibilityLabel("Snapping")
            Toggle(isOn: $model.scrubsSound) { Image(systemName: model.scrubsSound ? "speaker.wave.2.fill" : "speaker.slash.fill") }
                .toggleStyle(.button).help("Hear the sound while dragging the playhead or stepping through frames (⌥⌘S)")
                .accessibilityLabel("Sound while dragging the playhead")
            Button { model.showsZoom.toggle() } label: { Label("Zoom", systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
                .help("Zoom along the video, or make the tracks taller")
                .popover(isPresented: $model.showsZoom, arrowEdge: .bottom) { ZoomPanel(model: model) }
            Button("Fit") { model.fitAll() }.help("Show the whole timeline, with every track (⌘0)")
            Button { model.showsEffects.toggle() } label: { Label("Tools", systemImage: "sidebar.right") }
                .help("Show or hide Transitions, Effects and Adjust (⇧⌘E)")
            Button { model.showsExport = true } label: { Label("Export…", systemImage: "square.and.arrow.up") }
                .disabled(model.project.isEmpty)
        }
        .padding(.horizontal, 10).frame(height: 38)
    }
}

/// Settings for the selected clip.
struct ClipBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if let clip = model.selectedClip {
                Text(clip.displayName).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220, alignment: .leading)
                LengthField(seconds: Double(clip.length) / Double(model.project.fps)) { model.setLength(clip.id, seconds: $0) }
                    .id(clip.id)
                if model.project.track(of: clip.id) == .extra {
                    Picker("Show as", selection: binding(clip, \.layout)) {
                        Text("Full screen").tag(ClipLayout.full)
                        Text("Picture in picture").tag(ClipLayout.pictureInPicture)
                    }
                    .fixedSize()
                    if clip.layout == .pictureInPicture {
                        Picker("Corner", selection: Binding<Corner?>(get: { clip.pipPlace == nil ? clip.corner : nil }, set: { corner in
                            guard let corner else { return }
                            model.edit { $0.update(clip.id) { $0.corner = corner; $0.pipPlace = nil } }
                        })) {
                            ForEach(Corner.allCases) { Text($0.label).tag(Corner?.some($0)) }
                            if clip.pipPlace != nil { Text("Placed by hand").tag(Corner?.none) }
                        }
                        .fixedSize()
                        Picker("Size", selection: binding(clip, \.pipSize)) {
                            Text("Small").tag(0.25); Text("Medium").tag(0.35); Text("Large").tag(0.5)
                            if ![0.25, 0.35, 0.5].contains(clip.pipSize) { Text("By hand").tag(clip.pipSize) }
                        }
                        .fixedSize()
                    }
                }
                if model.project.track(of: clip.id) != .main {
                    Toggle("Follow the video", isOn: Binding(get: { model.isFollowing }, set: { _ in model.toggleFollowing() }))
                        .help("When the main video beneath it moves or is trimmed, this clip moves too. Untick to keep it where it is.")
                }
            } else if model.selected.count > 1 {
                Text("\(model.selected.count) clips selected")
                Text("Drag, copy, cut, effects and ⌫ (delete) work on all of them.").foregroundColor(.secondary)
            } else {
                Text("Click a clip to select it, ⌘-click to select more. Drag its edges to trim it, or press ⌫ to delete it.").foregroundColor(.secondary)
            }
            Spacer()
            // Only worth space here when the graphics chip is not in use; it is always in the Graphics menu.
            if model.drawingMode != AppModel.usualDrawing {
                Text(model.drawingMode).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).frame(height: 32)
    }

    private func binding<Value>(_ clip: Clip, _ path: WritableKeyPath<Clip, Value>) -> Binding<Value> {
        Binding(get: { clip[keyPath: path] }, set: { value in model.edit { $0.update(clip.id) { $0[keyPath: path] = value } } })
    }
}

/// Newer Command Line Tools cannot compile SwiftUI's @State without Xcode, so small objects are used instead.
final class TextHolder: ObservableObject { @Published var text = "" }

struct LengthField: View {
    let seconds: Double
    var label: String? = "Length"
    var name = "Length in seconds"
    let commit: (Double) -> Void
    @StateObject private var field = TextHolder()

    var body: some View {
        HStack(spacing: 4) {
            if let label { Text(label) }
            TextField("", text: $field.text).frame(width: 64).multilineTextAlignment(.trailing).onSubmit(apply)
                .accessibilityLabel(name)
            Text("s")
        }
        .onAppear { show(seconds) }
        .onChange(of: seconds) { show($0) }
    }
    private func show(_ value: Double) { field.text = String(format: "%.2f", value) }
    private func apply() {
        let typed = field.text
        show(seconds)       // replaced by the new length if the change is accepted
        // Accepts both 2.5 and 2,5.
        if let value = Double(typed.replacingOccurrences(of: ",", with: ".")), value > 0 { commit(value) }
        DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
    }
}

// MARK: - Export

struct ExportView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.title2)
            if let progress = model.exportProgress {
                ProgressView(value: min(max(progress, 0), 1))
                Text("\(Int(progress * 100))% — you can leave this running.").foregroundColor(.secondary).monospacedDigit()
                HStack { Spacer(); Button("Cancel Export") { model.cancelExport() } }
            } else if let url = model.exportedURL {
                Text("Finished: \(url.lastPathComponent)")
                HStack {
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Button("Done") { close() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Picker("Make", selection: $model.exportKind) {
                    ForEach(ExportKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                if model.exportKind != .sound {
                Picker("Size", selection: $model.exportQuality) {
                    ForEach(ExportQuality.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Shape", selection: Binding(
                    get: { model.project.shape }, set: { shape in model.edit { $0.shape = shape } })) {
                    ForEach(FrameShape.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text(pixels).monospacedDigit()
                }
                if model.exportKind == .video { format }
                Text(advice)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)     // wraps instead of being cut off
                if model.exportKind != .frame {
                    HStack(spacing: 8) {
                        if let estimate = model.estimate { Text(estimate.text) } else {
                            ProgressView().controlSize(.small)
                            Text("Working out the size…").foregroundColor(.secondary)
                        }
                    }
                    .frame(height: 18)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                    Button("Export…") { model.export(model.exportQuality) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 400)
        .interactiveDismissDisabled(model.exportProgress != nil)
        .onAppear { model.updateEstimate(); model.checkHEVC() }
        .onDisappear { model.estimateTask?.cancel() }
        .onChange(of: model.exportKind) { _ in model.updateEstimate() }
        .onChange(of: model.exportQuality) { _ in model.updateEstimate() }
        .onChange(of: model.exportCodec) { _ in model.updateEstimate() }
        .onChange(of: model.project.shape) { _ in model.updateEstimate() }
    }
    /// HEVC is offered only where a trial export worked.
    @ViewBuilder private var format: some View {
        if model.offersHEVC {
            Picker("Format", selection: $model.exportCodec) {
                ForEach(ExportCodec.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } else if model.isCheckingHEVC {
            Text("Checking whether this Mac can also export HEVC…").font(.caption).foregroundColor(.secondary)
        }
    }
    private var advice: String {
        switch model.exportKind {
        case .video: return videoAdvice
        case .sound: return "All the sound on the timeline, mixed, as an M4A file."
        case .frame: return "The picture at the red playhead, as a PNG file."
        }
    }
    private var videoAdvice: String {
        let large = model.exportQuality == .uhd
        guard model.codec == .hevc else {
            return large ? "MP4. 4K is slow on older Macs and makes large files." : "MP4. Plays almost everywhere."
        }
        let slow = model.hevc?.result(model.exportQuality) == .processor
        return "MP4. Usually a smaller file, but some older devices and websites cannot play it."
            + (slow ? " This Mac has no HEVC hardware, so it is slow." : "")
    }
    private var pixels: String {
        let size = model.exportQuality.size(model.project.shape)
        return "\(Int(size.width)) × \(Int(size.height)) pixels"
    }
    private func close() { model.exportedURL = nil; model.showsExport = false }
}

extension AppModel {
    var missingMedia: Set<UUID> { Set(project.media.filter(\.isMissing).map(\.id)) }
    var canSplitAudio: Bool {
        guard let clip = selectedClip, clip.kind == .video, !clip.audioDetached else { return false }
        return project.mediaItem(clip.mediaID)?.hasAudio == true
    }
    func scaleRows(by factor: Double) {
        let scale = min(max(rowScale * factor, Zoom.lowest), Zoom.tallest)
        rowScale = abs(scale - 1) < 0.04 ? 1 : scale       // rests where everything just fits
    }
    func fitAll() { rowScale = 1; fitRequest += 1 }
    func zoom(by factor: Double) {
        pixelsPerFrame = min(max(pixelsPerFrame * factor, Zoom.smallest), Zoom.largest)
    }
}
SIMPLECUT_END
cat > "$WORK/src/VolumeLine.swift" <<'SIMPLECUT_END'
import AppKit
import AVFoundation

/// A place on a clip's volume line. Tied to a moment of the file, so it stays with its sound when the clip is cut, trimmed or sped up.
struct VolumePoint: Codable, Equatable {
    var time: Double              // seconds into the file
    var level: Double             // 1 is unchanged; multiplied by the clip's own volume
}

extension Clip {
    static let loudest = 2.0

    /// How loud the line is at a moment of the file: straight between points, level before the first and after the last.
    func loudness(at time: Double) -> Double {
        guard let first = volumePoints.first, let last = volumePoints.last else { return volume }
        var level = last.level
        if time <= first.time { level = first.level }
        else if let i = volumePoints.firstIndex(where: { $0.time > time }) {
            let a = volumePoints[i - 1], b = volumePoints[i]
            level = a.level + (b.level - a.level) * (time - a.time) / max(0.000_001, b.time - a.time)
        }
        return min(Clip.loudest, max(0, level * volume))
    }
    func moment(atFrame frame: Double, fps: Int) -> Double { sourceStart + (frame - Double(start)) / Double(fps) * speed }
    func frame(of time: Double, fps: Int) -> Double { Double(start) + (time - sourceStart) / speed * Double(fps) }

    /// Points hold their own levels from now on, so they can still be moved when the clip was muted or changed as a whole.
    private mutating func settlePoints() {
        guard volume != 1 else { return }
        for i in volumePoints.indices { volumePoints[i].level = min(Clip.loudest, volumePoints[i].level * volume) }
        volume = 1
    }

    /// Adds a point on the line as it is now, so nothing sounds different until it is moved. Returns its index.
    mutating func addPoint(at time: Double) -> Int {
        let level = loudness(at: time)
        settlePoints()
        volume = 1
        let i = volumePoints.firstIndex { $0.time > time } ?? volumePoints.count
        volumePoints.insert(VolumePoint(time: time, level: level), at: i)
        return i
    }

    /// `room` is the least time to keep between two points.
    mutating func movePoint(_ i: Int, to time: Double, level: Double, room: Double) {
        guard volumePoints.indices.contains(i) else { return }
        settlePoints()
        let low = i > 0 ? volumePoints[i - 1].time + room : -Double.infinity
        let high = i + 1 < volumePoints.count ? volumePoints[i + 1].time - room : Double.infinity
        volumePoints[i] = VolumePoint(time: low < high ? min(high, max(low, time)) : volumePoints[i].time, level: min(Clip.loudest, max(0, level)))
    }

    /// Dragging the line itself: the whole line if it has no points, otherwise the points on either side.
    func movedLine(at time: Double, by change: Double) -> Clip {
        var clip = self
        guard !volumePoints.isEmpty else {
            clip.volume = Clip.settled(volume + change)
            return clip
        }
        clip.settlePoints()
        let next = volumePoints.firstIndex { $0.time > time }
        let ends = [next.map { $0 - 1 } ?? volumePoints.count - 1, next ?? volumePoints.count - 1]
        for i in Set(ends) where volumePoints.indices.contains(i) {
            clip.volumePoints[i].level = min(Clip.loudest, max(0, clip.volumePoints[i].level + change))
        }
        return clip
    }

    /// Rests at exactly 100% when close to it.
    static func settled(_ level: Double) -> Double { abs(level - 1) < 0.025 ? 1 : min(loudest, max(0, level)) }
}

extension Project {
    /// Two projects that match here differ at most in how loud clips are, so playback need not even pause.
    var withoutLoudness: Project {
        func plain(_ clip: Clip) -> Clip { var clip = clip; clip.volume = 1; clip.volumePoints = []; return clip }
        var result = self
        result.main = main.map(plain); result.extra = extra.map(plain); result.audio = audio.map { $0.map(plain) }
        result.markers = []
        return result
    }
}

extension AppModel {
    func removePoint(_ i: Int, of id: UUID) {
        edit { $0.update(id) { if $0.volumePoints.indices.contains(i) { $0.volumePoints.remove(at: i) } } }
    }
    func removeAllPoints() { adjust { $0.volumePoints = [] } }
}
SIMPLECUT_END
cat > "$WORK/src/Waveforms.swift" <<'SIMPLECUT_END'
import AVFoundation

/// The loudness of a file's sound, 100 values a second, measured once in the background and then kept on disk.
struct Waveform {
    static let rate = 100.0
    var peaks: [UInt8] = []

    /// Loudest value between two times in seconds, from 0 to 1.
    func peak(from: Double, to: Double) -> Double {
        let first = max(0, Int(from * Waveform.rate)), last = min(peaks.count, max(first + 1, Int(to * Waveform.rate)))
        guard first < last else { return 0 }
        return Double(peaks[first..<last].max() ?? 0) / 255
    }

    /// Reads the sound at a low rate, which is plenty for a drawing and much quicker.
    static func measure(_ url: URL, progress: (Waveform) async -> Void = { _ in }) async throws -> Waveform {
        let info = try await SourceCache.shared.info(url)
        guard let track = info.audio else { return Waveform() }
        let reader = try AVAssetReader(asset: info.asset)
        let sampleRate = 11_025.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? SimpleCutError("The sound could not be read.") }
        var result = Waveform(peaks: [UInt8](repeating: 0, count: max(1, Int(info.duration * rate) + 1)))
        var samples: [Int16] = []
        var lastReport = Date()
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / 2
            if samples.count < count { samples = [Int16](repeating: 0, count: count) }
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 2, destination: &samples)
            // Measured from where the picture starts, like every other time in a project.
            let start = (CMSampleBufferGetPresentationTimeStamp(buffer) - info.start).seconds
            for i in 0..<count {
                let slot = Int((start + Double(i) / sampleRate) * rate)
                guard slot >= 0, slot < result.peaks.count else { continue }
                let level = UInt8(min(255, Int(samples[i].magnitude) >> 7))
                if level > result.peaks[slot] { result.peaks[slot] = level }
            }
            if Date().timeIntervalSince(lastReport) > 2 { lastReport = Date(); await progress(result) }
        }
        guard reader.status == .completed else { throw reader.error ?? SimpleCutError("The sound could not be read.") }
        return result
    }
}

/// Hands out waveforms to the timeline, working through files one at a time.
@MainActor
final class WaveformStore {
    static let shared = WaveformStore()
    var changed: () -> Void = {}
    private var ready: [String: Waveform] = [:]
    private var requested: Set<String> = []

    func waveform(_ url: URL) -> Waveform? {
        let path = url.path
        if !requested.contains(path) {
            requested.insert(path)
            Task {
                let made = try? await WaveformCache.shared.waveform(url, progress: { await self.finish(path, $0) })
                if let made { finish(path, made) }
            }
        }
        return ready[path]
    }

    private func finish(_ path: String, _ waveform: Waveform) {
        ready[path] = waveform
        changed()
    }
}
SIMPLECUT_END
base64 -D > "$WORK/icon.png" <<'SIMPLECUT_END'
iVBORw0KGgoAAAANSUhEUgAABAAAAAQACAYAAAB/HSuDAAAWfmNhQlgAABZ+anVtYgAAAB5qdW1kYzJwYQARABCAAACqADibcQNjMnBhAAAAFlhqdW1iAAAA
R2p1bWRjMm1hABEAEIAAAKoAOJtxA3VybjpjMnBhOmY5OGJhNDllLTQzMzItNDAyZi1hYTVjLWZhMzNiMWUwODQ2ZQAAAAOTanVtYgAAAClqdW1kYzJhcwAR
ABCAAACqADibcQNjMnBhLmFzc2VydGlvbnMAAAAAuGp1bWIAAABEanVtZGNib3IAEQAQgAAAqgA4m3ETYzJwYS5pbmdyZWRpZW50LnYzAAAAABhjMnNoAcQa
zRET8/178rBhBRpvqgAAAGxjYm9yo2lkYzpmb3JtYXRpaW1hZ2UvcG5namluc3RhbmNlSUR4LHhtcDppaWQ6MzBmZThhOWQtYzI2Ny00ZDkzLTkxYTgtYTE1
NTZjYjgwOGEzbHJlbGF0aW9uc2hpcGhwYXJlbnRPZgAAAeJqdW1iAAAAQWp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuYWN0aW9ucy52MgAAAAAYYzJzaJKt
UHOiO9YISSUfMMb6lNQAAAGZY2JvcqJnYWN0aW9uc4KiZmFjdGlvbmtjMnBhLm9wZW5lZGpwYXJhbWV0ZXJzoWtpbmdyZWRpZW50c4GiY3VybHgtc2VsZiNq
dW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdyZWRpZW50LnYzZGhhc2hYIBqfPaw8zQ0RHMUrmTyxPhGRKK0ha94NJEr4xGAoejWSpGZhY3Rpb254HWNv
bS5hbnRocm9waWMuY2xhdWRlLnByb3ZpZGVkanBhcmFtZXRlcnOheB9jb20uYW50aHJvcGljLm9yaWdpbi1jb25maWRlbmNlZ3Vua25vd25rZGVzY3JpcHRp
b254ZkNsYXVkZSBwcm92aWRlZCB0aGlzIGZpbGUgYXQgdGhlIHJlcXVlc3Qgb2YgYSB1c2VyIGFuZCBtYXkgaGF2ZSBjcmVhdGVkIG9yIG1vZGlmaWVkIHRo
ZSBmaWxlIGNvbnRlbnRzLm1zb2Z0d2FyZUFnZW50oWRuYW1lZkNsYXVkZXJhbGxBY3Rpb25zSW5jbHVkZWT1AAAAyGp1bWIAAABAanVtZGNib3IAEQAQgAAA
qgA4m3ETYzJwYS5oYXNoLmRhdGEAAAAAGGMyc2ijemhuZ6wyAPj2d99OEdC2AAAAgGNib3KlY2FsZ2ZzaGEyNTZjcGFkTQAAAAAAAAAAAAAAAABkaGFzaFgg
BhRAPa8D2WN/Pz2ofBIeqT2X6QsCD2NEpujzmdNs4tJkbmFtZW5qdW1iZiBtYW5pZmVzdGpleGNsdXNpb25zgaJlc3RhcnQYIWZsZW5ndGgZFooAAAI+anVt
YgAAACdqdW1kYzJjbAARABCAAACqADibcQNjMnBhLmNsYWltLnYyAAAAAg9jYm9ypWNhbGdmc2hhMjU2aXNpZ25hdHVyZXhNc2VsZiNqdW1iZj0vYzJwYS91
cm46YzJwYTpmOThiYTQ5ZS00MzMyLTQwMmYtYWE1Yy1mYTMzYjFlMDg0NmUvYzJwYS5zaWduYXR1cmVqaW5zdGFuY2VJRHgseG1wOmlpZDo1OTJkZTczMy00
YjEzLTQ5MjQtOTUxYy1iZTBhYzgyMjQ4ODVyY3JlYXRlZF9hc3NlcnRpb25zg6JjdXJseC1zZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmluZ3Jl
ZGllbnQudjNkaGFzaFggGp89rDzNDREcxSuZPLE+EZEorSFr3g0kSvjEYCh6NZKiY3VybHgqc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5hY3Rp
b25zLnYyZGhhc2hYIDJ3Obq9JhDuZ7AxykgVEU6soNzM4NdsM8BYmhwBPginomN1cmx4KXNlbGYjanVtYmY9YzJwYS5hc3NlcnRpb25zL2MycGEuaGFzaC5k
YXRhZGhhc2hYIBbRkQyfMMfSz6EX69UvOvXAYdXF4UWk+zHYAKojxcqQdGNsYWltX2dlbmVyYXRvcl9pbmZvo2RuYW1lb0FudGhyb3BpYyBGaWxlc2d2ZXJz
aW9uZTEuMC4wa3NwZWNWZXJzaW9uZTIuNC4wAAAQOGp1bWIAAAAoanVtZGMyY3MAEQAQgAAAqgA4m3EDYzJwYS5zaWduYXR1cmUAAAAQCGNib3LShFkCEqIB
JhghWQIKMIICBjCCAY2gAwIBAgIUQOWgCu7COdC+uIP6BkIFPWdVEwAwCgYIKoZIzj0EAwMwSTEXMBUGA1UEChMOQW50aHJvcGljLCBQQkMxLjAsBgNVBAMT
JUFudGhyb3BpYyBDb250ZW50IENyZWRlbnRpYWxzIFJvb3QgQ0EwHhcNMjYwODA3MTg0MzU2WhcNMjgwODA2MTk0MzU2WjBEMRcwFQYDVQQKEw5BbnRocm9w
aWMsIFBCQzEpMCcGA1UEAxMgQW50aHJvcGljIENsYXVkZSBDb250ZW50IFNpZ25pbmcwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASYegpry1AYBRTVNL1C
pTlbROnY3dey+UrsF9C3phYrATN3ZHf93Mo8RQN0KOUuOn19P4oWNFWe5n2/She9N7eTo1gwVjAOBgNVHQ8BAf8EBAMCB4AwFQYDVR0lBA4wDAYKKwYBBAGD
6F4CATAMBgNVHRMBAf8EAjAAMB8GA1UdIwQYMBaAFM5R4gSBTmRbI/jjxM+aPpzB11zCMAoGCCqGSM49BAMDA2cAMGQCMDFzHRSeAXrSy1WOzkbhPZ6Km2wG
TmZ/2gK18k8BQGXyqz88Rdrz6CTX9flAnYNVxgIwcF9c3fVhqmJKpi+UhasNUMko69cyX6STPfta3Q8EjyzDjzoyrol46FP6VFHhvUcJoWNwYWRZDZ4AAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD2WEBET4QNjA60yAdZ2KgVd3/Dauk5VzErp8cm
ob1FTU4I9seVMQ+3AJqXEv2IkwNA9fG5vnPUkvUKLRyIZD/dojGecO7L6QAAc4dJREFUeF7t/Qm8XddZH/w/a+9zNXmQh8QhiSzZjjPJskPihACBXiBAyPt2
oIMoLfD/MzSQMrTQltIWqEmBFmiZSkMJY1toG1BSStoCgYTkMpVABuJBsYMjW0MGO55kWeM9e6/3s/Y5V5Jt2dZwh33O+X4/3CBrODrnXt199vqt53lWBAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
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
SIMPLECUT_END

cat > "$NEW/Contents/Info.plist" <<'SIMPLECUT_END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.simplecut.SimpleCut</string>
  <key>CFBundleName</key><string>SimpleCut</string>
  <key>CFBundleExecutable</key><string>SimpleCut</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.8</string>
  <key>CFBundleVersion</key><string>25</string>
  <key>CFBundleDevelopmentRegion</key><string>en-GB</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>SimpleCut uses the microphone to record your voice-over.</string>
  <key>NSDesktopFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Desktop.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Documents folder.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from your Downloads folder.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>SimpleCut opens the videos, music and pictures you add from external drives.</string>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>app.simplecut.project</string>
    <key>UTTypeDescription</key><string>SimpleCut Project</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>simplecut</string></array></dict>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>SimpleCut Project</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>app.simplecut.project</string></array>
  </dict></array>
</dict></plist>
SIMPLECUT_END

# One program for each kind of Mac, compiled side by side and then joined.
compile() {
  "$TOOLS/usr/bin/swiftc" -sdk "$SDK" -target $1-apple-macos13.0 -swift-version 5 -parse-as-library \
    -O -whole-module-optimization -num-threads "$(sysctl -n hw.physicalcpu)" -module-name SimpleCut \
    "$WORK"/src/*.swift -o "$WORK/SimpleCut-$1" > "$WORK/log-$1" 2>&1
}
print "Compiling for Intel and Apple silicon with ${SDK:t} (this can take several minutes on an older Mac)…"
compile x86_64 &
intel_job=$!
compile arm64 &
apple_job=$!
broken=()
wait $intel_job || broken+=(x86_64)
wait $apple_job || broken+=(arm64)
for chip in $broken; do
  print "\nFor $chip:"
  grep -A3 "error:" "$WORK/log-$chip" || cat "$WORK/log-$chip"
done
(( $#broken == 0 )) || fail "The app did not compile. Please send the lines above."
"$TOOLS/usr/bin/lipo" -create "$WORK/SimpleCut-x86_64" "$WORK/SimpleCut-arm64" -output "$NEW/Contents/MacOS/SimpleCut"

print "Making the icon…"
for size in 16 32 128 256 512; do
  sips -z $size $size "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}.png" > /dev/null
  sips -z $((size * 2)) $((size * 2)) "$WORK/icon.png" --out "$WORK/icon.iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$WORK/icon.iconset" -o "$NEW/Contents/Resources/AppIcon.icns"

print "Signing…"
xattr -cr "$NEW"
codesign --force --sign - "$NEW" 2> /dev/null
codesign --verify --strict --all-architectures "$NEW" || fail "The app could not be signed."
ARCHS=$("$TOOLS/usr/bin/lipo" -archs "$NEW/Contents/MacOS/SimpleCut")
[[ " $ARCHS " == *" x86_64 "* && " $ARCHS " == *" arm64 "* ]] || fail "The app does not contain both versions (found: $ARCHS)."
print "Contains: $ARCHS"

print "Making the disk image…"
ln -s /Applications "$WORK/disk/Applications"
hdiutil create -quiet -volname SimpleCut -srcfolder "$WORK/disk" -format UDZO "$WORK/SimpleCut.dmg"

# Everything worked, so the previous version can now be replaced.
rm -rf "$APP"
ditto "$NEW" "$APP"
mv -f "$WORK/SimpleCut.dmg" "$DMG"
print "\nDone:\n  $APP\n  $DMG"

if [[ ${1:-} != --no-test ]]; then
  print "\nTesting on this Mac (macOS $(sw_vers -productVersion), $(sysctl -n hw.model))…"
  "$APP/Contents/MacOS/SimpleCut" --self-test 2> /dev/null || print "\nSome checks failed. Please send the lines above."
fi
