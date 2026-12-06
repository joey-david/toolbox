import Foundation
import CoreGraphics
@testable import GazeCore

private func feat(_ x: Double, _ y: Double) -> GazeFeatures { GazeFeatures(rawX: x, rawY: y) }

// MARK: Fixation

func fixationUsesOnlySamplesBeforeOnset() {
    var h = GazeHistory()
    for i in 0..<30 {   // 1 s at 30 fps around (500, 300)
        h.append(GazeSampleRecord(time: Double(i) / 30, point: CGPoint(x: 500 + Double(i % 3), y: 300), features: feat(0.5, 0.3)))
    }
    // During the wink the estimate jumps (distorted face): must be excluded.
    for i in 30..<36 {
        h.append(GazeSampleRecord(time: Double(i) / 30, point: CGPoint(x: 900, y: 700), features: feat(0.9, 0.7)))
    }
    let f = h.fixation(before: 1.0)
    check(f != nil)
    check(abs(f!.point.x - 501) <= 1.5)
    check(f!.end < 1.0)
}

func fixationKeepsLastClusterAfterSaccade() {
    var h = GazeHistory()
    for i in 0..<5 { h.append(.init(time: 0.70 + Double(i) / 30, point: CGPoint(x: 100, y: 100), features: feat(0.1, 0.1))) }
    for i in 0..<5 { h.append(.init(time: 0.87 + Double(i) / 30, point: CGPoint(x: 800, y: 500), features: feat(0.8, 0.5))) }
    let f = h.fixation(before: 1.06, window: 0.35)
    check(f?.point == CGPoint(x: 800, y: 500))
    check(f?.features.rawX == 0.8)
}

func fixationNeedsEnoughSamples() {
    var h = GazeHistory()
    h.append(.init(time: 0.9, point: .zero, features: feat(0, 0)))
    check(h.fixation(before: 1.0) == nil)
}

func historyDropsOldSamples() {
    var h = GazeHistory(retention: 1)
    for i in 0..<100 { h.append(.init(time: Double(i) / 30, point: .zero, features: feat(0, 0))) }
    check(h.samples.count <= 31)
}

// MARK: Intent resolution

private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
private func btn(_ id: Int, _ r: CGRect, _ title: String = "OK", role: String = "AXButton") -> UITarget {
    UITarget(id: id, rect: r, role: role, title: title)
}

func snapsToNearbyButtonWhenGazeIsJustOutside() {
    let save = btn(1, CGRect(x: 600, y: 400, width: 80, height: 24), "Save changes")
    let r = IntentResolver().resolve(gaze: CGPoint(x: 590, y: 430), sigma: 35, candidates: [save], screen: screen)
    check(r.decision == .snap)
    check(r.target?.id == 1)
    check(save.rect.contains(r.clickPoint))
}

func keepsRawPointInsideLargeTarget() {
    let field = btn(1, CGRect(x: 100, y: 100, width: 600, height: 40), role: "AXTextField")
    let g = CGPoint(x: 420, y: 118)
    let r = IntentResolver().resolve(gaze: g, sigma: 35, candidates: [field], screen: screen)
    check(r.decision == .snap)
    check(r.clickPoint == g)
}

func neighbouringTabsAreAmbiguous() {
    let a = btn(1, CGRect(x: 100, y: 10, width: 30, height: 20), role: "AXRadioButton")
    let b = btn(2, CGRect(x: 132, y: 10, width: 30, height: 20), role: "AXRadioButton")
    let r = IntentResolver().resolve(gaze: CGPoint(x: 131, y: 40), sigma: 40, candidates: [a, b], screen: screen)
    check(r.decision == .ambiguous)
    check(r.ranked.count == 2)
}

func refusesToSnapOntoDestructiveTarget() {
    let del = btn(1, CGRect(x: 600, y: 400, width: 80, height: 24), "Delete account")
    let r = IntentResolver().resolve(gaze: CGPoint(x: 590, y: 430), sigma: 35, candidates: [del], screen: screen)
    check(r.decision == .refused)
    // ...but a gaze point clearly inside it is a normal click.
    let r2 = IntentResolver().resolve(gaze: CGPoint(x: 640, y: 412), sigma: 35, candidates: [del], screen: screen)
    check(r2.decision == .snap)
}

func farAwayElementsLoseToRawBackground() {
    let b = btn(1, CGRect(x: 1200, y: 800, width: 40, height: 20))
    let g = CGPoint(x: 300, y: 300)
    let r = IntentResolver().resolve(gaze: g, sigma: 35, candidates: [b], screen: screen)
    check(r.decision == .raw)
    check(r.clickPoint == g)
}

func likelihoodIntegratesToAboutOneOverArea() {
    let rect = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let l = IntentResolver.likelihood(of: rect, gaze: CGPoint(x: 500, y: 500), sigma: 20)
    check(abs(l * 1_000_000 - 1) < 1e-6)
}

// MARK: Labels

private func event(decision: Resolution.Decision = .snap, target: UITarget? = btn(1, CGRect(x: 600, y: 400, width: 80, height: 24)),
                   ranked: [RankedTarget]? = nil, clicked: Bool = true, app: String = "com.apple.Safari") -> ClickEvent {
    let fx = Fixation(point: CGPoint(x: 610, y: 410), sigma: 30, features: feat(0.4, 0.4), sampleCount: 9, start: 0, end: 0.3)
    let res = Resolution(decision: decision, clickPoint: CGPoint(x: 610, y: 410), target: target,
                         posterior: 0.9, ranked: ranked ?? target.map { [RankedTarget(target: $0, posterior: 0.9)] } ?? [])
    return ClickEvent(wink: .left, appBundleID: app, screen: screen, fixation: fx, gazeHistory: [],
                      candidates: target.map { [$0] } ?? [], resolution: res, clicked: clicked)
}

func silenceIsOnlyWeakEvidence() {
    let l = LabelPolicy().label(for: event())
    check(l.kind == .weak)
    check(l.weight < 0.2)
    check(l.target == .region(CGRect(x: 600, y: 400, width: 80, height: 24)))
}

func uiReactionIsStrongerPositive() {
    var e = event(); e.outcome.uiChanged = true
    check(LabelPolicy().label(for: e).kind == .confirmed)
}

func correctionGivesStrongPositiveAndNegative() {
    var e = event()
    let intended = btn(2, CGRect(x: 700, y: 400, width: 80, height: 24))
    e.outcome.correctedPoint = CGPoint(x: 720, y: 410)
    e.outcome.correctedTarget = intended
    let l = LabelPolicy().label(for: e)
    check(l.kind == .corrected)
    check(l.weight == 1)
    check(l.target == .region(intended.rect))
    check(l.negative == CGRect(x: 600, y: 400, width: 80, height: 24))
}

func accidentalWinkIsNotTrainedOn() {
    var e = event(); e.outcome.accidental = true
    check(LabelPolicy().label(for: e).weight == 0)
}

func ambiguousOrOverlappingClicksAreExcluded() {
    let a = btn(1, CGRect(x: 600, y: 400, width: 80, height: 24))
    let b = btn(2, CGRect(x: 650, y: 410, width: 80, height: 24))
    let e = event(target: a, ranked: [RankedTarget(target: a, posterior: 0.62), RankedTarget(target: b, posterior: 0.3)])
    check(LabelPolicy().label(for: e).kind == .uncertain)
    check(LabelPolicy().label(for: event(decision: .refused, clicked: false)).kind == .uncertain)
}

func hugeTargetsAreUninformative() {
    let pane = btn(1, CGRect(x: 0, y: 0, width: 1200, height: 900), role: "AXTextArea")
    check(LabelPolicy().label(for: event(target: pane)).kind == .uncertain)
}

// MARK: Mapping and gated deployment

/// Synthetic "true" gaze geometry: the raw model output is a skewed,
/// offset version of the real point, plus a head-yaw dependent shift.
private func observe(_ p: CGPoint, yaw: Double = 0) -> GazeFeatures {
    GazeFeatures(rawX: 0.8 * p.x + 0.1 + 0.3 * yaw + 0.05 * p.y, rawY: 0.7 * p.y + 0.2 - 0.1 * yaw, yaw: yaw)
}

func mappingRecoversDistortedGeometry() {
    var samples: [MappingSample] = []
    for i in 0..<5 { for j in 0..<5 {
        let p = CGPoint(x: 0.1 + 0.2 * Double(i), y: 0.1 + 0.2 * Double(j))
        for yaw in [-0.2, 0, 0.2] { samples.append(MappingSample(features: observe(p, yaw: yaw), target: .point(p), weight: 1)) }
    }}
    let m = PersonalMapping.fit(samples)!
    let probe = CGPoint(x: 0.42, y: 0.63)
    let q = m.predict(observe(probe, yaw: 0.1))
    check(hypot(q.x - probe.x, q.y - probe.y) < 0.01)
}

func regionLabelsDoNotPullTowardCenters() {
    // A few exact calibration points plus many accepted clicks on wide
    // targets, always looked at near their left edge. Treating the box
    // centers as gaze labels biases the mapping right; region labels don't.
    var region: [MappingSample] = [], centered: [MappingSample] = []
    for x in [0.1, 0.5, 0.9] { for y in [0.1, 0.5, 0.9] {
        let p = CGPoint(x: x, y: y)
        let s = MappingSample(features: observe(p), target: .point(p), weight: 1)
        region.append(s); centered.append(s)
    }}
    for i in 0..<8 { for j in 0..<6 {
        let gaze = CGPoint(x: 0.05 + 0.1 * Double(i), y: 0.1 + 0.15 * Double(j))
        let box = CGRect(x: gaze.x - 0.01, y: gaze.y - 0.02, width: 0.2, height: 0.04)
        region.append(MappingSample(features: observe(gaze), target: .region(box), weight: 1))
        centered.append(MappingSample(features: observe(gaze), target: .point(CGPoint(x: box.midX, y: box.midY)), weight: 1))
    }}
    var hyper = PersonalMapping.Hyper(); hyper.useKernel = false
    let probe = CGPoint(x: 0.4, y: 0.5)
    let qr = PersonalMapping.fit(region, hyper: hyper)!.predict(observe(probe))
    let qc = PersonalMapping.fit(centered, hyper: hyper)!.predict(observe(probe))
    check(abs(qr.x - probe.x) < 0.02)
    check(abs(qc.x - probe.x) > 0.05)
}

func mappingExtrapolatesInsteadOfCollapsing() {
    var samples: [MappingSample] = []
    for x in [0.3, 0.5, 0.7] { for y in [0.3, 0.5, 0.7] {
        let p = CGPoint(x: x, y: y)
        samples.append(MappingSample(features: observe(p), target: .point(p), weight: 1))
    }}
    let m = PersonalMapping.fit(samples)!
    let q = m.predict(observe(CGPoint(x: 0.95, y: 0.95)))
    check(q.x > 0.85 && q.y > 0.85)
}

func calibratorDeploysOnlyWhenHoldoutImproves() {
    let size = CGSize(width: 1512, height: 982)
    var cal = OnlineCalibrator()
    var rng = SystemRandomNumberGenerator()
    for k in 0..<40 {
        let p = CGPoint(x: Double.random(in: 0.05...0.95, using: &rng), y: Double.random(in: 0.05...0.95, using: &rng))
        cal.add(MappingSample(features: observe(p), target: .point(p), weight: 1), source: .calibration, holdout: k % 4 == 0)
    }
    let first = cal.refit(screen: size)
    check(first.deployed)
    check(first.candidate!.medianErrorPx < 5)

    // A burst of systematically wrong weak labels must not be deployed.
    let good = cal.active
    for _ in 0..<200 {
        let p = CGPoint(x: Double.random(in: 0.05...0.95, using: &rng), y: Double.random(in: 0.05...0.95, using: &rng))
        let wrong = CGRect(x: min(0.9, p.x + 0.08), y: p.y, width: 0.02, height: 0.02)
        cal.add(MappingSample(features: observe(p), target: .region(wrong), weight: 1), source: .weak)
    }
    let second = cal.refit(screen: size)
    check(!second.deployed)
    check(cal.active == good)
}

func calibratorRefusesWithoutHoldout() {
    var cal = OnlineCalibrator()
    for k in 0..<10 {
        let p = CGPoint(x: 0.1 * Double(k), y: 0.5)
        cal.add(MappingSample(features: observe(p), target: .point(p), weight: 1), source: .calibration, holdout: false)
    }
    check(!cal.refit(screen: CGSize(width: 100, height: 100)).deployed)
    check(cal.active.isIdentity)
}

func mappingSampleNormalizesToScreen() {
    let e = event()
    let s = LabelPolicy.mappingSample(for: e, label: Label(kind: .weak, weight: 0.1, target: .region(CGRect(x: 756, y: 491, width: 151.2, height: 98.2))))
    guard case .region(let r)? = s?.target else { fail("expected region"); return }
    check(abs(r.minX - 0.5) < 1e-9 && abs(r.minY - 0.5) < 1e-9)
    check(abs(r.width - 0.1) < 1e-9 && abs(r.height - 0.1) < 1e-9)
}

// MARK: Metrics

func metricsCountFirstAttemptSuccess() {
    var m = InteractionMetrics()
    for _ in 0..<8 { m.record(.weak, clicked: true, refused: false) }
    m.record(.corrected, clicked: true, refused: false)
    m.record(.accidental, clicked: true, refused: false)
    m.record(.uncertain, clicked: false, refused: true)
    check(m.firstAttemptSuccess == 80)
    check(m.accidental == 1)
}

// MARK: Store

func storeRoundTripsEncrypted() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try SampleStore(root: dir)
    var e = event(); e.label = LabelPolicy().label(for: e)
    e.eyePatchFile = try store.writeAttachment(Data("png".utf8), eventID: e.id, date: e.time, suffix: "eye.png")
    try store.save(e)

    let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
    let json = files.first { $0.lastPathComponent.hasSuffix(".json.enc") }!
    let raw = try Data(contentsOf: json)
    check(!(String(data: raw, encoding: .utf8) ?? "").contains("AXButton"))

    let loaded = try SampleStore(root: dir).loadAll()
    check(loaded.count == 1)
    check(loaded[0].label?.kind == .weak)

    let out = dir.appendingPathComponent("export")
    let exported = try store.export(to: out)
    check(exported == 1)
    let patch = try Data(contentsOf: out.appendingPathComponent("\(e.id.uuidString).eye.png"))
    check(patch == Data("png".utf8))
}

func noveltyFlagsUnseenHeadPlacement() {
    var samples: [MappingSample] = []
    for x in [0.1, 0.5, 0.9] { for y in [0.1, 0.5, 0.9] {
        let p = CGPoint(x: x, y: y)
        var f = observe(p); f.originZ = 60
        samples.append(MappingSample(features: f, target: .point(p), weight: 1))
    }}
    let m = PersonalMapping.fit(samples)!
    var near = observe(CGPoint(x: 0.5, y: 0.5)); near.originZ = 62
    var far = near; far.originZ = 85      // leaned back 25 cm
    check(m.novelty(near)! < 0.3)
    check(m.novelty(far)! > 1.0)
}

func trainingBalancesHeadPlacements() {
    var cal = OnlineCalibrator()
    for k in 0..<90 {
        let p = CGPoint(x: 0.1 + 0.8 * Double(k % 9) / 8, y: 0.5)
        var f = observe(p); f.originZ = 60
        cal.add(MappingSample(features: f, target: .point(p), weight: 1), source: .calibration, holdout: false)
    }
    for k in 0..<9 {
        let p = CGPoint(x: 0.1 + 0.8 * Double(k) / 8, y: 0.5)
        var f = observe(p); f.originZ = 85
        cal.add(MappingSample(features: f, target: .point(p), weight: 1), source: .calibration, holdout: false)
    }
    let w = cal.trainingSamples(now: Date())
    let near = w.filter { $0.features.originZ == 60 }.map(\.weight).reduce(0, +)
    let far = w.filter { $0.features.originZ == 85 }.map(\.weight).reduce(0, +)
    check(far / near >= 0.45, "rare posture weight share \(far / near)")
}

func domSnapshotMapsToScreenAndMerges() {
    // 1200 CSS px viewport shown in a 600 pt wide web area (page zoomed out 50%).
    let snap = DOMSnapshot(token: "t", url: "https://x", title: nil, vw: 1200, vh: 800, ts: 0, elements: [
        .init(x: 100, y: 50, w: 200, h: 40, tag: "div", role: nil, type: nil, label: "Open", pointer: true),
        .init(x: 600, y: 400, w: 100, h: 20, tag: "a", role: nil, type: nil, label: "Link", pointer: nil),
        .init(x: 5000, y: 50, w: 10, h: 10, tag: "button", role: nil, type: nil, label: "offscreen", pointer: nil),
    ], receivedAt: nil)
    let area = CGRect(x: 100, y: 200, width: 600, height: 400)
    let t = snap.targets(webArea: area, firstID: 10)
    check(t.count == 2)
    check(t[0].rect == CGRect(x: 150, y: 225, width: 100, height: 20))
    check(t[0].role == "DOMPointer" && t[1].role == "AXLink")
    // AX already has the link; the pointer-only div is new.
    let axLink = UITarget(id: 0, rect: CGRect(x: 400, y: 400, width: 50, height: 10), role: "AXLink")
    let merged = TargetMerge.merge(ax: [axLink], dom: t, near: CGPoint(x: 300, y: 300), radius: 300)
    check(merged.count == 2)
    check(Set(merged.map(\.id)).count == 2)
}

func implicitLabelsOnlyInSafari() {
    var brave = event(app: "com.brave.Browser"); brave.outcome.uiChanged = true
    check(LabelPolicy().label(for: brave).kind == .uncertain)
    check(LabelPolicy().label(for: event(app: "com.mitchellh.ghostty")).weight == 0)
    check(LabelPolicy().label(for: event(app: "com.apple.Safari")).kind == .weak)
    // Explicit corrections count everywhere.
    var fixed = event(app: "com.brave.Browser")
    fixed.outcome.correctedPoint = CGPoint(x: 720, y: 410)
    check(LabelPolicy().label(for: fixed).kind == .corrected)
}
