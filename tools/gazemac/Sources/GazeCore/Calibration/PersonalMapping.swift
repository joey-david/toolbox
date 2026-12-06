import Foundation
import CoreGraphics

/// What a training example says about where the user was looking, in
/// normalized screen coordinates ([0,1] x [0,1] of the tracked display).
public enum GazeTarget: Codable, Sendable, Equatable {
    /// Exact point (calibration dot, corrected click point).
    case point(CGPoint)
    /// Somewhere inside this rectangle (the bounds of an accepted target).
    /// A left-edge glance at a big button is not a glance at its center.
    case region(CGRect)

    public var center: CGPoint {
        switch self {
        case .point(let p): return p
        case .region(let r): return CGPoint(x: r.midX, y: r.midY)
        }
    }

    /// Closest point of the target to `p` (identity for points inside a region).
    public func project(_ p: CGPoint) -> CGPoint {
        switch self {
        case .point(let q): return q
        case .region(let r):
            return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
        }
    }

    public func distance(from p: CGPoint) -> Double {
        let q = project(p)
        return hypot(Double(p.x - q.x), Double(p.y - q.y))
    }
}

public struct MappingSample: Codable, Sendable, Equatable {
    public var features: GazeFeatures
    public var target: GazeTarget
    public var weight: Double
    public init(features: GazeFeatures, target: GazeTarget, weight: Double) {
        self.features = features; self.target = target; self.weight = weight
    }
}

/// Personalized map from gaze features to normalized screen coordinates:
/// a weighted ridge regression on a quadratic gaze / linear head-pose basis,
/// plus a Gaussian-kernel residual correction. Far from any training data
/// the kernel term decays to zero and the regression still extrapolates
/// sensibly, unlike a pure RBF interpolator, which collapses toward 0.
public struct PersonalMapping: Codable, Sendable, Equatable {
    public struct Hyper: Codable, Sendable, Equatable {
        public var ridge: Double = 1e-5
        public var kernelSigma: Double = 0.15
        public var kernelRidge: Double = 0.05
        public var useKernel: Bool = true
        public var maxKernelPoints: Int = 400
        public var regionIterations: Int = 8
        /// Residual (normalized units, ~75 pt on this display) beyond which
        /// a sample is down-weighted (Huber IRLS): a dot looked away from,
        /// a mislabelled click.
        public var robustDelta: Double = 0.05
        public var robustIterations: Int = 4
        /// Highest model level allowed (0 affine, 1 +quadratic, 2 +head pose, 3 +kernel).
        public var maxLevel: Int = 3
        public init() {}

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let def = Hyper()
            ridge = try c.decodeIfPresent(Double.self, forKey: .ridge) ?? def.ridge
            kernelSigma = try c.decodeIfPresent(Double.self, forKey: .kernelSigma) ?? def.kernelSigma
            kernelRidge = try c.decodeIfPresent(Double.self, forKey: .kernelRidge) ?? def.kernelRidge
            useKernel = try c.decodeIfPresent(Bool.self, forKey: .useKernel) ?? def.useKernel
            maxKernelPoints = try c.decodeIfPresent(Int.self, forKey: .maxKernelPoints) ?? def.maxKernelPoints
            regionIterations = try c.decodeIfPresent(Int.self, forKey: .regionIterations) ?? def.regionIterations
            robustDelta = try c.decodeIfPresent(Double.self, forKey: .robustDelta) ?? def.robustDelta
            robustIterations = try c.decodeIfPresent(Int.self, forKey: .robustIterations) ?? def.robustIterations
            maxLevel = try c.decodeIfPresent(Int.self, forKey: .maxLevel) ?? def.maxLevel
        }
    }

    /// Minimum samples before each level is considered (≈3-4 per parameter).
    static let minSamplesForLevel = [4, 18, 36, 60]
    /// A more complex level must beat the simpler one's CV error by this factor.
    static let complexityMargin = 0.97

    public var hyper: Hyper
    var beta: [[Double]] = []        // 2 x basisDim
    var centers: [[Double]] = []     // kernel centers (feature vectors)
    var alpha: [[Double]] = []       // 2 x centers.count
    /// Head placements seen in training (subsampled), for novelty checks.
    var posePoints: [[Double]] = []
    /// Model complexity chosen by cross-validation.
    public private(set) var level: Int = 0
    /// Cross-validated error (normalized units) of the chosen level.
    public private(set) var cvError: Double = .nan
    public private(set) var trainedOn: Int = 0
    /// RMS residual (normalized units) on the training data.
    public private(set) var trainingRMS: Double = .nan

    /// The uncalibrated mapping: BlazeGaze's output taken at face value.
    public static let identity = PersonalMapping(hyper: Hyper())

    public init(hyper: Hyper = Hyper()) {
        self.hyper = hyper
    }

    // Tolerant decoding: stored calibrations must survive model upgrades.
    enum CodingKeys: String, CodingKey {
        case hyper, beta, centers, alpha, posePoints, trainedOn, trainingRMS, level, cvError
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        hyper = (try? c.decode(Hyper.self, forKey: .hyper)) ?? Hyper()
        beta = try c.decodeIfPresent([[Double]].self, forKey: .beta) ?? []
        centers = try c.decodeIfPresent([[Double]].self, forKey: .centers) ?? []
        alpha = try c.decodeIfPresent([[Double]].self, forKey: .alpha) ?? []
        posePoints = try c.decodeIfPresent([[Double]].self, forKey: .posePoints) ?? []
        trainedOn = try c.decodeIfPresent(Int.self, forKey: .trainedOn) ?? 0
        trainingRMS = (try? c.decodeIfPresent(Double.self, forKey: .trainingRMS)) ?? .nan
        cvError = (try? c.decodeIfPresent(Double.self, forKey: .cvError)) ?? .nan
        // Models saved before levels existed used the full basis.
        level = try c.decodeIfPresent(Int.self, forKey: .level) ?? (beta.first?.count == 11 ? 3 : 0)
    }

    public var isIdentity: Bool { beta.isEmpty }

    static func basis(_ f: GazeFeatures, level: Int) -> [Double] {
        let v = f.vector
        switch level {
        case 0: return [1, v[0], v[1]]
        case 1: return [1, v[0], v[1], v[0] * v[0], v[1] * v[1], v[0] * v[1]]
        default: return [1, v[0], v[1], v[0] * v[0], v[1] * v[1], v[0] * v[1]] + v[2...]
        }
    }

    public func predict(_ f: GazeFeatures) -> CGPoint {
        guard !beta.isEmpty else { return CGPoint(x: f.rawX, y: f.rawY) }
        let b = Self.basis(f, level: level)
        var out = [0.0, 0.0]
        for d in 0..<2 {
            out[d] = zip(beta[d], b).reduce(0) { $0 + $1.0 * $1.1 }
        }
        if !centers.isEmpty {
            let v = f.vector
            let s2 = 2 * hyper.kernelSigma * hyper.kernelSigma
            for (i, c) in centers.enumerated() {
                let k = exp(-Self.dist2(v, c) / s2)
                out[0] += alpha[0][i] * k
                out[1] += alpha[1][i] * k
            }
        }
        return CGPoint(x: out[0], y: out[1])
    }

    /// Distance (in scaled units: ~0.3 rad, ~10 cm lateral, ~15 cm depth)
    /// from this head placement to the nearest one seen in training.
    /// Large values mean the user moved somewhere the model hasn't learned.
    public func novelty(_ f: GazeFeatures) -> Double? {
        guard !posePoints.isEmpty else { return nil }
        let v = f.poseVector
        return posePoints.map { Self.dist2(v, $0) }.min()!.squareRoot()
    }

    /// Fits to `samples`. Region labels are handled by alternating between
    /// fitting and projecting each prediction onto its rectangle, which
    /// minimizes the distance *to the region* rather than to its center.
    ///
    /// Model complexity is chosen by K-fold cross-validation, so a handful
    /// of calibration dots gives a stable affine map and richer models
    /// (curvature, head pose, local kernel corrections) only appear once
    /// enough varied data supports them.
    public static func fit(_ samples: [MappingSample], hyper: Hyper = Hyper()) -> PersonalMapping? {
        let usable = samples.filter { $0.weight > 0 }
        guard usable.count >= 4 else { return nil }
        var best: (level: Int, err: Double)?
        for level in 0...min(3, hyper.maxLevel) where usable.count >= minSamplesForLevel[level] {
            if level == 3 && !hyper.useKernel { break }
            guard let err = cvError(usable, hyper: hyper, level: level) else { continue }
            if best == nil || err < best!.err * complexityMargin { best = (level, err) }
        }
        guard let chosen = best, var m = fitFixed(usable, hyper: hyper, level: chosen.level) else { return nil }
        m.cvError = chosen.err
        return m
    }

    /// Weighted, outlier-capped K-fold CV error for one model level.
    static func cvError(_ samples: [MappingSample], hyper: Hyper, level: Int) -> Double? {
        let k = min(samples.count, 5)
        var err = 0.0, wsum = 0.0
        for fold in 0..<k {
            let train = samples.indices.filter { $0 % k != fold }.map { samples[$0] }
            let test = samples.indices.filter { $0 % k == fold }.map { samples[$0] }
            guard let m = fitFixed(train, hyper: hyper, level: level) else { return nil }
            for s in test {
                err += s.weight * min(s.target.distance(from: m.predict(s.features)), 0.2)
                wsum += s.weight
            }
        }
        return wsum > 0 ? err / wsum : nil
    }

    static func fitFixed(_ usable: [MappingSample], hyper: Hyper, level: Int) -> PersonalMapping? {
        guard usable.count >= 3 else { return nil }
        var m = PersonalMapping(hyper: hyper)
        m.level = level
        // Initialize region targets from a fit to exact point labels when
        // there are enough of them; box centers are a biased fallback.
        let points = usable.filter { if case .point = $0.target { return true } else { return false } }
        var init_ = PersonalMapping(hyper: hyper)
        init_.level = 0
        let hasAnchor = points.count >= 6 && points.count < usable.count
            && init_.solve(points, targets: points.map { $0.target.center }, weights: points.map(\.weight))
        var targets = usable.map { hasAnchor ? $0.target.project(init_.predict($0.features)) : $0.target.center }
        let iterations = usable.contains { if case .region = $0.target { return true } else { return false } }
            ? max(1, hyper.regionIterations) : 1
        var weights = usable.map(\.weight)
        for _ in 0..<iterations {
            guard m.solve(usable, targets: targets, weights: weights) else { return nil }
            targets = usable.map { $0.target.project(m.predict($0.features)) }
        }
        // Huber IRLS: shrink the influence of samples far off the fit.
        for _ in 0..<hyper.robustIterations {
            weights = usable.map { s in
                let d = s.target.distance(from: m.predict(s.features))
                return s.weight * (d <= hyper.robustDelta ? 1 : hyper.robustDelta / d)
            }
            guard m.solve(usable, targets: targets, weights: weights) else { return nil }
            targets = usable.map { $0.target.project(m.predict($0.features)) }
        }
        var se = 0.0, sw = 0.0
        for s in usable {
            let d = s.target.distance(from: m.predict(s.features))
            se += s.weight * d * d; sw += s.weight
        }
        m.trainingRMS = (se / sw).squareRoot()
        let stride_ = max(1, usable.count / 300)
        m.posePoints = stride(from: 0, to: usable.count, by: stride_).map { usable[$0].features.poseVector }
        m.trainedOn = usable.count
        return m
    }

    private mutating func solve(_ samples: [MappingSample], targets: [CGPoint], weights w: [Double]) -> Bool {
        let X = samples.map { Self.basis($0.features, level: level) }
        let p = X[0].count
        // Weighted ridge: (X^T W X + λI) β = X^T W y. Intercept not penalized.
        var A = Array(repeating: Array(repeating: 0.0, count: p), count: p)
        var B = Array(repeating: [0.0, 0.0], count: p)
        for (i, x) in X.enumerated() {
            for a in 0..<p {
                for b in 0..<p { A[a][b] += w[i] * x[a] * x[b] }
                B[a][0] += w[i] * x[a] * Double(targets[i].x)
                B[a][1] += w[i] * x[a] * Double(targets[i].y)
            }
        }
        let wsum = w.reduce(0, +)
        for a in 1..<p { A[a][a] += hyper.ridge * wsum }
        guard let sol = Self.solveLinear(A, B) else { return false }
        beta = [sol.map { $0[0] }, sol.map { $0[1] }]
        centers = []; alpha = []

        guard level >= 3, hyper.useKernel, samples.count >= 8 else { return true }
        // Kernel ridge on residuals over the strongest (highest-weight) points.
        let idx = Array(samples.indices.sorted { w[$0] > w[$1] }.prefix(hyper.maxKernelPoints))
        let C = idx.map { samples[$0].features.vector }
        let n = C.count
        let s2 = 2 * hyper.kernelSigma * hyper.kernelSigma
        var K = Array(repeating: Array(repeating: 0.0, count: n), count: n)
        var R = Array(repeating: [0.0, 0.0], count: n)
        let saved = self
        for (r, i) in idx.enumerated() {
            for c in 0..<n { K[r][c] = exp(-Self.dist2(C[r], C[c]) / s2) }
            K[r][r] += hyper.kernelRidge / max(w[i], 1e-6)
            let pred = saved.predict(samples[i].features)
            R[r] = [Double(targets[i].x - pred.x), Double(targets[i].y - pred.y)]
        }
        guard let a = Self.solveLinear(K, R) else { return true }
        centers = C
        alpha = [a.map { $0[0] }, a.map { $0[1] }]
        return true
    }

    static func dist2(_ a: [Double], _ b: [Double]) -> Double {
        var s = 0.0
        for i in 0..<min(a.count, b.count) { let d = a[i] - b[i]; s += d * d }
        return s
    }

    /// Gaussian elimination with partial pivoting; B has multiple columns.
    static func solveLinear(_ Ain: [[Double]], _ Bin: [[Double]]) -> [[Double]]? {
        var A = Ain, B = Bin
        let n = A.count
        for col in 0..<n {
            var piv = col
            for r in col + 1..<n where abs(A[r][col]) > abs(A[piv][col]) { piv = r }
            guard abs(A[piv][col]) > 1e-12 else { return nil }
            A.swapAt(col, piv); B.swapAt(col, piv)
            let d = A[col][col]
            for r in col + 1..<n {
                let f = A[r][col] / d
                if f == 0 { continue }
                for c in col..<n { A[r][c] -= f * A[col][c] }
                for k in 0..<B[r].count { B[r][k] -= f * B[col][k] }
            }
        }
        var X = B
        for r in stride(from: n - 1, through: 0, by: -1) {
            for k in 0..<X[r].count {
                var s = B[r][k]
                for c in r + 1..<n { s -= A[r][c] * X[c][k] }
                X[r][k] = s / A[r][r]
            }
        }
        return X
    }
}
