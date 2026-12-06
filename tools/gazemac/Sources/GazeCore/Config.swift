import Foundation

/// User-editable settings, stored as plain JSON at
/// `~/Library/Application Support/GazeMac/config.json`.
public struct AppConfig: Codable, Sendable, Equatable {
    public var wink = WinkDetector.Config()
    public var resolver = ResolverConfig()
    public var labels = LabelPolicy()
    public var calibratorPolicy = OnlineCalibrator.Policy()

    /// Seconds after a click during which ⌥⇧` can correct it; silence after
    /// this counts as weak evidence of success.
    public var feedbackWindow: Double = 5
    /// Delay before checking whether the UI reacted to the click.
    public var uiChangeCheckDelay: Double = 0.6
    /// Fixation window before wink onset.
    public var fixationWindow: Double = 0.3
    /// Fixation tolerance: samples within this radius (pt) of the latest
    /// ones count as the same fixation; at least `fixationMinSamples`.
    /// Relaxed automatically when you report a wrong "no stable gaze".
    public var fixationClusterRadius: Double = 120
    public var fixationMinSamples = 3
    /// Lower bound on gaze uncertainty (px) given to the resolver.
    public var sigmaFloorPx: Double = 35
    /// Radius (px) around the gaze point searched for clickable elements.
    public var candidateRadiusPx: Double = 140
    /// What to do when the resolver can't decide: "raw" clicks the gaze
    /// point, "skip" does nothing.
    public var ambiguousAction: String = "raw"
    /// Snap to UI elements (false = always click the raw gaze point).
    public var snapToTargets = true
    /// Head turned further than this (radians) disables winks.
    public var maxHeadYaw: Double = 0.5
    public var showGazeDot = true
    /// "subtle" (small faint ring, visible if you look for it) or "full"
    /// (dot + uncertainty disc).
    public var gazeDotStyle = "subtle"
    /// Local port + shared secret for the Safari userscript DOM bridge.
    public var domBridgePort = 47123
    public var domBridgeToken = ""
    /// Set once the guided wink setup (⌥⇧W) has personalized the thresholds.
    public var winkTrained = false
    /// Bumped when the wink detector's threshold semantics change; older
    /// fitted thresholds are discarded on load.
    public var winkModelVersion = AppConfig.currentWinkModelVersion
    public static let currentWinkModelVersion = 2
    /// Camera capture mode (MacBook Air M5: 1760x1328 4:3 is the widest view).
    public var captureWidth = 1760
    public var captureHeight = 1328
    public var cameraHorizontalFOV: Double = 91.6
    /// Head-placement novelty (scaled units, ~10-15 cm or ~0.3 rad) above
    /// which uncertainty grows and a quick recalibration is suggested.
    public var noveltyThreshold: Double = 1.0
    public var smoothingMinCutoff: Double = 0.8
    public var smoothingBeta: Double = 0.015

    /// Persist eye patches of clicks (needed for later model fine-tuning).
    public var saveEyePatches = true
    /// Persist pre-click screenshots. Off by default: they're only held in
    /// memory for the correction overlay.
    public var saveScreenshots = false
    /// Apps never captured or trained on (password managers, etc.).
    public var excludedBundleIDs: [String] = [
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password",
        "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.loginwindow",
        "com.apple.SecurityAgent", "com.apple.systempreferences.PasswordsSettings",
    ]

    public init() {}

    /// Loads the user's config, filling any missing keys (e.g. settings
    /// added in a newer version) from the defaults.
    public static func load(from url: URL) -> AppConfig {
        guard let d = try? Data(contentsOf: url),
              var user = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let defData = try? JSONEncoder().encode(AppConfig()),
              let defaults = try? JSONSerialization.jsonObject(with: defData) as? [String: Any],
              let merged = try? JSONSerialization.data(withJSONObject: merge(defaults, migrate(&user))),
              let c = try? JSONDecoder().decode(AppConfig.self, from: merged) else { return AppConfig() }
        return c
    }

    static func migrate(_ user: inout [String: Any]) -> [String: Any] {
        if (user["winkModelVersion"] as? Int ?? 1) < currentWinkModelVersion {
            user["wink"] = nil
            user["winkTrained"] = false
            user["winkModelVersion"] = currentWinkModelVersion
        }
        return user
    }

    static func merge(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        var out = base
        for (k, v) in over {
            if let b = base[k] as? [String: Any], let o = v as? [String: Any] {
                out[k] = merge(b, o)
            } else {
                out[k] = v
            }
        }
        return out
    }

    public func save(to url: URL) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(self) { try? d.write(to: url, options: [.atomic]) }
    }
}
