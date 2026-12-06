import AppKit
import ApplicationServices
import GazeCore

/// Finds clickable elements near a point via macOS Accessibility.
///
/// Instead of walking whole AX trees (slow in browsers), it hit-tests a
/// small ring pattern around the gaze point and climbs from each hit to the
/// nearest actionable ancestor.
final class AccessibilityTargets {
    struct Result {
        var targets: [UITarget]
        var elements: [Int: AXUIElement]
        /// App owning the element under the gaze point.
        var pid: pid_t?
        var bundleID: String?
        /// A password field is under the gaze point or focused.
        var secure: Bool
        /// Web content under the gaze point (Safari/WebKit): its screen
        /// frame, URL and window title, for matching DOM snapshots.
        var webArea: (frame: CGRect, url: String?, title: String?)?
    }

    struct UIState: Equatable {
        var focusedPid: pid_t?
        var focusedWindowTitle: String?
        var focusedElement: Int?
        var targetValue: String?
        var targetSelected: String?
        var windowCount: Int?
    }

    static let clickableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton",
        "AXCheckBox", "AXRadioButton", "AXTab", "AXDisclosureTriangle", "AXTextField", "AXTextArea",
        "AXComboBox", "AXSearchField", "AXSlider", "AXIncrementor", "AXCell", "AXRow", "AXDockItem",
        "AXImage", "AXColorWell", "AXSwitch", "AXToggle",
    ]
    static let stopRoles: Set<String> = ["AXWindow", "AXApplication", "AXWebArea", "AXScrollArea", "AXSplitGroup"]

    private let systemWide = AXUIElementCreateSystemWide()

    init() {
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Asks Chromium/Electron apps to build their accessibility tree, so web
    /// content exposes buttons and links (no browser extension needed for
    /// basic DOM targets).
    static func enableAccessibility(for app: NSRunningApplication) {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    func collect(around p: CGPoint, radius: Double, screen: CGRect) -> Result {
        var result = Result(targets: [], elements: [:], pid: nil, bundleID: nil, secure: false)
        var seen = Set<CFHashCode>()
        var points = [p]
        for r in [radius * 0.5, radius] {
            for k in 0..<8 {
                let a = Double(k) * .pi / 4 + (r == radius ? .pi / 8 : 0)
                points.append(CGPoint(x: p.x + r * cos(a), y: p.y + r * sin(a)))
            }
        }
        let maxSide = max(screen.width, screen.height) * 0.6

        for (i, q) in points.enumerated() where screen.contains(q) {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(systemWide, Float(q.x), Float(q.y), &hit) == .success,
                  let hit else { continue }
            if i == 0 {
                var pid: pid_t = 0
                if AXUIElementGetPid(hit, &pid) == .success {
                    result.pid = pid
                    result.bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                }
                if string(hit, kAXSubroleAttribute) == "AXSecureTextField" { result.secure = true }
            }
            var el: AXUIElement? = hit
            for _ in 0..<7 {
                guard let cur = el else { break }
                let h = CFHash(cur)
                if seen.contains(h) { break }
                seen.insert(h)
                let role = string(cur, kAXRoleAttribute) ?? ""
                if Self.stopRoles.contains(role) {
                    if i == 0, role == "AXWebArea", result.webArea == nil, let f = frame(cur) {
                        var u: CFTypeRef?
                        AXUIElementCopyAttributeValue(cur, "AXURL" as CFString, &u)
                        let url = (u as? URL)?.absoluteString ?? (u as? String)
                        var title: String?
                        if let win = element(cur, kAXWindowAttribute) { title = string(win, kAXTitleAttribute) }
                        result.webArea = (f, url, title)
                    }
                    break
                }
                if isActionable(cur, role: role), let frame = frame(cur),
                   frame.width >= 2, frame.height >= 2, max(frame.width, frame.height) <= maxSide {
                    let id = result.targets.count
                    let subrole = string(cur, kAXSubroleAttribute)
                    if subrole == "AXSecureTextField" && frame.contains(p) { result.secure = true }
                    result.targets.append(UITarget(id: id, rect: frame, role: role, subrole: subrole,
                                                   title: title(cur), source: "ax"))
                    result.elements[id] = cur
                    break
                }
                el = parent(cur)
            }
        }
        if result.webArea == nil, let pid = result.pid,
           NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.hasPrefix("com.apple.Safari") == true {
            result.webArea = findWebArea(at: p)
        }
        if let focused = element(systemWide, kAXFocusedUIElementAttribute),
           string(focused, kAXSubroleAttribute) == "AXSecureTextField" {
            result.secure = true
        }
        return result
    }

    /// Climbs from the element at `p` to its AXWebArea (deep DOM trees).
    private func findWebArea(at p: CGPoint) -> (frame: CGRect, url: String?, title: String?)? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(p.x), Float(p.y), &hit) == .success else { return nil }
        var el = hit
        for _ in 0..<40 {
            guard let cur = el else { return nil }
            let role = string(cur, kAXRoleAttribute)
            if role == "AXWebArea", let f = frame(cur) {
                var u: CFTypeRef?
                AXUIElementCopyAttributeValue(cur, "AXURL" as CFString, &u)
                let url = (u as? URL)?.absoluteString ?? (u as? String)
                let title = element(cur, kAXWindowAttribute).flatMap { string($0, kAXTitleAttribute) }
                return (f, url, title)
            }
            if role == "AXWindow" || role == "AXApplication" { return nil }
            el = parent(cur)
        }
        return nil
    }

    func uiState(target: AXUIElement?) -> UIState {
        var s = UIState()
        if let app = element(systemWide, kAXFocusedApplicationAttribute) {
            var pid: pid_t = 0
            if AXUIElementGetPid(app, &pid) == .success { s.focusedPid = pid }
            if let win = element(app, kAXFocusedWindowAttribute) { s.focusedWindowTitle = string(win, kAXTitleAttribute) }
            var windows: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
               let arr = windows as? [AnyObject] { s.windowCount = arr.count }
        }
        if let f = element(systemWide, kAXFocusedUIElementAttribute) { s.focusedElement = Int(bitPattern: CFHash(f)) }
        if let t = target {
            s.targetValue = valueString(t, kAXValueAttribute)
            s.targetSelected = valueString(t, kAXSelectedAttribute)
        }
        return s
    }

    // MARK: AX helpers

    private func isActionable(_ el: AXUIElement, role: String) -> Bool {
        if Self.clickableRoles.contains(role) { return true }
        var names: CFArray?
        if AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] {
            return arr.contains(kAXPressAction as String)
        }
        return false
    }

    private func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func valueString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
        if let s = v as? String { return String(s.prefix(200)) }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func parent(_ el: AXUIElement) -> AXUIElement? { element(el, kAXParentAttribute) }

    private func title(_ el: AXUIElement) -> String {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let s = string(el, attr), !s.isEmpty { return String(s.prefix(120)) }
        }
        if let s = string(el, kAXValueAttribute), !s.isEmpty, s.count <= 60 { return s }
        return ""
    }

    private func frame(_ el: AXUIElement) -> CGRect? {
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, "AXFrame" as CFString, &v) == .success, let v,
           CFGetTypeID(v) == AXValueGetTypeID() {
            var r = CGRect.zero
            if AXValueGetValue(v as! AXValue, .cgRect, &r) { return r }
        }
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pt), AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}

enum Clicker {
    /// Posts a real mouse click at `p` (global CG coordinates).
    static func click(at p: CGPoint, side: WinkSide) {
        let src = CGEventSource(stateID: .hidSystemState)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = side == .left
            ? (.leftMouseDown, .leftMouseUp, .left) : (.rightMouseDown, .rightMouseUp, .right)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: button)?
            .post(tap: .cghidEventTap)
        let d = CGEvent(mouseEventSource: src, mouseType: down, mouseCursorPosition: p, mouseButton: button)
        let u = CGEvent(mouseEventSource: src, mouseType: up, mouseCursorPosition: p, mouseButton: button)
        d?.setIntegerValueField(.mouseEventClickState, value: 1)
        u?.setIntegerValueField(.mouseEventClickState, value: 1)
        d?.post(tap: .cghidEventTap)
        usleep(12_000)
        u?.post(tap: .cghidEventTap)
    }
}
