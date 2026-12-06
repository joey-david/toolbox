import Foundation

struct StickPoint: Equatable {
    var x: Double
    var y: Double
    static let zero = Self(x: 0, y: 0)
    var radius: Double { hypot(x, y) }
    var angle: Double { atan2(y, x) }
    func distance(to other: Self) -> Double { hypot(x - other.x, y - other.y) }
    func bounded() -> Self { Self(x: min(1, max(-1, x)), y: min(1, max(-1, y))) }
}

enum StickSide: String, CaseIterable {
    case left = "Left"
    case right = "Right"
}

struct TraceSample {
    let raw: StickPoint
    let target: StickPoint
}

struct DriftResult {
    let mean: StickPoint
    let p95: Double
    let peak: Double
    let samples: Int
    var verdict: String {
        if p95 > 0.12 { return "FAIL" }
        if p95 > 0.05 { return "PARTIAL" }
        return "PASS"
    }

    init?(_ reads: [StickPoint]) {
        guard reads.count >= 30 else { return nil }
        samples = reads.count
        mean = StickPoint(x: reads.map(\.x).reduce(0, +) / Double(reads.count),
                          y: reads.map(\.y).reduce(0, +) / Double(reads.count))
        let distances = reads.map(\.radius).sorted()
        p95 = distances[Int(Double(distances.count - 1) * 0.95)]
        peak = distances.last ?? 0
    }
}

struct SweepResult {
    static let count = 16
    var maxima = Array(repeating: 0.0, count: count)

    static func sector(_ point: StickPoint) -> Int {
        let turn = point.angle / (2 * .pi) + 1
        return Int((turn * Double(count)).rounded()) % count
    }

    mutating func record(_ point: StickPoint) {
        guard point.radius >= 0.1 else { return }
        let sector = Self.sector(point)
        maxima[sector] = max(maxima[sector], point.radius)
    }

    var weakSectors: Int { maxima.filter { $0 < 0.8 }.count }
    var emptySectors: Int { maxima.filter { $0 == 0 }.count }
    var verdict: String { weakSectors == 0 ? "PASS" : "PARTIAL" }
}

struct CompensationResult {
    let raw: Double
    let calibrated: Double
    let learned: Double
    let temporal: Double
    let trainingCount: Int
    let validationCount: Int
    let collapsed: Int
    let collapsedError: Double?
    let ambiguousBins: Int
    let sectors: [Int]

    var improvement: Double { raw > 0 ? (raw - min(learned, temporal)) / raw : 0 }
    var best: String {
        if temporal < min(raw, calibrated, learned) { return "Neighbors + history" }
        if learned < min(raw, calibrated) { return "Nearest neighbors" }
        return calibrated < raw ? "Center and scale" : "Raw input"
    }

    init?(training: [TraceSample], validation: [TraceSample]) {
        guard training.count >= 120, validation.count >= 120,
              training.contains(where: { $0.raw.radius > 0.2 }) else { return nil }

        let center = training.filter { $0.target.radius < 0.12 }.map(\.raw)
        let offset = center.isEmpty ? .zero : StickPoint(
            x: center.map(\.x).reduce(0, +) / Double(center.count),
            y: center.map(\.y).reduce(0, +) / Double(center.count))
        let minX = training.map(\.raw.x).min() ?? -1
        let maxX = training.map(\.raw.x).max() ?? 1
        let minY = training.map(\.raw.y).min() ?? -1
        let maxY = training.map(\.raw.y).max() ?? 1

        func scale(_ value: Double, center: Double, min lower: Double, max upper: Double) -> Double {
            (value - center) / max(0.1, value >= center ? upper - center : center - lower)
        }

        // Six samples is about 120 ms. The model only sees current and past reported positions.
        let past = training.indices.map { training[max(0, $0 - 6)].raw }
        func predict(_ input: StickPoint, previous: StickPoint? = nil) -> StickPoint {
            let neighbors = training.indices.map { index in
                let sample = training[index]
                let current = sample.raw.distance(to: input)
                let history = previous.map { past[index].distance(to: $0) * 0.55 } ?? 0
                return (distance: hypot(current, history), target: sample.target)
            }.sorted { $0.distance < $1.distance }
            guard let first = neighbors.first else { return input }
            if first.distance > 0.24 { return input }
            let close = neighbors.prefix { $0.distance <= max(0.025, first.distance + 0.02) }
            let candidates = close.count > 18 ? Array(close) : Array(neighbors.prefix(18))
            var weight = 0.0
            var weighted = StickPoint.zero
            for match in candidates {
                let factor = 1 / (0.025 + match.distance)
                weight += factor
                weighted.x += factor * match.target.x
                weighted.y += factor * match.target.y
            }
            return StickPoint(x: weighted.x / weight, y: weighted.y / weight).bounded()
        }

        var rawSquared = 0.0, calibratedSquared = 0.0, learnedSquared = 0.0
        var temporalSquared = 0.0, collapsedSquared = 0.0
        var collapsedCount = 0
        var collapsedSectors: Set<Int> = []
        for (index, sample) in validation.enumerated() {
            let baseline = StickPoint(
                x: scale(sample.raw.x, center: offset.x, min: minX, max: maxX),
                y: scale(sample.raw.y, center: offset.y, min: minY, max: maxY)).bounded()
            let error = predict(sample.raw).distance(to: sample.target)
            let previous = validation[max(0, index - 6)].raw
            let historyError = predict(sample.raw, previous: previous).distance(to: sample.target)
            temporalSquared += historyError * historyError
            rawSquared += pow(sample.raw.distance(to: sample.target), 2)
            calibratedSquared += pow(baseline.distance(to: sample.target), 2)
            learnedSquared += error * error
            if sample.raw.distance(to: offset) < 0.12, sample.target.radius > 0.35 {
                collapsedCount += 1
                collapsedSquared += historyError * historyError
                collapsedSectors.insert(SweepResult.sector(sample.target))
            }
        }
        struct Cell: Hashable { let x: Int; let y: Int }
        let bins = Dictionary(grouping: training + validation) {
            Cell(x: Int(($0.raw.x / 0.05).rounded()), y: Int(($0.raw.y / 0.05).rounded()))
        }
        ambiguousBins = bins.values.filter { samples in
            guard samples.count >= 6, let first = samples.first else { return false }
            let farthest = samples.max { $0.target.distance(to: first.target) < $1.target.distance(to: first.target) }
            guard let farthest else { return false }
            return samples.contains { $0.target.distance(to: farthest.target) > 0.38 }
        }.count
        raw = sqrt(rawSquared / Double(validation.count))
        calibrated = sqrt(calibratedSquared / Double(validation.count))
        learned = sqrt(learnedSquared / Double(validation.count))
        temporal = sqrt(temporalSquared / Double(validation.count))
        trainingCount = training.count
        validationCount = validation.count
        collapsed = collapsedCount
        collapsedError = collapsedCount > 0 ? sqrt(collapsedSquared / Double(collapsedCount)) : nil
        sectors = collapsedSectors.sorted()
    }
}

func traceTarget(fraction: Double, validation: Bool) -> StickPoint {
    let progress = max(0, min(1, fraction))
    let phase = validation ? 1 - progress : progress
    let radius = pow(abs(sin(.pi * phase * 2)), 1.3)
    let angle = phase * 5 * .pi + (validation ? 0.13 : 0)
    return StickPoint(x: radius * cos(angle), y: radius * sin(angle))
}
