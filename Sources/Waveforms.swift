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
