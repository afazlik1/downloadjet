import Foundation

public struct DownloadSpeedSample: Identifiable, Sendable {
    public var id: TimeInterval { time }
    public let time: TimeInterval
    public let bytesPerSecond: Double
}

/// Samples received payload bytes over a rolling window using elapsed monotonic
/// time, independently of cached progress, range retries, and final file
/// assembly. Every tick recomputes each rate over the last `window` seconds —
/// so a burst keeps contributing for exactly the window and stale bytes from a
/// stall fall out quickly — then smooths the result with an exponential moving
/// average for display. `speeds`/`totalSpeed` remain the raw window rates.
public struct DownloadSpeedHistory: Sendable {
    public static let interval: TimeInterval = 0.20
    public static let duration: TimeInterval = 30
    public static let sampleLimit = Int((duration / interval).rounded()) + 1
    // Rolling measurement window; smoothing and decay tuned for the tick rate.
    private static let window: TimeInterval = 0.5
    private static let smoothing = 0.15
    private static let decay = 0.5
    private static let floor: Double = 1024
    public private(set) var samples: [DownloadSpeedSample]
    public private(set) var speeds: [UUID: Double] = [:]
    public private(set) var smoothSpeeds: [UUID: Double] = [:]
    public private(set) var smoothTotalSpeed: Double = 0
    public private(set) var totalSpeed: Double = 0
    private var ticks: [UUID: [(time: TimeInterval, bytes: Double)]] = [:]

    public init(now: TimeInterval) {
        samples = (0..<Self.sampleLimit).map {
            DownloadSpeedSample(time: now - Self.duration + Double($0) * Self.interval, bytesPerSecond: 0)
        }
    }
    /// Record bytes with their arrival time; the rolling window filters on it.
    public mutating func record(_ bytes: Double, for id: UUID, at time: TimeInterval) {
        guard bytes > 0 else { return }
        ticks[id, default: []].append((time, bytes))
    }
    public mutating func sample(at now: TimeInterval) {
        var rates: [UUID: Double] = [:]
        for (id, history) in ticks {
            let kept = history.filter { $0.time >= now - Self.window }
            ticks[id] = kept
            let bytes = kept.reduce(0) { $0 + $1.bytes }
            if bytes > 0 { rates[id] = bytes / Self.window }
        }
        ticks = ticks.filter { !$0.value.isEmpty }
        speeds = rates
        totalSpeed = rates.values.reduce(0, +)
        var smooth = smoothSpeeds
        for (id, speed) in rates {
            let previous = smooth[id] ?? 0
            smooth[id] = previous + (speed - previous) * Self.smoothing
        }
        for id in Array(smooth.keys) where rates[id] == nil {
            let faded = (smooth[id] ?? 0) * Self.decay
            if faded < Self.floor { smooth.removeValue(forKey: id) } else { smooth[id] = faded }
        }
        smoothSpeeds = smooth
        if totalSpeed > 0 {
            smoothTotalSpeed += (totalSpeed - smoothTotalSpeed) * Self.smoothing
        } else {
            smoothTotalSpeed *= Self.decay
            if smoothTotalSpeed < Self.floor || smoothSpeeds.isEmpty { smoothTotalSpeed = 0 }
        }
        samples.removeAll { $0.time < now - Self.duration }
        if samples.isEmpty {
            samples.append(DownloadSpeedSample(time: now - Self.duration, bytesPerSecond: 0))
        }
        samples.append(DownloadSpeedSample(time: now, bytesPerSecond: smoothTotalSpeed))
        // Bound memory even if a caller samples more frequently than the UI timer.
        if samples.count > Self.sampleLimit { samples.removeFirst(samples.count - Self.sampleLimit) }
    }
    /// Drop a finished or removed item so its speeds never resurface.
    public mutating func clearSpeeds(for id: UUID) {
        ticks[id] = nil
        smoothSpeeds[id] = nil
        if smoothSpeeds.isEmpty { smoothTotalSpeed = 0 }
    }
}
