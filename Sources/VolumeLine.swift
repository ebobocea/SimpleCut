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
