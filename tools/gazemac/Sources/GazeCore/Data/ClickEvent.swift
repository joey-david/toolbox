import Foundation
import CoreGraphics

public enum LabelKind: String, Codable, Sendable {
    /// Explicit correction via the overlay: strong positive for the
    /// corrected target, strong negative for the original one.
    case corrected
    /// Fixation from a calibration dot.
    case calibration
    /// The UI reacted the way a hit on the target should (focus moved,
    /// value toggled, window/menu appeared).
    case confirmed
    /// Nothing went wrong within the feedback window. Evidence, not proof.
    case weak
    /// Ambiguous, overlapping, missing feedback: excluded for now.
    case uncertain
    /// The user said the wink itself was unintended.
    case accidental
    /// Recenter shortcut: the user was looking at the mouse pointer.
    case pointer

    public var isStrong: Bool { self == .corrected || self == .calibration || self == .pointer }
}

public struct Label: Codable, Sendable, Equatable {
    public var kind: LabelKind
    public var weight: Double
    /// Where the user was looking (global screen px).
    public var target: GazeTarget?
    /// Where the user was *not* looking (the wrongly clicked element).
    public var negative: CGRect?

    public init(kind: LabelKind, weight: Double, target: GazeTarget? = nil, negative: CGRect? = nil) {
        self.kind = kind; self.weight = weight; self.target = target; self.negative = negative
    }
}

/// What happened after the click, gathered during the feedback window.
public struct ClickOutcome: Codable, Sendable, Equatable {
    /// AX state (focus/window/value/menus) differed shortly after the click.
    public var uiChanged: Bool?
    /// Corrected intended point (global px), if the user corrected.
    public var correctedPoint: CGPoint?
    /// Candidate that contains the corrected point, if any.
    public var correctedTarget: UITarget?
    public var accidental: Bool = false
    public var finalizedAt: Date?

    public init(uiChanged: Bool? = nil, correctedPoint: CGPoint? = nil,
                correctedTarget: UITarget? = nil, accidental: Bool = false) {
        self.uiChanged = uiChanged; self.correctedPoint = correctedPoint
        self.correctedTarget = correctedTarget; self.accidental = accidental
    }
}

/// Everything recorded about one wink-triggered click.
public struct ClickEvent: Codable, Sendable, Identifiable {
    public var id: UUID
    public var time: Date
    public var wink: WinkSide
    public var appBundleID: String?
    /// Display bounds the gaze model maps to (global px).
    public var screen: CGRect
    public var fixation: Fixation
    /// Gaze samples from the ~300 ms before wink onset.
    public var gazeHistory: [GazeSampleRecord]
    public var candidates: [UITarget]
    public var resolution: Resolution
    public var clicked: Bool
    public var outcome: ClickOutcome
    public var label: Label?
    /// Relative file names inside the event's folder (encrypted at rest).
    public var eyePatchFile: String?
    /// More eye patches from across the fixation window (temporal context).
    public var extraEyePatchFiles: [String]?
    public var screenshotFile: String?
    public var landmarks: [[Float]]?

    public init(id: UUID = UUID(), time: Date = Date(), wink: WinkSide, appBundleID: String?,
                screen: CGRect, fixation: Fixation, gazeHistory: [GazeSampleRecord],
                candidates: [UITarget], resolution: Resolution, clicked: Bool) {
        self.id = id; self.time = time; self.wink = wink; self.appBundleID = appBundleID
        self.screen = screen; self.fixation = fixation; self.gazeHistory = gazeHistory
        self.candidates = candidates; self.resolution = resolution; self.clicked = clicked
        self.outcome = ClickOutcome()
    }
}

/// Turns an event plus its outcome into a training label.
public struct LabelPolicy: Codable, Sendable, Equatable {
    public var correctedWeight = 1.0
    public var confirmedWeight = 0.5
    public var weakWeight = 0.1
    /// Labels whose region is bigger than this (px, either side) say too
    /// little about gaze to be useful.
    public var maxRegionSide: Double = 400
    /// Half-size of the box put around a corrected point with no element.
    public var correctedPointRadius: Double = 10
    /// Runner-up posterior above which the click counts as ambiguous.
    public var ambiguousRunnerUp: Double = 0.25
    /// Apps whose uncorrected clicks on UI elements count as (weak/confirmed)
    /// evidence of where the user looked. Elsewhere (e.g. casually pausing a
    /// video in another browser) only explicit corrections are trained on.
    public var implicitLabelApps: [String] = ["com.apple.Safari", "com.apple.SafariTechnologyPreview",
                                              "com.apple.WebKit.WebContent"]
    public init() {}

    public func label(for e: ClickEvent) -> Label {
        let o = e.outcome
        let original = e.resolution.target?.rect
        if o.accidental { return Label(kind: .accidental, weight: 0) }
        if let p = o.correctedPoint {
            let target: GazeTarget
            if let t = o.correctedTarget, max(t.rect.width, t.rect.height) <= maxRegionSide {
                target = .region(t.rect)
            } else {
                let r = correctedPointRadius
                target = .region(CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            }
            let negative = (original?.contains(p) ?? false) ? nil : original
            return Label(kind: .corrected, weight: correctedWeight, target: target, negative: negative)
        }
        guard e.clicked, e.resolution.decision == .snap || e.resolution.decision == .raw,
              implicitLabelApps.contains(e.appBundleID ?? "") else {
            return Label(kind: .uncertain, weight: 0)
        }
        let runnerUp = e.resolution.ranked.dropFirst().first?.posterior ?? 0
        let overlapping = e.resolution.ranked.count > 1
            && e.resolution.ranked[0].target.rect.intersects(e.resolution.ranked[1].target.rect)
            && !e.resolution.ranked[0].target.rect.contains(e.resolution.ranked[1].target.rect)
        guard let rect = e.resolution.target?.rect,
              max(rect.width, rect.height) <= maxRegionSide,
              runnerUp < ambiguousRunnerUp, !overlapping else {
            return Label(kind: .uncertain, weight: 0)
        }
        if o.uiChanged == true {
            return Label(kind: .confirmed, weight: confirmedWeight, target: .region(rect))
        }
        return Label(kind: .weak, weight: weakWeight, target: .region(rect))
    }

    /// Converts a label into a calibrator sample (normalized coordinates).
    public static func mappingSample(for e: ClickEvent, label: Label) -> MappingSample? {
        guard label.weight > 0, let t = label.target else { return nil }
        let s = e.screen
        func norm(_ r: CGRect) -> CGRect {
            CGRect(x: (r.minX - s.minX) / s.width, y: (r.minY - s.minY) / s.height,
                   width: r.width / s.width, height: r.height / s.height)
        }
        let target: GazeTarget
        switch t {
        case .point(let p):
            target = .point(CGPoint(x: (p.x - s.minX) / s.width, y: (p.y - s.minY) / s.height))
        case .region(let r):
            target = .region(norm(r))
        }
        return MappingSample(features: e.fixation.features, target: target, weight: label.weight)
    }
}
