import Foundation
import CoreGraphics

public struct GazeSampleRecord: Codable, Sendable, Equatable {
    public var time: TimeInterval
    /// Mapped gaze point, global screen pixels (top-left origin).
    public var point: CGPoint
    public var features: GazeFeatures

    public init(time: TimeInterval, point: CGPoint, features: GazeFeatures) {
        self.time = time; self.point = point; self.features = features
    }
}

/// A stable gaze estimate taken from the moments before an action.
public struct Fixation: Codable, Sendable, Equatable {
    public var point: CGPoint
    /// Per-axis dispersion (px) of the samples, at least the model floor.
    public var sigma: Double
    /// Median features over the fixation, used as the training input.
    public var features: GazeFeatures
    public var sampleCount: Int
    public var start: TimeInterval
    public var end: TimeInterval
}

/// Short in-memory ring buffer of recent gaze samples. Nothing here is
/// persisted unless an interaction event commits it.
public struct GazeHistory: Sendable {
    public var retention: TimeInterval
    public private(set) var samples: [GazeSampleRecord] = []

    public init(retention: TimeInterval = 3.0) {
        self.retention = retention
    }

    public mutating func append(_ s: GazeSampleRecord) {
        samples.append(s)
        let cutoff = s.time - retention
        if let first = samples.firstIndex(where: { $0.time >= cutoff }), first > 0 {
            samples.removeFirst(first)
        }
    }

    public mutating func removeAll() { samples.removeAll() }

    public func samples(from start: TimeInterval, to end: TimeInterval) -> [GazeSampleRecord] {
        samples.filter { $0.time >= start && $0.time <= end }
    }

    /// Fixation ending `guardInterval` before `onset`, over `window` seconds.
    /// If a saccade happened inside the window, only the last stable cluster
    /// (samples within `clusterRadius` px of the most recent ones) is used.
    public func fixation(before onset: TimeInterval, window: TimeInterval = 0.3,
                         guardInterval: TimeInterval = 0.03, clusterRadius: Double = 120,
                         minSamples: Int = 3, sigmaFloor: Double = 20) -> Fixation? {
        let end = onset - guardInterval
        let inWindow = samples(from: end - window, to: end)
        guard inWindow.count >= minSamples else { return nil }

        let tail = inWindow.suffix(3)
        let anchor = CGPoint(x: Self.median(tail.map { Double($0.point.x) }),
                             y: Self.median(tail.map { Double($0.point.y) }))
        var cluster: [GazeSampleRecord] = []
        for s in inWindow.reversed() {
            if hypot(Double(s.point.x - anchor.x), Double(s.point.y - anchor.y)) > clusterRadius { break }
            cluster.append(s)
        }
        cluster.reverse()
        guard cluster.count >= minSamples else { return nil }

        let xs = cluster.map { Double($0.point.x) }, ys = cluster.map { Double($0.point.y) }
        let mx = Self.median(xs), my = Self.median(ys)
        let mad = Self.median(zip(xs, ys).map { hypot($0 - mx, $1 - my) }) * 1.4826
        let f = cluster.map(\.features)
        let features = GazeFeatures(
            rawX: Self.median(f.map(\.rawX)), rawY: Self.median(f.map(\.rawY)),
            yaw: Self.median(f.map(\.yaw)), pitch: Self.median(f.map(\.pitch)),
            originX: Self.median(f.map(\.originX)), originY: Self.median(f.map(\.originY)),
            originZ: Self.median(f.map(\.originZ)))
        return Fixation(point: CGPoint(x: mx, y: my), sigma: max(sigmaFloor, mad),
                        features: features, sampleCount: cluster.count,
                        start: cluster.first!.time, end: cluster.last!.time)
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return .nan }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

/// One-Euro filter (Casiez et al. 2012): low jitter at fixation, low lag
/// during saccades.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var dCutoff: Double
    private var x: Double?
    private var dx: Double = 0
    private var lastT: TimeInterval?

    public init(minCutoff: Double = 1.0, beta: Double = 0.02, dCutoff: Double = 1.0) {
        self.minCutoff = minCutoff; self.beta = beta; self.dCutoff = dCutoff
    }

    public mutating func reset() { x = nil; lastT = nil; dx = 0 }

    public mutating func filter(_ value: Double, at t: TimeInterval) -> Double {
        guard let prev = x, let pt = lastT, t > pt else {
            x = value; lastT = t; return value
        }
        let dt = t - pt
        let a = { (cutoff: Double) -> Double in
            let tau = 1.0 / (2 * .pi * cutoff)
            return 1.0 / (1.0 + tau / dt)
        }
        let rawDx = (value - prev) / dt
        dx += a(dCutoff) * (rawDx - dx)
        let cutoff = minCutoff + beta * abs(dx)
        let out = prev + a(cutoff) * (value - prev)
        x = out; lastT = t
        return out
    }
}
