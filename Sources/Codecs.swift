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
    private static var hasHardware: Bool {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[CFString: Any]] else { return false }
        return encoders.contains {
            ($0[kVTVideoEncoderList_CodecType] as? UInt32) == kCMVideoCodecType_HEVC
                && ($0[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool) == true
        }
    }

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
