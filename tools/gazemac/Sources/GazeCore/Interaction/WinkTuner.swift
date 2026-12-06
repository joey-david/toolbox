import Foundation

/// An eye-closure episode with what it really was.
public struct LabeledEpisode: Codable, Sendable, Equatable {
    public var episode: ClosureEpisode
    /// .left / .right wink, or nil = not a wink (blink, squint, reading).
    public var truth: WinkSide?
    /// "explicit" (correction center) or "implicit" (unflagged click, blink).
    public var source: String
    public var time: Date
    public var weight: Double

    public init(episode: ClosureEpisode, truth: WinkSide?, source: String, time: Date = Date(), weight: Double) {
        self.episode = episode; self.truth = truth; self.source = source; self.time = time; self.weight = weight
    }
}

/// Re-fits wink thresholds to every labeled episode: picks the thresholds
/// that minimize weighted misclassification (false clicks cost more than
/// missed winks), staying close to the current settings when tied.
public enum WinkTuner {
    /// Episode-level approximation of the frame-level detector.
    public static func classify(_ e: ClosureEpisode, _ c: WinkDetector.Config) -> WinkSide? {
        for side in [WinkSide.left, .right] {
            let peak = side == .left ? e.leftPeak : e.rightPeak
            let other = side == .left ? e.rightPeak : e.leftPeak
            // otherMax is measured while the more-closed eye is held; use it
            // when this side is that eye, else the other eye's peak.
            let o = e.closingSide == side ? e.otherMax : other
            if peak >= c.closed(side) && peak - o >= c.minAsymmetry && o <= c.maxOtherRatio * peak
                && o < c.otherEyeMax && e.holdDuration >= c.minHold * 0.8 {
                return side
            }
        }
        return nil
    }

    public struct Report: Sendable {
        public var config: WinkDetector.Config
        public var errorsBefore: Double
        public var errorsAfter: Double
        public var summary: String
    }

    public static let falsePositiveCost = 1.5

    static func cost(_ data: [LabeledEpisode], _ c: WinkDetector.Config) -> Double {
        data.reduce(0) { acc, d in
            let p = classify(d.episode, c)
            if p == d.truth { return acc }
            return acc + d.weight * (d.truth == nil ? falsePositiveCost : 1)
        }
    }

    public static func tune(_ data: [LabeledEpisode], current: WinkDetector.Config) -> Report? {
        guard data.contains(where: { $0.source == "explicit" }) || data.count >= 10 else { return nil }
        let before = cost(data, current)
        var best = current, bestScore = before
        func dist(_ c: WinkDetector.Config) -> Double {
            Double(abs(c.closedThreshold - current.closedThreshold) + abs(c.closedThresholdRight - current.closedThresholdRight)
                   + abs(c.maxOtherRatio - current.maxOtherRatio) + abs(c.minAsymmetry - current.minAsymmetry))
        }
        let closedGrid = stride(from: Float(0.14), through: 0.6, by: 0.02).map { $0 }
        let ratioGrid = stride(from: Float(0.5), through: 0.9, by: 0.05).map { $0 }
        let gapGrid = stride(from: Float(0.04), through: 0.26, by: 0.02).map { $0 }
        // Left and right thresholds interact only through ratio/gap, so
        // search ratio×gap jointly and each side's threshold separately.
        for ratio in ratioGrid {
            for gap in gapGrid {
                var c = current
                c.maxOtherRatio = ratio; c.minAsymmetry = gap
                for side in [WinkSide.left, .right] {
                    var bestT = side == .left ? c.closedThreshold : c.closedThresholdRight
                    var bestS = Double.infinity
                    for t in closedGrid {
                        if side == .left { c.closedThreshold = t } else { c.closedThresholdRight = t }
                        let s = cost(data, c) + 0.05 * Double(abs(t - (side == .left ? current.closedThreshold : current.closedThresholdRight)))
                        if s < bestS - 1e-9 { bestS = s; bestT = t }
                    }
                    if side == .left { c.closedThreshold = bestT } else { c.closedThresholdRight = bestT }
                }
                let score = cost(data, c) + 0.05 * dist(c)
                if score < bestScore + 0.05 * dist(best) - 1e-9 { best = c; bestScore = cost(data, c) }
            }
        }
        best.openThreshold = max(0.2, min(best.closedThreshold, best.closedThresholdRight) * 0.9)
        let after = cost(data, best)
        let summary = String(format: "closed L %.2f→%.2f R %.2f→%.2f, other ≤ %.0f%%→%.0f%%, gap %.2f→%.2f; errors %.1f→%.1f",
                             current.closedThreshold, best.closedThreshold, current.closedThresholdRight, best.closedThresholdRight,
                             current.maxOtherRatio * 100, best.maxOtherRatio * 100, current.minAsymmetry, best.minAsymmetry,
                             before, after)
        return Report(config: best, errorsBefore: before, errorsAfter: after, summary: summary)
    }
}
