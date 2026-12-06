import Foundation

/// End-user metrics. The primary one is first-attempt click success per
/// intentional wink; raw gaze error is secondary.
public struct InteractionMetrics: Codable, Sendable, Equatable {
    public var winks = 0
    public var clicks = 0
    public var corrections = 0
    public var accidental = 0
    public var refused = 0
    public var confirmed = 0
    /// Outcomes of the most recent intentional winks (true = right first time).
    public var recent: [Bool] = []
    public var latenciesMs: [Double] = []
    public var trackingStarted: Date?
    public var trackedSeconds: Double = 0

    public init() {}

    public mutating func record(_ label: LabelKind, clicked: Bool, refused wasRefused: Bool) {
        winks += 1
        if clicked { clicks += 1 }
        if wasRefused { refused += 1 }
        switch label {
        case .accidental: accidental += 1; return     // not an intentional wink
        case .corrected: corrections += 1
        case .confirmed: confirmed += 1
        default: break
        }
        recent.append(clicked && label != .corrected)
        if recent.count > 100 { recent.removeFirst(recent.count - 100) }
    }

    public mutating func recordLatency(_ ms: Double) {
        latenciesMs.append(ms)
        if latenciesMs.count > 200 { latenciesMs.removeFirst(latenciesMs.count - 200) }
    }

    /// Successful first-attempt clicks per 100 intentional winks (recent window).
    public var firstAttemptSuccess: Double? {
        recent.isEmpty ? nil : 100 * Double(recent.filter { $0 }.count) / Double(recent.count)
    }

    public var correctionsPer100Clicks: Double? {
        clicks == 0 ? nil : 100 * Double(corrections) / Double(clicks)
    }

    public var falseClicksPerHour: Double? {
        trackedSeconds < 60 ? nil : Double(accidental) / (trackedSeconds / 3600)
    }

    public var medianLatencyMs: Double? {
        guard !latenciesMs.isEmpty else { return nil }
        return latenciesMs.sorted()[latenciesMs.count / 2]
    }
}
