import Foundation
import CoreGraphics

/// Everything recorded while the user looked at one calibration dot: the
/// raw per-frame features, landmarks and eye images (for later fine-tuning
/// of the vision model, not just the mapping).
public struct CalibrationFrame: Codable, Sendable {
    public var time: TimeInterval
    public var features: GazeFeatures
    public var landmarks: [[Float]]?
    public var eyePatchFile: String?
    public init(time: TimeInterval, features: GazeFeatures, landmarks: [[Float]]?, eyePatchFile: String?) {
        self.time = time; self.features = features; self.landmarks = landmarks; self.eyePatchFile = eyePatchFile
    }
}

public struct CalibrationDot: Codable, Sendable {
    /// Normalized target on the display, and the same in global points.
    public var target: CGPoint
    public var targetPoints: CGPoint
    public var holdout: Bool
    public var warmup: Bool
    public var frames: [CalibrationFrame]
    /// Median distance of raw gaze from its median (normalized units).
    public var dispersion: Double
    public var accepted: Bool
    public init(target: CGPoint, targetPoints: CGPoint, holdout: Bool, warmup: Bool, frames: [CalibrationFrame],
                dispersion: Double, accepted: Bool) {
        self.target = target; self.targetPoints = targetPoints; self.holdout = holdout; self.warmup = warmup
        self.frames = frames; self.dispersion = dispersion; self.accepted = accepted
    }
}

public struct CalibrationSession: Codable, Sendable, Identifiable {
    public var id = UUID()
    public var time = Date()
    public var kind: String
    public var screen: CGRect
    public var captureFormat: String
    public var dots: [CalibrationDot] = []
    public init(kind: String, screen: CGRect, captureFormat: String) {
        self.kind = kind; self.screen = screen; self.captureFormat = captureFormat
    }

    /// Median features over a dot's frames plus their raw-gaze dispersion.
    public static func summarize(_ frames: [CalibrationFrame]) -> (GazeFeatures, Double)? {
        guard !frames.isEmpty else { return nil }
        func med(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let f = frames.map(\.features)
        let m = GazeFeatures(rawX: med(f.map(\.rawX)), rawY: med(f.map(\.rawY)), yaw: med(f.map(\.yaw)),
                             pitch: med(f.map(\.pitch)), originX: med(f.map(\.originX)), originY: med(f.map(\.originY)),
                             originZ: med(f.map(\.originZ)), luma: f.compactMap(\.luma).isEmpty ? nil : med(f.compactMap(\.luma)))
        let disp = med(f.map { hypot($0.rawX - m.rawX, $0.rawY - m.rawY) })
        return (m, disp)
    }
}
