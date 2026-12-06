import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

/// Pre-click screenshots of the main display (our own windows excluded).
final class ScreenSnapshotter {
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }
    static func requestPermission() { _ = CGRequestScreenCaptureAccess() }

    func invalidate() { filter = nil }

    private func prepare() async throws {
        if filter != nil { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
        else { throw CocoaError(.featureUnsupported) }
        let mine = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        let c = SCStreamConfiguration()
        c.width = display.width          // points: half the Retina pixels, plenty for the overlay
        c.height = display.height
        c.showsCursor = false
        config = c
    }

    func capture() async -> CGImage? {
        guard Self.hasPermission else { return nil }
        do {
            try await prepare()
            guard let filter, let config else { return nil }
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            filter = nil
            Log.info("screenshot failed: \(error.localizedDescription)")
            return nil
        }
    }
}

/// Global hotkeys via Carbon (no Accessibility needed, and the key press is
/// consumed instead of reaching the frontmost app).
final class HotKeys {
    private var refs: [EventHotKeyRef?] = []
    private var handlers: [UInt32: () -> Void] = [:]
    private var handlerRef: EventHandlerRef?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<HotKeys>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { me.handlers[id.id]?() }
            return noErr
        }, 1, &spec, me, &handlerRef)
    }

    /// keyCode: kVK_*; modifiers: Carbon masks (optionKey | shiftKey ...).
    func register(keyCode: Int, modifiers: Int, _ action: @escaping () -> Void) {
        let id = UInt32(handlers.count + 1)
        handlers[id] = action
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers),
                                         EventHotKeyID(signature: OSType(0x475A4D43), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr { Log.info("hotkey \(keyCode) registration failed: \(status)") }
        refs.append(ref)
    }
}

/// Detects a tap of the right Option key on its own (pressed and released
/// within `maxDuration`, no other key, modifier or click in between).
///
/// Uses a listen-only CGEventTap (needs Accessibility, which GazeMac has),
/// which sees modifier-only presses in every app; NSEvent global monitors
/// proved unreliable for that. Falls back to NSEvent monitors if the tap
/// can't be created. Secure Input (password fields) hides all keys from
/// every app; transitions are logged so that case is recognizable.
final class RightOptionTap {
    var maxDuration: TimeInterval = 0.5
    var onTap: ((TimeInterval) -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var monitors: [Any] = []
    private var downAt: TimeInterval?
    private var clean = false
    private var secureTimer: Timer?
    private var lastSecure = false

    private static let rightOptionKeyCode: Int64 = 61
    private static let rightOptionDeviceMask: UInt64 = 0x40     // NX_DEVICERALTKEYMASK

    init() {
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<RightOptionTap>.fromOpaque(info).takeUnretainedValue()
            me.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }, userInfo: me)
        if let tap {
            source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            Log.info("right ⌥: event tap active")
        } else {
            Log.info("right ⌥: event tap unavailable, using NSEvent monitors")
            installMonitors()
        }
        secureTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkSecureInput() }
    }

    deinit {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        monitors.forEach(NSEvent.removeMonitor)
        secureTimer?.invalidate()
    }

    private func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            Log.info("right ⌥: event tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            handleFlags(keyCode: code, rightDown: flags.rawValue & Self.rightOptionDeviceMask != 0,
                        othersDown: !flags.intersection([.maskShift, .maskControl, .maskCommand, .maskSecondaryFn]).isEmpty)
        default:
            if downAt != nil { clean = false }
        }
    }

    private func handleFlags(keyCode: Int64, rightDown: Bool, othersDown: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard keyCode == Self.rightOptionKeyCode else {
            if downAt != nil { clean = false }          // another modifier joined: a chord
            return
        }
        if rightDown {
            downAt = now
            clean = !othersDown
        } else if let d = downAt {
            downAt = nil
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            let held = now - d
            if clean && held <= maxDuration {
                Log.info(String(format: "right ⌥ tap (%.0f ms) in %@", held * 1000, app))
                DispatchQueue.main.async { self.onTap?(now) }
            } else {
                Log.info(String(format: "right ⌥ ignored in %@: %@", app, clean ? String(format: "held %.0f ms", held * 1000) : "used with another key"))
            }
        }
    }

    private func installMonitors() {
        let flags: (NSEvent) -> Void = { [weak self] e in
            self?.handleFlags(keyCode: Int64(e.keyCode), rightDown: e.modifierFlags.rawValue & 0x40 != 0,
                              othersDown: !e.modifierFlags.intersection([.shift, .control, .command, .function]).isEmpty)
        }
        let other: (NSEvent) -> Void = { [weak self] _ in if self?.downAt != nil { self?.clean = false } }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel], handler: other) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { other($0); return $0 }) { monitors.append(m) }
    }

    private func checkSecureInput() {
        let secure = IsSecureEventInputEnabled()
        guard secure != lastSecure else { return }
        lastSecure = secure
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        Log.info(secure ? "Secure Input ON (frontmost \(app)): keyboard shortcuts are hidden from GazeMac" : "Secure Input off")
    }
}
