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
