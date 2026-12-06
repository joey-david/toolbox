import Foundation
@testable import GazeCore

/// Feeds (left, right) score pairs at 30 fps; returns fired events.
private func run(_ frames: [(Float, Float)], config: WinkDetector.Config = .init(),
                 allowed: (Int) -> Bool = { _ in true }) -> [WinkEvent] {
    var d = WinkDetector(config: config)
    var out: [WinkEvent] = []
    for (i, f) in frames.enumerated() {
        if let e = d.update(time: Double(i) / 30, left: f.0, right: f.1, allowed: allowed(i)) { out.append(e) }
    }
    return out
}

private let open: (Float, Float) = (0.05, 0.05)
private func repeated(_ f: (Float, Float), _ n: Int) -> [(Float, Float)] { Array(repeating: f, count: n) }

func leftWinkFiresOnceWithOnsetBeforeClosure() {
    let frames = repeated(open, 10) + [(0.4, 0.1)] + repeated((0.9, 0.1), 15) + repeated(open, 10)
    let events = run(frames)
    check(events.count == 1)
    check(events[0].side == .left)
    check(events[0].onset <= 9.0 / 30 + 1e-9)        // last fully-open frame
    check(events[0].confirmed - 10.0 / 30 >= WinkDetector.Config().minHold - 1e-9)
}

func rightWink() {
    let events = run(repeated(open, 10) + repeated((0.1, 0.85), 10) + repeated(open, 5))
    check(events.map(\.side) == [.right])
}

func bilateralBlinkIsIgnored() {
    let blink = repeated(open, 10) + repeated((0.9, 0.9), 4) + repeated(open, 10)
    check(run(blink).isEmpty)
}

func asymmetricBlinkOnsetIsIgnored() {
    // Left eye leads by two frames, then the right joins: a blink, not a wink.
    let frames = repeated(open, 10) + [(0.7, 0.2), (0.9, 0.3), (0.95, 0.8), (0.95, 0.9)] + repeated(open, 10)
    check(run(frames).isEmpty)
}

func twitchShorterThanHoldIsIgnored() {
    let frames = repeated(open, 10) + repeated((0.8, 0.1), 3) + repeated(open, 10)
    check(run(frames).isEmpty)
}

func longWinkProducesSingleClick() {
    let frames = repeated(open, 5) + repeated((0.9, 0.1), 60) + repeated(open, 5)
    check(run(frames).count == 1)
}

func quickRepeatWinkInsideCooldownIsIgnored() {
    // Wink fires at ~frame 10; reopen for 2 frames; wink again before the
    // 0.45 s cooldown ends (ignored); then a later wink fires.
    let frames = repeated(open, 5) + repeated((0.9, 0.1), 6) + repeated(open, 2)
        + repeated((0.9, 0.1), 6) + repeated(open, 20) + repeated((0.9, 0.1), 10) + repeated(open, 5)
    check(run(frames).count == 2)
}

func squintingOtherEyeRejects() {
    let frames = repeated(open, 5) + repeated((0.9, 0.8), 10) + repeated(open, 5)
    check(run(frames).isEmpty)
}

func faceLostDuringWinkRejects() {
    let frames = repeated(open, 5) + repeated((0.9, 0.1), 10) + repeated(open, 5)
    check(run(frames, allowed: { !(7...8).contains($0) }).isEmpty)
}

func startsDisarmedUntilEyesSeenOpen() {
    // Session starts mid-wink: must not fire.
    check(run(repeated((0.9, 0.1), 20)).isEmpty)
}

func swapEyesMirrorsSides() {
    var c = WinkDetector.Config(); c.swapEyes = true
    let events = run(repeated(open, 5) + repeated((0.9, 0.1), 10) + repeated(open, 5), config: c)
    check(events.map(\.side) == [.right])
}

func dimLightRaisedBaselineStillWorks() {
    // Open eyes read ~0.4 in dim light: without adaptation the detector
    // would never re-arm (needs both < 0.35).
    let dim: (Float, Float) = (0.4, 0.38)
    let frames = repeated(dim, 300) + repeated((0.92, 0.42), 10) + repeated(dim, 20)
    check(run(frames).map(\.side) == [.left])
    var c = WinkDetector.Config(); c.adaptBaseline = false
    check(run(frames, config: c).isEmpty)
}

func dimLightBlinkStillIgnored() {
    let dim: (Float, Float) = (0.4, 0.38)
    check(run(repeated(dim, 300) + repeated((0.95, 0.95), 5) + repeated(dim, 20)).isEmpty)
}

func baselineDoesNotLearnFromWinks() {
    var d = WinkDetector()
    for i in 0..<60 { _ = d.update(time: Double(i) / 30, left: 0.05, right: 0.05) }
    for i in 60..<600 { _ = d.update(time: Double(i) / 30, left: 0.9, right: 0.05) }   // eye held shut
    check(d.baseline.left < 0.1)
}

private func stream(_ segs: [((Float, Float), Int)]) -> [(t: Double, l: Float, r: Float)] {
    var out: [(t: Double, l: Float, r: Float)] = []
    for (v, n) in segs { for _ in 0..<n { out.append((Double(out.count) / 30, v.0, v.1)) } }
    return out
}

func winkTrainingLearnsCoupledEyes() {
    // This user's open eye droops to 0.5 while winking: default thresholds
    // reject every wink as a blink.
    let o: (Float, Float) = (0, 0)
    let left = WinkTraining.episodes(stream([(o, 10), ((0.8, 0.5), 9), (o, 15), ((0.85, 0.45), 9), (o, 15), ((0.8, 0.5), 9), (o, 10)]))
    let right = WinkTraining.episodes(stream([(o, 10), ((0.5, 0.8), 9), (o, 15), ((0.45, 0.85), 9), (o, 15), ((0.5, 0.8), 9), (o, 10)]))
    let blinks = WinkTraining.episodes(stream([(o, 10), ((0.9, 0.9), 4), (o, 20), ((0.85, 0.8), 4), (o, 20), ((0.9, 0.85), 3), (o, 10)]))
    check(left.count == 3 && right.count == 3 && blinks.count == 3)
    let res = WinkTraining.fit(leftPhase: left, rightPhase: right, blinkPhase: blinks, base: .init())
    check(res.ok, res.summary)
    var c = res.config; c.adaptBaseline = false
    let wink = repeated(open, 10) + repeated((0.8, 0.5), 9) + repeated(open, 10)
    let blink = repeated(open, 10) + repeated((0.9, 0.85), 4) + repeated(open, 10)
    check(run(wink, config: c).map(\.side) == [.left], res.summary)
    check(run(blink, config: c).isEmpty, res.summary)
    var d = WinkDetector.Config(); d.adaptBaseline = false
    check(run(wink, config: d).map(\.side) == [.left])   // relative defaults accept coupled winks too
}

func winkTrainingDetectsMirroredEyes() {
    let o: (Float, Float) = (0, 0)
    let left = WinkTraining.episodes(stream([(o, 10), ((0.1, 0.9), 9), (o, 15), ((0.1, 0.9), 9), (o, 10)]))
    let right = WinkTraining.episodes(stream([(o, 10), ((0.9, 0.1), 9), (o, 15), ((0.9, 0.1), 9), (o, 10)]))
    let res = WinkTraining.fit(leftPhase: left, rightPhase: right, blinkPhase: [], base: .init())
    check(res.ok && res.config.swapEyes, res.summary)
}

func winkTrainingFailsWithoutWinks() {
    let res = WinkTraining.fit(leftPhase: [], rightPhase: [], blinkPhase: [], base: .init())
    check(!res.ok)
}

/// Episodes from the real gazemac.log (2026-11-12, normalized peaks):
/// winks that the v1 detector rejected, and blinks it must keep rejecting.
func realLogWinksFireAndBlinksDont() {
    var c = WinkDetector.Config(); c.adaptBaseline = false
    let leftWinks: [(Float, Float)] = [(0.48, 0.12), (0.57, 0.36), (0.54, 0.33), (0.62, 0.37), (0.62, 0.39),
                                       (0.60, 0.37), (0.67, 0.43), (0.64, 0.47), (0.55, 0.30), (0.62, 0.38)]
    let rightWinks: [(Float, Float)] = [(0.33, 0.56), (0.17, 0.38), (0.28, 0.40), (0.37, 0.50)]
    let blinks: [(Float, Float)] = [(0.75, 0.78), (0.79, 0.73), (0.75, 0.74), (0.73, 0.65), (0.50, 0.55),
                                    (0.46, 0.40), (0.69, 0.65), (0.73, 0.66)]
    for w in leftWinks {
        let f = repeated(open, 10) + repeated(w, 8) + repeated(open, 10)
        check(run(f, config: c).map(\.side) == [.left], "left wink \(w)")
    }
    for w in rightWinks {
        let f = repeated(open, 10) + repeated(w, 8) + repeated(open, 10)
        check(run(f, config: c).map(\.side) == [.right], "right wink \(w)")
    }
    for b in blinks {
        let f = repeated(open, 10) + repeated(b, 5) + repeated(open, 10)
        check(run(f, config: c).isEmpty, "blink \(b)")
    }
}

func winkSurvivesBriefDip() {
    var c = WinkDetector.Config(); c.adaptBaseline = false
    // Closing eye briefly dips under threshold for 2 frames mid-wink.
    let f = repeated(open, 10) + repeated((0.6, 0.3), 2) + repeated((0.25, 0.1), 2) + repeated((0.6, 0.3), 3) + repeated(open, 10)
    check(run(f, config: c).map(\.side) == [.left])
}

func configMigrationDropsOldWinkThresholds() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("config.json")
    try Data(#"{"wink":{"otherEyeMax":0.33,"closedThreshold":0.29},"winkTrained":true,"showGazeDot":false}"#.utf8).write(to: url)
    let c = AppConfig.load(from: url)
    check(c.wink == WinkDetector.Config())
    check(!c.winkTrained)
    check(c.showGazeDot == false)      // unrelated settings are kept
}

private func ep(_ l: Float, _ r: Float, hold: Double = 0.2) -> ClosureEpisode {
    ClosureEpisode(start: 0, duration: hold + 0.1, leftPeak: l, rightPeak: r, otherMax: min(l, r), holdDuration: hold)
}

func tunerLearnsFromMissedAndFalseWinks() {
    var c = WinkDetector.Config(); c.adaptBaseline = false
    // Weak right winks the current thresholds miss, plus blinks and a
    // reported false click (a squint) that must stay rejected.
    var data: [LabeledEpisode] = [
        .init(episode: ep(0.10, 0.26), truth: .right, source: "explicit", weight: 3),
        .init(episode: ep(0.08, 0.24), truth: .right, source: "explicit", weight: 3),
        .init(episode: ep(0.55, 0.20), truth: .left, source: "implicit", weight: 1),
        .init(episode: ep(0.60, 0.25), truth: .left, source: "implicit", weight: 1),
        .init(episode: ep(0.70, 0.68), truth: nil, source: "implicit", weight: 1),
        .init(episode: ep(0.45, 0.42), truth: nil, source: "implicit", weight: 1),
        .init(episode: ep(0.40, 0.30), truth: nil, source: "explicit", weight: 3),   // false click: squint
    ]
    check(WinkTuner.classify(data[0].episode, c) == nil)   // missed today
    guard let r = WinkTuner.tune(data, current: c) else { fail("no report"); return }
    check(r.errorsAfter < r.errorsBefore, r.summary)
    for d in data { check(WinkTuner.classify(d.episode, r.config) == d.truth, "\(d.episode.leftPeak),\(d.episode.rightPeak): \(r.summary)") }
    data.removeAll()
    check(WinkTuner.tune(data, current: c) == nil)
}
