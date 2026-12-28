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
