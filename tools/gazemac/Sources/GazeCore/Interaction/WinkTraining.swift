import Foundation

/// One eye-closure episode: a contiguous run of frames where either eye's
/// normalized closure exceeded `start`.
public struct ClosureEpisode: Codable, Sendable, Equatable {
    public var start: Double
    public var duration: Double
    public var leftPeak: Float
    public var rightPeak: Float
    /// Highest score of the *less* closed eye while the more closed eye was
    /// above half its peak: how much the "open" eye droops during a wink.
    public var otherMax: Float
    /// Time the more closed eye spent at or above half its peak.
    public var holdDuration: Double

    public var closingSide: WinkSide { leftPeak >= rightPeak ? .left : .right }
    public var closingPeak: Float { max(leftPeak, rightPeak) }
    public var weakerPeak: Float { min(leftPeak, rightPeak) }
}

/// Personalizes wink thresholds from a short guided session: a few left
/// winks, a few right winks, a few natural blinks. MediaPipe's blink scores
/// differ a lot between people, lighting and eyelids; fixed thresholds
/// either miss winks or click on blinks.
public enum WinkTraining {
    /// Splits a stream of normalized (left, right) scores into episodes.
    public static func episodes(_ frames: [(t: Double, l: Float, r: Float)], start: Float = 0.3) -> [ClosureEpisode] {
        var out: [ClosureEpisode] = []
        var cur: [(t: Double, l: Float, r: Float)] = []
        func flush() {
            guard cur.count >= 2 else { cur = []; return }
            let lp = cur.map(\.l).max()!, rp = cur.map(\.r).max()!
            let leftCloses = lp >= rp
            let peak = max(lp, rp)
            let held = cur.filter { (leftCloses ? $0.l : $0.r) >= peak / 2 }
            let other = held.map { leftCloses ? $0.r : $0.l }.max() ?? 0
            let hold = held.count >= 2 ? held.last!.t - held.first!.t + (cur[1].t - cur[0].t) : 0
            out.append(ClosureEpisode(start: cur[0].t, duration: cur.last!.t - cur[0].t, leftPeak: lp, rightPeak: rp,
                                      otherMax: other, holdDuration: hold))
            cur = []
        }
        for f in frames {
            if max(f.l, f.r) >= start { cur.append(f) } else { flush() }
        }
        flush()
        return out
    }

    public struct Result: Sendable {
        public var config: WinkDetector.Config
        public var summary: String
        public var ok: Bool
    }

    /// Derives thresholds that accept the recorded winks with margin and
    /// reject the recorded blinks. Uses medians and ratios rather than the
    /// most extreme sample, so everyday winks (often weaker, with more
    /// droop of the other eye than in a focused setup) still register.
    public static func fit(leftPhase: [ClosureEpisode], rightPhase: [ClosureEpisode], blinkPhase: [ClosureEpisode],
                           base: WinkDetector.Config) -> Result {
        var c = base
        func winksIn(_ eps: [ClosureEpisode]) -> [ClosureEpisode] {
            eps.filter { $0.closingPeak >= 0.25 && $0.otherMax / $0.closingPeak <= 0.85 && $0.holdDuration >= 0.06 }
        }
        func median(_ v: [Float]) -> Float { let s = v.sorted(); return s[s.count / 2] }
        func pct(_ v: [Float], _ p: Double) -> Float { let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
        var lw = winksIn(leftPhase), rw = winksIn(rightPhase)
        guard lw.count >= 2, rw.count >= 2 else {
            return Result(config: base, summary: "Detected \(lw.count) left and \(rw.count) right winks; need 2+ each. Try firmer winks.", ok: false)
        }

        // MediaPipe's left/right may be mirrored relative to the user.
        let leftAsRight = lw.filter { $0.closingSide == .right }.count
        let rightAsLeft = rw.filter { $0.closingSide == .left }.count
        let mirrored = leftAsRight > lw.count / 2 && rightAsLeft > rw.count / 2
        if mirrored { c.swapEyes.toggle() }
        // Keep only episodes where the requested eye actually closed (in the
        // detector's frame of reference after a possible swap).
        let wantL: WinkSide = mirrored ? .right : .left, wantR: WinkSide = mirrored ? .left : .right
        lw = lw.filter { $0.closingSide == wantL }
        rw = rw.filter { $0.closingSide == wantR }
        guard lw.count >= 2, rw.count >= 2 else {
            return Result(config: base, summary: "Winks used the wrong eye too often; try again.", ok: false)
        }

        let lPeak = median(lw.map(\.closingPeak)), rPeak = median(rw.map(\.closingPeak))
        let lClosed = min(0.6, max(0.18, 0.55 * lPeak)), rClosed = min(0.6, max(0.18, 0.55 * rPeak))
        // Detector "left" = the eye the user calls left after the swap.
        c.closedThreshold = mirrored ? rClosed : lClosed
        c.closedThresholdRight = mirrored ? lClosed : rClosed

        let winks = lw + rw
        let ratios = winks.map { $0.otherMax / $0.closingPeak }
        let gaps = winks.map { $0.closingPeak - $0.otherMax }
        let blinks = blinkPhase.filter { $0.weakerPeak >= 0.2 }
        let blinkRatios = blinks.map { $0.weakerPeak / $0.closingPeak }
        var note: String
        if blinkRatios.isEmpty {
            c.maxOtherRatio = min(0.85, max(0.6, pct(ratios, 0.9) + 0.1))
            note = "no blinks recorded"
        } else {
            let hiWink = pct(ratios, 0.9), loBlink = pct(blinkRatios, 0.1)
            c.maxOtherRatio = min(0.88, max(0.55, hiWink < loBlink ? (hiWink + loBlink) / 2 : loBlink - 0.03))
            note = String(format: "other/wink eye ratio: winks ≤ %.2f, blinks ≥ %.2f", hiWink, loBlink)
        }
        c.minAsymmetry = min(0.25, max(0.06, 0.45 * median(gaps)))
        c.otherEyeMax = 0.9
        c.minHold = min(0.2, max(0.08, 0.5 * Double(median(winks.map { Float($0.holdDuration) }))))
        c.openThreshold = max(0.2, min(c.closedThreshold, c.closedThresholdRight) * 0.9)

        let summary = String(format: "%d winks, %d blinks. Closed ≥ %.2f (L) / %.2f (R), other eye ≤ %.0f%% of winking eye, gap ≥ %.2f, hold ≥ %.0f ms%@. %@",
                             winks.count, blinks.count, c.closedThreshold, c.closedThresholdRight, c.maxOtherRatio * 100,
                             c.minAsymmetry, c.minHold * 1000, mirrored ? ", eyes mirrored" : "", note)
        return Result(config: c, summary: summary, ok: true)
    }
}
