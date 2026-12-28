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
