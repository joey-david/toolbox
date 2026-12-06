import Foundation
import CoreGraphics

/// Clickable elements reported by the Safari userscript for one page.
/// Rects are CSS pixels relative to the viewport.
public struct DOMSnapshot: Codable, Sendable {
    public struct Element: Codable, Sendable, Equatable {
        public var x: Double, y: Double, w: Double, h: Double
        public var tag: String
        public var role: String?
        public var type: String?
        public var label: String?
        /// Only clickable through `cursor: pointer` / JS handlers.
        public var pointer: Bool?
    }
    public var token: String
    public var url: String
    public var title: String?
    public var vw: Double          // window.innerWidth
    public var vh: Double
    public var ts: Double          // ms since epoch
    public var elements: [Element]
    public var receivedAt: Date?

    /// Converts to screen targets, given the web area's screen frame (from
    /// Accessibility). The CSS→screen scale is derived from the widths, so
    /// page zoom and Retina scaling cancel out.
    public func targets(webArea: CGRect, firstID: Int) -> [UITarget] {
        guard vw > 0, webArea.width > 0 else { return [] }
        let s = Double(webArea.width) / vw
        return elements.enumerated().compactMap { i, e in
            let r = CGRect(x: Double(webArea.minX) + e.x * s, y: Double(webArea.minY) + e.y * s, width: e.w * s, height: e.h * s)
            guard r.width >= 2, r.height >= 2, r.intersects(webArea) else { return nil }
            return UITarget(id: firstID + i, rect: r.intersection(webArea), role: Self.axRole(e),
                            subrole: nil, title: e.label ?? "", source: "dom")
        }
    }

    static func axRole(_ e: Element) -> String {
        switch e.role?.lowercased() {
        case "button": return "AXButton"
        case "link": return "AXLink"
        case "tab": return "AXTab"
        case "menuitem", "menuitemcheckbox", "menuitemradio": return "AXMenuItem"
        case "checkbox", "switch": return "AXCheckBox"
        case "radio": return "AXRadioButton"
        case "option": return "AXCell"
        case "textbox", "searchbox", "combobox": return "AXTextField"
        default: break
        }
        switch e.tag.lowercased() {
        case "a": return "AXLink"
        case "button", "summary": return "AXButton"
        case "select": return "AXPopUpButton"
        case "textarea": return "AXTextArea"
        case "input":
            switch e.type?.lowercased() {
            case "checkbox": return "AXCheckBox"
            case "radio": return "AXRadioButton"
            case "button", "submit", "reset", "image": return "AXButton"
            case "range": return "AXSlider"
            default: return "AXTextField"
            }
        default: return e.pointer == true ? "DOMPointer" : "AXGroup"
        }
    }
}

public enum TargetMerge {
    /// Adds DOM targets the accessibility tree missed. Where both describe
    /// the same element (IoU ≥ 0.6) the AX one is kept: it is current at
    /// click time, while the DOM snapshot can be a few hundred ms old.
    public static func merge(ax: [UITarget], dom: [UITarget], near p: CGPoint, radius: Double) -> [UITarget] {
        var out = ax
        for d in dom {
            let nearest = CGPoint(x: min(max(p.x, d.rect.minX), d.rect.maxX), y: min(max(p.y, d.rect.minY), d.rect.maxY))
            guard hypot(Double(nearest.x - p.x), Double(nearest.y - p.y)) <= radius else { continue }
            if out.contains(where: { iou($0.rect, d.rect) >= 0.6 }) { continue }
            var t = d
            t.id = (out.map(\.id).max() ?? -1) + 1
            out.append(t)
        }
        return out
    }

    public static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let ia = Double(i.width * i.height)
        return ia / (Double(a.width * a.height) + Double(b.width * b.height) - ia)
    }
}

/// A gaze label not tied to a wink click, e.g. "I'm looking at the mouse
/// pointer right now" (recenter shortcut). Saved with eye patches.
public struct GazeLabelEvent: Codable, Sendable, Identifiable {
    public var id = UUID()
    public var time = Date()
    public var kind: LabelKind
    public var screen: CGRect
    public var fixation: Fixation
    public var gazeHistory: [GazeSampleRecord]
    /// Where the user was looking (global points).
    public var target: CGPoint
    /// Where the model thought they were looking (incl. drift correction).
    public var predicted: CGPoint
    public var eyePatchFiles: [String] = []
    public var landmarks: [[Float]]?
    public var appBundleID: String?

    public init(kind: LabelKind, screen: CGRect, fixation: Fixation, gazeHistory: [GazeSampleRecord],
                target: CGPoint, predicted: CGPoint) {
        self.kind = kind; self.screen = screen; self.fixation = fixation; self.gazeHistory = gazeHistory
        self.target = target; self.predicted = predicted
    }

    public var offset: Double { hypot(Double(target.x - predicted.x), Double(target.y - predicted.y)) }
}
