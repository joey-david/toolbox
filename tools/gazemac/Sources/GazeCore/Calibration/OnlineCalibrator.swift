import Foundation
import CoreGraphics

/// A labelled observation kept by the calibrator.
public struct CalibrationRecord: Codable, Sendable, Equatable {
    public var id: UUID
    public var time: Date
    public var sample: MappingSample
    public var source: LabelKind
    /// Held-out records are never trained on; they decide deployments.
    public var holdout: Bool

    public init(id: UUID = UUID(), time: Date = Date(), sample: MappingSample,
                source: LabelKind, holdout: Bool) {
        self.id = id; self.time = time; self.sample = sample; self.source = source; self.holdout = holdout
    }
}

public struct MappingScore: Codable, Sendable, Equatable {
    /// Fraction of held-out predictions landing inside the label
    /// (within `hitTolerance` for point labels). Closest proxy to
    /// first-attempt click success.
    public var hitRate: Double
    /// Median distance to the label, in pixels.
    public var medianErrorPx: Double
    public var p95ErrorPx: Double
    public var count: Int
}

public struct DeploymentDecision: Sendable {
    public var deployed: Bool
    public var reason: String
    public var active: MappingScore?
    public var candidate: MappingScore?
}

/// Frequent, cheap personalization: refits the mapping from accumulated
/// labels and deploys the candidate only if it beats the active model on a
/// fixed held-out set. Decreasing training loss is never enough.
public struct OnlineCalibrator: Codable, Sendable {
    public struct Policy: Codable, Sendable, Equatable {
        /// Every Nth non-calibration strong label is held out.
        public var holdoutEvery: Int = 5
        /// Recency half-life; old samples keep at least `minRecencyWeight`
        /// so earlier head positions and lighting are not forgotten.
        public var halfLifeDays: Double = 3
        public var minRecencyWeight: Double = 0.25
        /// Cap per 6x6 screen cell so busy regions don't dominate.
        public var gridCells: Int = 6
        public var hitTolerancePx: Double = 30
        public var minHoldout: Int = 4
        public var maxRecords: Int = 5000
        public init() {}
    }

    public var policy: Policy
    public var hyper: PersonalMapping.Hyper
    public private(set) var records: [CalibrationRecord] = []
    public private(set) var active: PersonalMapping = .identity
    public private(set) var activeScore: MappingScore?
    private var strongCounter = 0

    public init(policy: Policy = Policy(), hyper: PersonalMapping.Hyper = PersonalMapping.Hyper()) {
        self.policy = policy; self.hyper = hyper
    }

    enum CodingKeys: String, CodingKey { case policy, hyper, records, active, activeScore, strongCounter }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        policy = (try? c.decode(Policy.self, forKey: .policy)) ?? Policy()
        hyper = (try? c.decode(PersonalMapping.Hyper.self, forKey: .hyper)) ?? PersonalMapping.Hyper()
        records = try c.decodeIfPresent([CalibrationRecord].self, forKey: .records) ?? []   // never drop labels silently
        active = (try? c.decode(PersonalMapping.self, forKey: .active)) ?? .identity
        activeScore = try? c.decode(MappingScore.self, forKey: .activeScore)
        strongCounter = (try? c.decode(Int.self, forKey: .strongCounter)) ?? 0
    }

    /// Adds a label. Calibration sessions decide holdout themselves; for
    /// interaction labels, every Nth *strong* label goes to the holdout set
    /// (weak positives are too noisy to judge models with).
    public mutating func add(_ sample: MappingSample, source: LabelKind, holdout: Bool? = nil,
                             time: Date = Date()) {
        var isHoldout = holdout ?? false
        if holdout == nil, source.isStrong {
            strongCounter += 1
            isHoldout = strongCounter % policy.holdoutEvery == 0
        }
        records.append(CalibrationRecord(time: time, sample: sample, source: source, holdout: isHoldout))
        if records.count > policy.maxRecords {
            // Drop the oldest training records first; keep the holdout set.
            if let i = records.firstIndex(where: { !$0.holdout }) { records.remove(at: i) }
        }
    }

    public var holdoutCount: Int { records.filter(\.holdout).count }
    public var trainingCount: Int { records.filter { !$0.holdout }.count }

    public func trainingSamples(now: Date) -> [MappingSample] {
        let train = records.filter { !$0.holdout && $0.sample.weight > 0 }
        let g = policy.gridCells
        func cell(_ s: MappingSample) -> Int {
            let c = s.target.center
            let cx = min(g - 1, max(0, Int(Double(c.x) * Double(g))))
            let cy = min(g - 1, max(0, Int(Double(c.y) * Double(g))))
            return cy * g + cx
        }
        var counts: [Int: Int] = [:]
        for r in train { counts[cell(r.sample), default: 0] += 1 }
        let sorted = counts.values.sorted()
        let typical = Double(sorted.isEmpty ? 1 : sorted[sorted.count / 2])
        // Head-placement bins (10 cm depth x 8 cm lateral x 8 cm vertical):
        // the usual posture shouldn't drown out leaning back or sideways.
        func poseCell(_ s: MappingSample) -> [Int] {
            let f = s.features
            return [Int(((f.originZ - 60) / 10).rounded(.down)), Int((f.originX / 8).rounded(.down)),
                    Int((f.originY / 8).rounded(.down))]
        }
        var poseCounts: [[Int]: Int] = [:]
        for r in train { poseCounts[poseCell(r.sample), default: 0] += 1 }
        let ps = poseCounts.values.sorted()
        let typicalPose = Double(ps.isEmpty ? 1 : ps[(ps.count - 1) / 2])   // lower median
        return train.map { r in
            var s = r.sample
            let ageDays = max(0, now.timeIntervalSince(r.time) / 86400)
            let recency = max(policy.minRecencyWeight, pow(0.5, ageDays / policy.halfLifeDays))
            let balance = min(1, typical / Double(counts[cell(s)] ?? 1))
            let poseBalance = min(1, typicalPose / Double(poseCounts[poseCell(s)] ?? 1))
            s.weight *= recency * balance * max(0.2, poseBalance)
            return s
        }
    }

    public func score(_ m: PersonalMapping, screen: CGSize) -> MappingScore? {
        let held = records.filter(\.holdout)
        guard !held.isEmpty else { return nil }
        var errs: [Double] = []
        var hits = 0
        for r in held {
            let p = m.predict(r.sample.features)
            let px = CGPoint(x: p.x * screen.width, y: p.y * screen.height)
            let err: Double
            switch r.sample.target {
            case .point(let q):
                err = hypot(Double(px.x - q.x * screen.width), Double(px.y - q.y * screen.height))
                if err <= policy.hitTolerancePx { hits += 1 }
            case .region(let rect):
                let rpx = CGRect(x: rect.minX * screen.width, y: rect.minY * screen.height,
                                 width: rect.width * screen.width, height: rect.height * screen.height)
                err = GazeTarget.region(rpx).distance(from: px)
                if err == 0 { hits += 1 }
            }
            errs.append(err)
        }
        errs.sort()
        return MappingScore(hitRate: Double(hits) / Double(held.count),
                            medianErrorPx: errs[errs.count / 2],
                            p95ErrorPx: errs[min(errs.count - 1, Int(Double(errs.count) * 0.95))],
                            count: held.count)
    }

    /// Fits a candidate and deploys it only if it is better on the holdout.
    @discardableResult
    public mutating func refit(screen: CGSize, now: Date = Date()) -> DeploymentDecision {
        guard let candidate = PersonalMapping.fit(trainingSamples(now: now), hyper: hyper) else {
            return DeploymentDecision(deployed: false, reason: "not enough training labels",
                                      active: activeScore, candidate: nil)
        }
        guard holdoutCount >= policy.minHoldout,
              let cScore = score(candidate, screen: screen),
              let aScore = score(active, screen: screen) else {
            return DeploymentDecision(deployed: false, reason: "holdout too small (\(holdoutCount))",
                                      active: activeScore, candidate: nil)
        }
        let better = cScore.hitRate > aScore.hitRate
            || (cScore.hitRate == aScore.hitRate && cScore.medianErrorPx < aScore.medianErrorPx * 0.98)
        if better {
            active = candidate
            activeScore = cScore
            return DeploymentDecision(deployed: true, reason: "better on holdout",
                                      active: cScore, candidate: cScore)
        }
        activeScore = aScore
        return DeploymentDecision(deployed: false, reason: "not better on holdout",
                                  active: aScore, candidate: cScore)
    }

    /// Takes the deployed model from a copy that was refit in the background,
    /// keeping any labels that arrived here meanwhile.
    public mutating func adopt(from other: OnlineCalibrator) {
        active = other.active
        activeScore = other.activeScore
    }

    /// Removes all labels from one source (e.g. misused recenters) and
    /// discards the active model, which may have learned from them.
    @discardableResult
    public mutating func removeRecords(source: LabelKind) -> Int {
        let before = records.count
        records.removeAll { $0.source == source }
        active = .identity
        activeScore = nil
        return before - records.count
    }

    /// Re-scores the active model on the current holdout set.
    public mutating func forceRescore(screen: CGSize) {
        activeScore = score(active, screen: screen)
    }

    /// Discards everything (e.g. new camera position or display).
    public mutating func reset() {
        records.removeAll(); active = .identity; activeScore = nil; strongCounter = 0
    }
}
