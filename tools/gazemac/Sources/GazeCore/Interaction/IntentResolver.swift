import Foundation
import CoreGraphics

/// A clickable thing on screen (from the accessibility tree or the DOM).
public struct UITarget: Codable, Sendable, Equatable, Hashable {
    public var id: Int
    /// Global screen coordinates, top-left origin (CoreGraphics / AX space).
    public var rect: CGRect
    public var role: String
    public var subrole: String?
    public var title: String
    public var source: String

    public init(id: Int, rect: CGRect, role: String, subrole: String? = nil, title: String = "",
                source: String = "ax") {
        self.id = id; self.rect = rect; self.role = role; self.subrole = subrole
        self.title = title; self.source = source
    }

    public func hash(into h: inout Hasher) { h.combine(id) }
}

public struct ResolverConfig: Codable, Sendable, Equatable {
    /// Posterior needed to act on a snapped target.
    public var snapThreshold: Double = 0.6
    /// Prior of "no element: the user means the raw point" (canvas, text, ...).
    public var backgroundPrior: Double = 0.15
    /// Never snap onto these (substring match, case-insensitive) when the
    /// gaze point is outside them: destructive or financially consequential.
    public var guardedKeywords: [String] = [
        "delete", "remove", "erase", "trash", "discard", "empty", "format", "uninstall",
        "pay", "buy", "purchase", "checkout", "check out", "place order", "order now",
        "subscribe", "transfer", "send money", "confirm payment", "sign out", "log out",
        "force quit", "shut down", "restart", "don't save", "revert",
    ]
    public var rolePriors: [String: Double] = [
        "AXButton": 1.0, "AXLink": 1.0, "AXMenuItem": 1.0, "AXMenuBarItem": 1.0,
        "AXMenuButton": 1.0, "AXPopUpButton": 1.0, "AXCheckBox": 0.9, "AXRadioButton": 0.9,
        "AXTab": 0.9, "AXDisclosureTriangle": 0.8, "AXTextField": 0.8, "AXTextArea": 0.6,
        "AXComboBox": 0.8, "AXSearchField": 0.8, "AXSlider": 0.6, "AXIncrementor": 0.6,
        "AXCell": 0.6, "AXRow": 0.5, "AXImage": 0.4, "AXStaticText": 0.3, "AXHeading": 0.3,
        "AXDockItem": 1.0, "AXGroup": 0.15, "DOMPointer": 0.7,
    ]
    public var defaultRolePrior: Double = 0.3
    public init() {}

    public func prior(for t: UITarget) -> Double {
        rolePriors[t.subrole ?? ""] ?? rolePriors[t.role] ?? defaultRolePrior
    }

    public func isGuarded(_ t: UITarget) -> Bool {
        let s = t.title.lowercased()
        return !s.isEmpty && guardedKeywords.contains { s.contains($0) }
    }
}

public struct Resolution: Codable, Sendable, Equatable {
    public enum Decision: String, Codable, Sendable {
        /// Click inside the chosen target.
        case snap
        /// Click the raw gaze point (nothing clearly intended, or canvas).
        case raw
        /// Ambiguous between targets; caller may show a chooser or click raw.
        case ambiguous
        /// Would snap onto a guarded (destructive/financial) target: don't click.
        case refused
    }
    public var decision: Decision
    public var clickPoint: CGPoint
    public var target: UITarget?
    public var posterior: Double
    /// Candidates with posteriors, best first.
    public var ranked: [RankedTarget]
}

public struct RankedTarget: Codable, Sendable, Equatable {
    public var target: UITarget
    public var posterior: Double
}

/// P(e | g, c) ∝ P(g | e) P(e | c). The gaze likelihood assumes the user
/// looks uniformly somewhere inside the element and the tracker adds
/// isotropic Gaussian noise with std `sigma`, so P(g | e) = mass of the
/// Gaussian over the element divided by its area (separable in x and y).
public struct IntentResolver: Sendable {
    public var config: ResolverConfig
    public init(config: ResolverConfig = ResolverConfig()) { self.config = config }

    public static func likelihood(of rect: CGRect, gaze g: CGPoint, sigma: Double) -> Double {
        let area = max(1.0, Double(rect.width * rect.height))
        let mx = normalCDF((Double(rect.maxX - g.x)) / sigma) - normalCDF((Double(rect.minX - g.x)) / sigma)
        let my = normalCDF((Double(rect.maxY - g.y)) / sigma) - normalCDF((Double(rect.minY - g.y)) / sigma)
        return max(0, mx) * max(0, my) / area
    }

    static func normalCDF(_ z: Double) -> Double { 0.5 * erfc(-z / 2.0.squareRoot()) }

    public func resolve(gaze g: CGPoint, sigma: Double, candidates: [UITarget],
                        screen: CGRect) -> Resolution {
        let bg = config.backgroundPrior / max(1, Double(screen.width * screen.height))
        var scored: [(UITarget, Double)] = candidates
            .filter { $0.rect.width >= 1 && $0.rect.height >= 1 }
            .map { ($0, Self.likelihood(of: $0.rect, gaze: g, sigma: sigma) * config.prior(for: $0)) }
        let total = scored.reduce(bg) { $0 + $1.1 }
        scored = scored.map { ($0.0, $0.1 / total) }.sorted { $0.1 > $1.1 }
        let ranked = scored.map { RankedTarget(target: $0.0, posterior: $0.1) }
        let pBackground = bg / total

        guard let (top, p) = scored.first, p > pBackground else {
            return Resolution(decision: .raw, clickPoint: g, target: nil, posterior: pBackground, ranked: ranked)
        }
        let inside = top.rect.contains(g)
        if p < config.snapThreshold {
            // Not confident. Clicking the raw point is a plain eye-mouse click.
            return Resolution(decision: inside ? .raw : .ambiguous, clickPoint: g,
                              target: inside ? top : nil, posterior: p, ranked: ranked)
        }
        if !inside && config.isGuarded(top) {
            return Resolution(decision: .refused, clickPoint: g, target: top, posterior: p, ranked: ranked)
        }
        return Resolution(decision: .snap, clickPoint: Self.clickPoint(in: top.rect, toward: g),
                          target: top, posterior: p, ranked: ranked)
    }

    /// Keep the raw point when it's inside (text fields, large rows);
    /// otherwise move to the nearest point safely inside the element.
    public static func clickPoint(in r: CGRect, toward g: CGPoint) -> CGPoint {
        let inset = r.insetBy(dx: min(4, r.width / 4), dy: min(4, r.height / 4))
        if inset.contains(g) { return g }
        return CGPoint(x: min(max(g.x, inset.minX), inset.maxX), y: min(max(g.y, inset.minY), inset.maxY))
    }
}
