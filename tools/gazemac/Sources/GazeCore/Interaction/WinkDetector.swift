import Foundation

public enum WinkSide: String, Codable, Sendable {
    case left, right
}

public struct WinkEvent: Equatable, Sendable {
    public let side: WinkSide
    /// Last time the winking eye was still open. Gaze must be sampled
    /// before this: closing one eye distorts the face and the gaze estimate.
    public let onset: TimeInterval
    /// When the wink was confirmed (and the click should happen).
    public let confirmed: TimeInterval
}

/// Temporal state machine separating deliberate unilateral winks from
/// ordinary bilateral blinks, using MediaPipe eyeBlinkLeft/Right scores
/// (normalized against each eye's learned resting score).
///
/// Many people's open eye droops when they wink (its score rising to
/// 0.3–0.5), so a wink is defined *relatively*: the winking eye is closed
/// past its own threshold, and the other eye is clearly less closed (by a
/// gap and by a ratio). A blink is both eyes closing about equally. The wink
/// must be wink-like for `minHold` (brief dips are tolerated); it is aborted
/// as soon as both eyes are closed about equally. After firing, both eyes
/// must reopen and the cooldown pass, so one wink can't click twice.
public struct WinkDetector: Sendable {
    public struct Config: Codable, Sendable, Equatable {
        /// Normalized closure at or above which the left eye counts as closed.
        public var closedThreshold: Float = 0.32
        /// Same for the right eye (people often wink one side more weakly).
        public var closedThresholdRight: Float = 0.32
        /// Both eyes below this count as open (re-arm condition).
        public var openThreshold: Float = 0.3
        /// Score below which the eye is still fully open (onset tracking).
        public var onsetThreshold: Float = 0.25
        /// Hard cap on the other eye (loose; the ratio does the real work).
        public var otherEyeMax: Float = 0.85
        /// The other eye may be at most this fraction of the winking eye.
        /// Blinks sit at ~0.85–1.2; coupled winks at ~0.2–0.75.
        public var maxOtherRatio: Float = 0.8
        /// Required gap between the winking and the other eye.
        public var minAsymmetry: Float = 0.12
        /// Wink-like time needed before the click fires.
        public var minHold: TimeInterval = 0.1
        /// Dips shorter than this don't end a wink.
        public var dipTolerance: TimeInterval = 0.1
        public var cooldown: TimeInterval = 0.45
        /// Set if MediaPipe's left/right are mirrored for this camera.
        public var swapEyes: Bool = false
        /// Track each eye's resting "open" score and measure closure relative
        /// to it. Lighting, glasses and posture shift the open-eye blink
        /// score (0.05 in daylight can become 0.35+ in dim light), which
        /// would otherwise stop the detector from ever re-arming.
        public var adaptBaseline: Bool = true
        public var baselineRate: Float = 0.01
        public var maxBaseline: Float = 0.45
        public init() {}

        public func closed(_ side: WinkSide) -> Float {
            side == .left ? closedThreshold : closedThresholdRight
        }
    }

    enum State: Equatable {
        case armed
        /// `good` = accumulated wink-like time; `peakOther` for diagnostics.
        case holding(WinkSide, since: TimeInterval, lastT: TimeInterval, lastGood: TimeInterval,
                     good: TimeInterval, peak: Float, peakOther: Float)
        case waitReopen
    }

    public var config: Config
    private(set) var state: State = .waitReopen
    private var cooldownUntil: TimeInterval = -.infinity
    private var lastOpen: [WinkSide: TimeInterval] = [:]
    public private(set) var baseline: (left: Float, right: Float) = (0.05, 0.05)
    /// Baseline-normalized scores of the last frame (after swapEyes).
    public private(set) var normalized: (left: Float, right: Float) = (0, 0)
    /// Why the last closure episode ended the way it did (diagnostics).
    public private(set) var lastDecision: String?

    public init(config: Config = Config()) {
        self.config = config
    }

    /// Is this frame a wink of `side`? (c = that eye, o = the other eye)
    public func isWinkLike(_ side: WinkSide, closing c: Float, other o: Float) -> Bool {
        c >= config.closed(side) && c - o >= config.minAsymmetry
            && o <= config.maxOtherRatio * c && o < config.otherEyeMax
    }

    /// Feeds one frame. `allowed` = false (face lost, extreme head pose,
    /// paused) resets the machine; nothing fires until eyes reopen.
    public mutating func update(time t: TimeInterval, left rawL: Float, right rawR: Float,
                                allowed: Bool = true) -> WinkEvent? {
        let (sl, sr) = config.swapEyes ? (rawR, rawL) : (rawL, rawR)
        if config.adaptBaseline && allowed {
            // Learn from resting open eyes: near the current baseline, or
            // symmetric and only partly closed (dim light, squinting). Winks
            // are asymmetric and full blinks exceed 0.6, so neither counts.
            let resting = sl < baseline.left + 0.2 && sr < baseline.right + 0.2
            let symmetricPartial = abs(sl - sr) < 0.15 && max(sl, sr) < 0.6
            if resting || symmetricPartial {
                baseline.left = min(config.maxBaseline, baseline.left + config.baselineRate * (sl - baseline.left))
                baseline.right = min(config.maxBaseline, baseline.right + config.baselineRate * (sr - baseline.right))
            }
        }
        let l = config.adaptBaseline ? Self.normalize(sl, baseline.left) : sl
        let r = config.adaptBaseline ? Self.normalize(sr, baseline.right) : sr
        normalized = (l, r)
        if l < config.onsetThreshold { lastOpen[.left] = t }
        if r < config.onsetThreshold { lastOpen[.right] = t }
        guard allowed else {
            state = .waitReopen
            return nil
        }

        switch state {
        case .waitReopen:
            if l < config.openThreshold && r < config.openThreshold && t >= cooldownUntil {
                state = .armed
            }
            return nil

        case .armed:
            if isWinkLike(.left, closing: l, other: r) {
                state = .holding(.left, since: t, lastT: t, lastGood: t, good: 0, peak: l, peakOther: r)
            } else if isWinkLike(.right, closing: r, other: l) {
                state = .holding(.right, since: t, lastT: t, lastGood: t, good: 0, peak: r, peakOther: l)
            } else if l >= config.closedThreshold && r >= config.closedThresholdRight {
                state = .waitReopen
                lastDecision = String(format: "blink (L %.2f R %.2f, ratio %.2f)", l, r, min(l, r) / max(l, r, 0.01))
            }
            return nil

        case .holding(let side, let since, let lastT, var lastGood, var good, var peak, var peakOther):
            let (c, o) = side == .left ? (l, r) : (r, l)
            peak = max(peak, c); peakOther = max(peakOther, o)
            let otherSide: WinkSide = side == .left ? .right : .left
            // The other eye closed about as much: this is a blink.
            if o >= config.closed(otherSide) && (c - o < config.minAsymmetry / 2 || o > 0.92 * c) {
                state = .waitReopen
                lastDecision = String(format: "blink during %@ wink (eye %.2f, other %.2f)", side.rawValue, c, o)
                return nil
            }
            if isWinkLike(side, closing: c, other: o) {
                good += t - lastT
                lastGood = t
            } else if t - lastGood > config.dipTolerance {
                state = .armed
                lastDecision = String(format: "rejected %@ wink: wink-like for only %.0f ms (needs %.0f); peak %.2f, other %.2f",
                                      side.rawValue, good * 1000, config.minHold * 1000, peak, peakOther)
                return nil
            }
            if good >= config.minHold {
                state = .waitReopen
                cooldownUntil = t + config.cooldown
                lastDecision = String(format: "fired %@ wink (peak %.2f, other %.2f)", side.rawValue, peak, peakOther)
                return WinkEvent(side: side, onset: lastOpen[side] ?? since, confirmed: t)
            }
            state = .holding(side, since: since, lastT: t, lastGood: lastGood, good: good, peak: peak, peakOther: peakOther)
            return nil
        }
    }

    public static func normalize(_ s: Float, _ b: Float) -> Float {
        max(0, (s - b) / max(0.2, 1 - b))
    }

    /// Returns and clears the latest decision.
    public mutating func takeDecision() -> String? {
        defer { lastDecision = nil }
        return lastDecision
    }

    /// Seeds the baseline (e.g. from the previous session).
    public mutating func setBaseline(left: Float, right: Float) {
        baseline = (min(config.maxBaseline, max(0, left)), min(config.maxBaseline, max(0, right)))
    }

    private func isWinking(closing c: Float, other o: Float) -> Bool {
        c >= config.closedThreshold && o < config.otherEyeMax && c - o >= config.minAsymmetry
    }
}
