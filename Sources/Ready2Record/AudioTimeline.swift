import Foundation

/// Maps contiguous encoded PCM to the source's host-clock timeline. No audio content is logged.
/// Ten-second pieces bound the effect of changing device clock rates; gaps are separate pieces.
struct AudioTimeline: Codable, Sendable {
    struct Segment: Codable, Sendable {
        var pcmStart: Double
        var pcmDuration: Double
        var hostStart: Double
        var hostDuration: Double
    }
    private(set) var segments: [Segment] = []
    private(set) var sampleCount: Int64 = 0
    private(set) var bufferCount = 0
    private(set) var pcmDuration = 0.0
    private(set) var firstPTS: Double?
    private(set) var lastPTS: Double?
    private(set) var lastEndPTS: Double?
    private(set) var sampleRate = 0.0
    private(set) var discontinuities = 0
    private(set) var formatChanges = 0
    private var format: String?

    mutating func append(pts: Double, frames: Int, rate: Double, sourceDuration: Double, format: String) throws {
        guard pts.isFinite, rate.isFinite, rate > 0, frames > 0,
              sourceDuration.isFinite, sourceDuration > 0 else {
            throw RecorderError.invalidAudioBuffer("Ungültige Audio-Zeitachse.")
        }
        if let lastPTS, pts <= lastPTS {
            throw RecorderError.invalidAudioBuffer("Die Audio-Zeitstempel laufen rückwärts.")
        }
        let duration = Double(frames) / rate
        let gap = lastEndPTS.map { pts - $0 } ?? 0
        // Do not hide a timestamp reset by stretching a recording or overlapping its audio.
        guard gap >= -0.002 else {
            throw RecorderError.invalidAudioBuffer("Die Audio-Uhr ist zurückgesprungen. Die Einzelspuren bleiben erhalten.")
        }
        let changed = self.format != nil && self.format != format
        if changed { formatChanges += 1 }
        if gap > 0.002 { discontinuities += 1 }
        if !segments.isEmpty {
            let index = segments.count - 1
            if gap <= 0.002 {
                // The following source timestamp measures the actual duration, in either direction.
                segments[index].hostDuration = pts - segments[index].hostStart
            }
            if gap > 0.002 || segments[index].pcmDuration >= 10 {
                segments.append(Segment(pcmStart: pcmDuration, pcmDuration: 0, hostStart: pts, hostDuration: 0))
            }
        } else {
            segments.append(Segment(pcmStart: 0, pcmDuration: 0, hostStart: pts, hostDuration: 0))
        }
        let index = segments.count - 1
        segments[index].pcmDuration += duration
        segments[index].hostDuration = pts + sourceDuration - segments[index].hostStart
        firstPTS = firstPTS ?? pts
        lastPTS = pts
        lastEndPTS = pts + sourceDuration
        sampleCount += Int64(frames)
        bufferCount += 1
        pcmDuration += duration
        sampleRate = rate
        self.format = format
    }
}
