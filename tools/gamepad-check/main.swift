import Darwin
import Foundation
import GameController
import IOKit
import IOKit.hid

func hexResult(_ value: IOReturn) -> String { String(format: "0x%08X", UInt32(bitPattern: value)) }

func controllerName(_ name: String) -> Bool {
    let name = name.lowercased()
    return ["gamepad", "game pad", "game controller", "wireless controller", "joystick", "xbox",
            "dualsense", "dualshock", "switch pro", "pro controller", "8bitdo", "gamesir", "xinput", "directinput"]
        .contains { name.contains($0) }
}

func registryID(_ entry: io_registry_entry_t) -> UInt64 {
    var id: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(entry, &id)
    return id
}

func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

func usbAncestor(_ entry: io_registry_entry_t) -> UInt64? {
    guard entry != 0 else { return nil }
    var node = entry
    IOObjectRetain(node)
    while true {
        if IOObjectConformsTo(node, "IOUSBHostDevice") != 0 {
            let id = registryID(node)
            IOObjectRelease(node)
            return id
        }
        var parent: io_registry_entry_t = 0
        let result = IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent)
        IOObjectRelease(node)
        guard result == KERN_SUCCESS else { return nil }
        node = parent
    }
}

struct USBDevice {
    let name: String
    let maker: String
    let vendor: Int?
    let product: Int?
    var xboxInterface = false
}

struct HIDDevice {
    let device: IOHIDDevice
    let parentUSB: UInt64?
    let name: String
    let maker: String
    let transport: String
    let vendor: Int?
    let product: Int?
    let controller: Bool
    let openResult: IOReturn?
    let buttonUsages: Set<UInt32>
    var values: [IOHIDElementCookie: HIDValue] = [:]
    var changed = false
}

struct HIDValue {
    let page: UInt32
    let usage: UInt32
    let value: Int
    let minimum: Int
    let maximum: Int
}

struct DeviceRow {
    let id: Int
    let name: String
    let maker: String
    let transport: String
    let vendor: Int?
    let product: Int?
    let usb: USBDevice?
    let hid: [HIDDevice]
    var gc: GCController?

    var controller: Bool {
        gc != nil || hid.contains(where: \.controller) || usb?.xboxInterface == true
            || controllerName(name) || family != nil
    }

    private var family: String? {
        let category = gc?.productCategory.lowercased() ?? ""
        let key = name.lowercased() + " " + category
        if usb?.xboxInterface == true { return "likely Xbox 360/XInput-style USB mode (interface FF/5D/01)" }
        if category.contains("xbox") || vendor == 0x045e && key.contains("xbox") {
            return "Xbox-compatible profile. Windows XInput remains unverified."
        }
        if (vendor == 0x054c && [0x05c4, 0x09cc, 0x0ba0].contains(product ?? -1))
            || category.contains("dualshock") {
            return "likely DualShock 4 mode (Apple profile or VID/PID)"
        }
        if (vendor == 0x054c && [0x0ce6, 0x0df2].contains(product ?? -1))
            || category.contains("dualsense") {
            return "likely DualSense mode (Apple profile or VID/PID)"
        }
        if (vendor == 0x057e && product == 0x2009) || category.contains("switch pro") {
            return "likely Switch Pro mode (Apple profile or VID/PID)"
        }
        return nil
    }

    var mode: String {
        if let family { return family }
        if name.lowercased().contains("xinput") { return "likely XInput mode (device name)" }
        if name.lowercased().contains("directinput") || name.lowercased().contains("d-input") {
            return "likely DirectInput mode (device name)"
        }
        if hid.contains(where: \.controller) {
            return "generic HID joystick/gamepad. DirectInput is plausible if Wine exposes it."
        }
        return "mode unknown"
    }

    var verdict: String {
        if gc != nil { return "PASS · GameController recognizes pad" }
        if hid.contains(where: \.controller) {
            return hid.contains { $0.controller && $0.openResult == kIOReturnSuccess }
                ? "PARTIAL · generic HID controller" : "PARTIAL · generic HID, input open failed"
        }
        if controller { return "FAIL · no controller interface exposed to this tool" }
        return hid.isEmpty ? "USB only" : "HID · other device"
    }

    var wine: String {
        if gc != nil || hid.contains(where: \.changed) {
            return "RDR2: plausible if the wrapper maps it to XInput. In-game compatibility unverified."
        }
        if hid.contains(where: \.controller) {
            return "RDR2: uncertain until input and wrapper mapping are tested. In-game compatibility unverified."
        }
        return "RDR2: unlikely in this mode. No macOS controller input path seen. In-game compatibility unverified."
    }

    var ids: String {
        [vendor, product].map { $0.map { String(format: "%04X", $0) } ?? "????" }.joined(separator: ":")
    }
}

let hidRunLoopMode = CFRunLoopMode.defaultMode.rawValue

final class Dashboard {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    let bluetooth = BluetoothScan()
    var onRefresh: (() -> Void)?
    var onGameInput: ((GCController) -> Void)?
    private var terminalMode = true
    private var usb: [UInt64: USBDevice] = [:]
    private var hid: [UInt64: HIDDevice] = [:]
    private var controllers: [ObjectIdentifier: GCController] = [:]
    private var gcInput: Set<ObjectIdentifier> = []
    private var usbPort: IONotificationPortRef?
    private var usbIterators: [io_iterator_t] = []
    private var usbStatus = ""
    private var gcNotifications: [NSObjectProtocol] = []
    private var ids: [String: Int] = [:]
    private var nextID = 1
    private var focus: Int?
    private var watch = true
    private var view = "watch"
    private var page = 1
    private(set) var recent: [String] = []
    private var message = "Plug in or pair a controller, then press a button."
    private var renderPending = false
    private var ready = false
    private var originalTerm = termios()
    private var terminalChanged = false
    private var stdinSource: DispatchSourceRead?
    private var signals: [DispatchSourceSignal] = []
    private var previousScreen: [String] = []
    private var previousSize: (Int, Int)?
    private var command = ""
    private var escapeState = 0
    private let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1

    func start(terminal: Bool = true) {
        terminalMode = terminal
        if terminal && interactive && tcgetattr(STDIN_FILENO, &originalTerm) == 0 {
            var term = originalTerm
            term.c_lflag &= ~tcflag_t(ICANON | ECHO)
            terminalChanged = tcsetattr(STDIN_FILENO, TCSANOW, &term) == 0
            print("\u{1b}[?1049h", terminator: "")
        }
        for sig in terminal ? [SIGINT, SIGTERM, SIGHUP, SIGWINCH] : [] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                if sig == SIGWINCH { self?.refresh() } else { self?.quit() }
            }
            source.resume()
            signals.append(source)
        }
        bluetooth.onChange = { [weak self] in self?.refresh() }
        bluetooth.onConnection = { [weak self] in self?.event($0) }
        startUSB()
        startHID()
        startGameController()
        ready = true
        selectLatest()
        if terminal {
            startInput()
            render()
        } else {
            onRefresh?()
        }
        bluetooth.start()
    }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    private func startUSB() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            usbStatus = "USB notifications unavailable. Use scan to refresh."
            reloadUSB()
            return
        }
        usbPort = port
        for service in ["IOUSBHostDevice", "IOUSBHostInterface"] {
            for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
                var iterator: io_iterator_t = 0
                let result = IOServiceAddMatchingNotification(port, notification, IOServiceMatching(service),
                    { context, iterator in
                        guard let context else { return }
                        let dashboard = Unmanaged<Dashboard>.fromOpaque(context).takeUnretainedValue()
                        dashboard.drain(iterator)
                        dashboard.reloadUSB()
                    }, context, &iterator)
                if result == KERN_SUCCESS {
                    usbIterators.append(iterator)
                    drain(iterator)
                } else {
                    usbStatus = "Some USB notifications failed (\(hexResult(result))). Use scan to refresh."
                }
            }
        }
        IONotificationPortSetDispatchQueue(port, .main)
        reloadUSB()
    }

    private func drain(_ iterator: io_iterator_t) {
        while case let entry = IOIteratorNext(iterator), entry != 0 { IOObjectRelease(entry) }
    }

    private func enumerate(_ service: String, _ visit: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(service), &iterator)
                == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            visit(entry)
            IOObjectRelease(entry)
        }
    }

    func reloadUSB() {
        var fresh: [UInt64: USBDevice] = [:]
        enumerate("IOUSBHostDevice") { entry in
            fresh[registryID(entry)] = USBDevice(
                name: registryProperty(entry, "USB Product Name") as? String ?? "Unknown USB device",
                maker: registryProperty(entry, "USB Vendor Name") as? String ?? "Unknown manufacturer",
                vendor: registryProperty(entry, "idVendor") as? Int,
                product: registryProperty(entry, "idProduct") as? Int)
        }
        enumerate("IOUSBHostInterface") { entry in
            if registryProperty(entry, "bInterfaceClass") as? Int == 0xff,
               registryProperty(entry, "bInterfaceSubClass") as? Int == 0x5d,
               registryProperty(entry, "bInterfaceProtocol") as? Int == 1,
               let parent = usbAncestor(entry) {
                fresh[parent]?.xboxInterface = true
            }
        }
        let old = usb
        usb = fresh
        if ready {
            for (key, device) in fresh where old[key] == nil {
                event("USB connected: \(device.name)", target: id("usb-\(key)"),
                      candidate: device.xboxInterface || controllerName(device.name))
            }
            for (key, device) in old where fresh[key] == nil { event("USB disconnected: \(device.name)") }
            for (key, device) in fresh where device.xboxInterface && old[key]?.xboxInterface == false {
                event("Xbox 360-style USB interface: \(device.name)", target: id("usb-\(key)"), candidate: true)
            }
        }
        refresh()
    }

    private func startHID() {
        IOHIDManagerSetDeviceMatching(manager, nil)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<Dashboard>.fromOpaque(context).takeUnretainedValue().addHID(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<Dashboard>.fromOpaque(context).takeUnretainedValue().removeHID(device)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), hidRunLoopMode)
        if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            for device in devices { addHID(device) }
        }
    }

    private func hidID(_ device: IOHIDDevice) -> UInt64 {
        let service = IOHIDDeviceGetService(device)
        let registry = service == 0 ? 0 : registryID(service)
        return registry == 0 ? UInt64(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())) : registry
    }

    private func addHID(_ device: IOHIDDevice) {
        let key = hidID(device)
        guard hid[key] == nil else { return }
        func property(_ name: String) -> AnyObject? { IOHIDDeviceGetProperty(device, name as CFString) }
        let name = property(kIOHIDProductKey) as? String ?? "Unnamed HID interface"
        let game = [4, 5, 8].contains { IOHIDDeviceConformsTo(device, 1, UInt32($0)) }
        let result = game ? IOHIDDeviceOpen(device, 0) : nil
        let elements = game ? (IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] ?? []) : []
        let buttons = elements.filter { isGameElement($0) && IOHIDElementGetUsagePage($0) == 9 }
            .map { IOHIDElementGetUsage($0) }
        let row = HIDDevice(device: device, parentUSB: usbAncestor(IOHIDDeviceGetService(device)),
                            name: name, maker: property(kIOHIDManufacturerKey) as? String ?? "Unknown manufacturer",
                            transport: property(kIOHIDTransportKey) as? String ?? "HID",
                            vendor: property(kIOHIDVendorIDKey) as? Int,
                            product: property(kIOHIDProductIDKey) as? Int, controller: game, openResult: result,
                            buttonUsages: Set(buttons))
        hid[key] = row
        if result == kIOReturnSuccess {
            IOHIDDeviceRegisterInputValueCallback(device, { context, result, _, value in
                guard let context, result == kIOReturnSuccess else { return }
                Unmanaged<Dashboard>.fromOpaque(context).takeUnretainedValue().updateHID(value)
            }, context)
        }
        if ready {
            let rowID = row.parentUSB.map { id("usb-\($0)") } ?? id("hid-\(key)")
            event("\(game ? "HID controller" : "HID interface") connected: \(name)",
                  target: rowID, candidate: game)
        }
    }

    private func removeHID(_ device: IOHIDDevice) {
        let key = hid.first { $0.value.device === device }?.key ?? hidID(device)
        guard let row = hid.removeValue(forKey: key) else { return }
        if row.openResult == kIOReturnSuccess { IOHIDDeviceClose(row.device, 0) }
        event("HID disconnected: \(row.name)")
    }

    private func isGameElement(_ element: IOHIDElement) -> Bool {
        let type = IOHIDElementGetType(element).rawValue
        guard (1...4).contains(type) else { return false }
        let page = IOHIDElementGetUsagePage(element)
        return page == 9 || page == 1 || page == 2
    }

    private func updateHID(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard isGameElement(element) else { return }
        let key = hidID(IOHIDElementGetDevice(element))
        guard hid[key] != nil else { return }
        let cookie = IOHIDElementGetCookie(element)
        let reading = IOHIDValueGetIntegerValue(value)
        if hid[key]?.values[cookie]?.value == reading { return }
        hid[key]?.values[cookie] = HIDValue(page: IOHIDElementGetUsagePage(element),
            usage: IOHIDElementGetUsage(element), value: reading,
            minimum: IOHIDElementGetLogicalMin(element), maximum: IOHIDElementGetLogicalMax(element))
        hid[key]?.changed = true
        if !terminalMode || view == "test" || view == "watch" { refresh() }
    }

    private func startGameController() {
        GCController.shouldMonitorBackgroundEvents = true
        let center = NotificationCenter.default
        gcNotifications = [
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
                if let controller = note.object as? GCController { self?.addGC(controller) }
            },
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
                guard let self, let controller = note.object as? GCController else { return }
                let key = ObjectIdentifier(controller)
                self.controllers.removeValue(forKey: key)
                self.gcInput.remove(key)
                self.event("GameController disconnected: \(controller.vendorName ?? controller.productCategory)")
            }
        ]
        for controller in GCController.controllers() { addGC(controller) }
    }

    private func addGC(_ controller: GCController) {
        let key = ObjectIdentifier(controller)
        guard controllers[key] == nil else { return }
        controllers[key] = controller
        controller.handlerQueue = .main
        controller.physicalInputProfile.buttons[GCInputButtonHome]?.preferredSystemGestureState = .disabled
        controller.physicalInputProfile.valueDidChangeHandler = { [weak self] _, _ in
            guard let self, let active = self.controllers[key] else { return }
            self.gcInput.insert(key)
            self.onGameInput?(active)
            if !self.terminalMode || self.view == "test" || self.view == "watch" { self.refresh() }
        }
        if ready {
            let target = rows().first { $0.gc === controller }?.id
            event("GameController connected: \(controller.vendorName ?? controller.productCategory)",
                  target: target, candidate: true)
        }
    }

    private func id(_ key: String) -> Int {
        if let existing = ids[key] { return existing }
        let id = nextID
        nextID += 1
        ids[key] = id
        return id
    }

    func rows() -> [DeviceRow] {
        var rows: [DeviceRow] = []
        for (key, device) in usb.sorted(by: { $0.key < $1.key }) {
            let interfaces = hid.filter { $0.value.parentUSB == key }.sorted { $0.key < $1.key }.map(\.value)
            rows.append(DeviceRow(id: id("usb-\(key)"), name: device.name, maker: device.maker, transport: "USB",
                                  vendor: device.vendor, product: device.product, usb: device, hid: interfaces))
        }
        for (key, device) in hid.sorted(by: { $0.key < $1.key }) where usb[device.parentUSB ?? 0] == nil {
            rows.append(DeviceRow(id: id("hid-\(key)"), name: device.name, maker: device.maker,
                                  transport: device.transport, vendor: device.vendor, product: device.product,
                                  usb: nil, hid: [device]))
        }
        for (key, device) in controllers.sorted(by: { String(describing: $0.key) < String(describing: $1.key) }) {
            let name = device.vendorName ?? device.productCategory
            let matches = rows.indices.filter { rows[$0].name.caseInsensitiveCompare(name) == .orderedSame }
            if let match = matches.first, matches.count == 1,
               controllers.values.filter({ $0.vendorName?.caseInsensitiveCompare(name) == .orderedSame }).count == 1 {
                rows[match].gc = device
            } else {
                rows.append(DeviceRow(id: id("gc-\(key)"), name: name, maker: "Unknown manufacturer",
                                      transport: "Transport unknown", vendor: nil, product: nil,
                                      usb: nil, hid: [], gc: device))
            }
        }
        return rows.sorted { $0.id < $1.id }
    }

    private func selectLatest() { focus = rows().filter(\.controller).last?.id }

    private func event(_ description: String, target: Int? = nil, candidate: Bool = false) {
        recent.insert(description, at: 0)
        if recent.count > 8 { recent.removeLast() }
        if watch && candidate, let target { focus = target; view = "watch" }
        refresh()
    }

    private func startInput() {
        let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = read(STDIN_FILENO, &bytes, bytes.count)
            if count == 0 { self.quit() }
            if count > 0 { for byte in bytes.prefix(count) { self.consume(byte) } }
        }
        stdinSource = source
        source.resume()
    }

    private func consume(_ byte: UInt8) {
        if escapeState > 0 {
            if escapeState == 1 { escapeState = byte == 91 || byte == 79 ? 2 : 0 }
            else if (64...126).contains(byte) { escapeState = 0 }
            return
        }
        switch byte {
        case 0x1b: escapeState = 1
        case 10, 13:
            let line = command
            command = ""
            runCommand(line)
        case 4: if command.isEmpty { quit() }
        case 8, 127: if !command.isEmpty { command.removeLast() }
        case 21: command = ""
        case 32...126: if command.count < 100 { command.append(Character(UnicodeScalar(byte))) }
        default: break
        }
        refresh()
    }

    private func runCommand(_ line: String) {
        let words = line.lowercased().split(separator: " ")
        guard let verb = words.first else { return }
        let arg = words.dropFirst().first
        switch verb {
        case "quit", "exit": quit()
        case "scan":
            reloadUSB()
            bluetooth.scan()
            view = "scan"; page = 1; watch = false
            message = "Put the controller in its documented pairing mode. Type pair to open Bluetooth settings."
        case "list":
            view = "list"; page = max(1, arg.flatMap { Int($0) } ?? 1); watch = false
            message = "All connected USB/HID devices. Type test <id> to inspect one."
        case "test":
            let devices = rows()
            let target = arg.flatMap { Int($0) } ?? focus ?? devices.filter(\.controller).last?.id
            guard let target, devices.contains(where: { $0.id == target }) else {
                message = "Choose a connected device with test <id>. Type list for IDs."
                return
            }
            focus = target; watch = false; view = "test"
            message = "Press and release every control. Values update as input arrives."
        case "watch":
            if let arg, let requested = Int(arg), rows().contains(where: { $0.id == requested }) { focus = requested }
            else { selectLatest() }
            watch = true; view = "watch"
            message = "Watching connections. New controllers take focus automatically."
        case "help":
            watch = false; view = "help"
            message = "Type watch to return to automatic controller testing."
        case "pair", "privacy", "bluetooth-privacy":
            let pane = verb == "pair" ? "com.apple.BluetoothSettings"
                : "com.apple.preference.security?" + (verb == "privacy" ? "Privacy_ListenEvent" : "Privacy_Bluetooth")
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["x-apple.systempreferences:" + pane]
            do { try open.run() } catch { message = "Open System Settings manually: \(error.localizedDescription)" }
        case "next", "prev":
            if view == "scan" || view == "list" { page = max(1, page + (verb == "next" ? 1 : -1)) }
        default: message = "Unknown command. Type help."
        }
    }

    private func refresh() {
        guard ready, !renderPending else { return }
        renderPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            guard let self else { return }
            self.renderPending = false
            if self.terminalMode { self.render() } else { self.onRefresh?() }
        }
    }

    private func display(_ row: DeviceRow) -> String {
        "#\(row.id)  \(row.name) · \(row.maker) · \(row.transport) \(row.ids) · connected · \(row.verdict)"
    }

    private func gcReadings(_ controller: GCController) -> [String] {
        let profile = controller.physicalInputProfile
        var seen: Set<ObjectIdentifier> = []
        let pads = profile.dpads.sorted { $0.key < $1.key }.compactMap { name, pad -> String? in
            guard seen.insert(ObjectIdentifier(pad)).inserted else { return nil }
            for element in [pad.xAxis, pad.yAxis] as [GCControllerElement] + [pad.up, pad.down, pad.left, pad.right] {
                seen.insert(ObjectIdentifier(element))
            }
            let directions = [("↑", pad.up), ("↓", pad.down), ("←", pad.left), ("→", pad.right)]
                .filter { $0.1.isPressed }.map(\.0).joined()
            return "\(name) x \(number(pad.xAxis.value)) y \(number(pad.yAxis.value)) \(directions)"
        }
        let buttons = profile.buttons.sorted { $0.key < $1.key }.compactMap { name, button -> String? in
            guard seen.insert(ObjectIdentifier(button)).inserted else { return nil }
            return "\(button.isPressed ? "●" : "○") \(name)=\(number(button.value))"
        }
        let axes = profile.axes.sorted { $0.key < $1.key }.compactMap { name, axis -> String? in
            guard seen.insert(ObjectIdentifier(axis)).inserted else { return nil }
            return "\(name)=\(number(axis.value))"
        }
        return pads + [buttons.joined(separator: "  "), axes.joined(separator: "  ")].filter { !$0.isEmpty }
    }

    private func number(_ value: Float) -> String { String(format: "%.2f", value) }

    private func hidReadings(_ row: HIDDevice) -> [String] {
        let values = row.values.sorted { ($0.value.page, $0.value.usage, $0.key) < ($1.value.page, $1.value.usage, $1.key) }
            .map(\.value)
        let buttons = values.filter { $0.page == 9 }.map { "B\($0.usage)=\($0.value)" }
        let axes = values.filter { $0.page != 9 }.map { value -> String in
            if value.page == 1 && value.usage == 0x39 {
                let names = ["↑", "↗", "→", "↘", "↓", "↙", "←", "↖"]
                let slot = value.value - value.minimum
                let range = value.maximum - value.minimum + 1
                let directions = range == 9 ? 8 : range
                let valid = [4, 8].contains(directions) && slot >= 0 && slot < directions
                let heading = valid ? names[slot * (8 / directions)] : "—"
                return "Hat \(heading) (\(value.value))"
            }
            let names: [UInt32: String] = [0x30: "X", 0x31: "Y", 0x32: "Z", 0x33: "Rx",
                0x34: "Ry", 0x35: "Rz", 0x36: "Slider", 0x37: "Dial",
                0x90: "D-pad ↑", 0x91: "D-pad ↓", 0x92: "D-pad →", 0x93: "D-pad ←"]
            let simulation: [UInt32: String] = [0xc4: "Accelerator", 0xc5: "Brake"]
            let name = (value.page == 1 ? names : simulation)[value.usage] ?? "HID \(value.page)/\(value.usage)"
            return "\(name)=\(value.value)[\(value.minimum)…\(value.maximum)]"
        }
        return [buttons.joined(separator: "  "), axes.joined(separator: "  ")].filter { !$0.isEmpty }
    }

    private func detail(_ row: DeviceRow) -> [String] {
        var lines = [display(row), "Mode: \(row.mode)", row.wine]
        if let controller = row.gc {
            let combined = row.usb != nil || !row.hid.isEmpty ? " · joined to hardware by unique matching name" : ""
            lines += ["Apple profile: \(controller.productCategory)" + combined,
                      gcInput.contains(ObjectIdentifier(controller)) ? "GameController input received" : "Waiting for GameController input"]
            lines += gcReadings(controller)
        }
        let fallback = row.hid.filter(\.controller)
        let gameControllerActive = row.gc.map { gcInput.contains(ObjectIdentifier($0)) } ?? false
        if !gameControllerActive {
            for device in fallback {
                if let status = device.openResult, status != kIOReturnSuccess {
                    lines.append("HID input open failed (\(hexResult(status))). Check Input Monitoring or another app holding the device.")
                } else {
                    lines.append(device.changed ? "HID input received · raw axes may include triggers"
                                                : "Waiting for HID input · raw axes may include triggers")
                    lines += hidReadings(device)
                }
            }
        }
        if row.gc == nil && fallback.isEmpty {
            lines.append("No controller input interface. Try a data cable or a mode listed in the manual.")
        }
        return lines
    }

    private func wrap(_ line: String, width: Int) -> [String] {
        let safe = String(line.map { $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } ? " " : $0 })
        guard safe.count > width else { return [safe] }
        var result: [String] = []
        var rest = safe[...]
        while rest.count > width {
            let end = rest.index(rest.startIndex, offsetBy: width)
            let split = rest[..<end].lastIndex(of: " ") ?? end
            let boundary = split == rest.startIndex ? end : split
            result.append(String(rest[..<boundary]))
            rest = rest[boundary...].drop(while: { $0 == " " })
        }
        if !rest.isEmpty { result.append(String(rest)) }
        return result
    }

    private func render() {
        let devices = rows()
        let pads = devices.filter(\.controller)
        let selected = devices.first { $0.id == focus } ?? (view == "watch" ? pads.last : nil)
        var size = winsize()
        _ = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size)
        let height = size.ws_row == 0 ? 36 : Int(size.ws_row)
        let width = size.ws_col == 0 ? 115 : max(22, Int(size.ws_col) - 2)
        var lines = ["Gamepad Check    scan · list · test · watch · help",
                     "\(usb.count) USB devices · \(hid.count) HID interfaces · \(controllers.count) GameController · \(pads.count) controller candidates"]
        if let newest = recent.first { lines.append("► " + newest) }
        if !usbStatus.isEmpty { lines.append(usbStatus) }
        lines.append("")
        switch view {
        case "help":
            lines += ["scan             Discover nearby BLE and discoverable Classic devices for a short window.",
                      "list [page]      List all connected USB/HID devices, including non-controllers.",
                      "test [id]        Follow one connected device. Use list for IDs.",
                      "watch [id]       Follow hot-plug events and auto-select new controllers.",
                      "next / prev      Browse pages in list or scan.",
                      "pair             Open Bluetooth settings to pair or reconnect.",
                      "privacy          Open Input Monitoring settings (relaunch after allowing).",
                      "bluetooth-privacy  Open Bluetooth permission settings.",
                      "quit             Exit. Control-C also works.",
                      "",
                      "PASS: Apple controller profile. PARTIAL: generic HID. FAIL: candidate without a controller interface.",
                      "Bluetooth advertisements alone say nothing about compatibility. BLE IDs are per-Mac CoreBluetooth UUIDs.",
                      "Check XInput in the same Wine wrapper, then verify controls in RDR2.",
                      "Use only the pairing and mode combinations in the controller's manual."]
        case "list":
            lines += pageLines(devices.map(display), width: width, capacity: max(1, height - lines.flatMap { wrap($0, width: width) }.count - 5))
        case "scan":
            lines += [bluetooth.bleStatus, bluetooth.classicStatus,
                      "Use pair for macOS pairing and for Classic devices absent here."]
            let candidates = bluetooth.rows.map {
                "\($0.likely ? "Likely controller · " : "")\($0.name) · \($0.id) · \($0.status)"
            }
            lines += pageLines(candidates, width: width, capacity: max(1, height - lines.flatMap { wrap($0, width: width) }.count - 5))
        default:
            if let selected { lines += detail(selected) }
            else { lines += ["No controller candidate connected.", "Use list to check USB enumeration or scan for nearby Bluetooth devices."] }
            let other = pads.filter { $0.id != selected?.id }
            if !other.isEmpty { lines += ["", "Other controllers: " + other.map { "#\($0.id) \($0.name)" }.joined(separator: " · ")] }
            lines += ["", bluetooth.bleStatus]
        }
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeDenied {
            lines.append("Input Monitoring denied. Type privacy if a controller's HID input is missing.")
        }
        let body = lines.flatMap { wrap($0, width: width) }.prefix(max(1, height - 3))
        let hint = wrap(message, width: width).first ?? ""
        let prompt = "> " + String(command.suffix(max(1, width - 3)))
        let screen = Array(body) + ["", hint, prompt]
        if interactive {
            drawChangedLines(screen, width: width, height: height)
        } else {
            print(screen.joined(separator: "\n"))
            fflush(stdout)
        }
    }

    private func drawChangedLines(_ screen: [String], width: Int, height: Int) {
        let resized = previousSize.map { $0 != (width, height) } ?? true
        guard resized || screen != previousScreen else { return }
        var update = "\u{1b}[?2026h"
        if resized { update += "\u{1b}[2J" }
        let count = min(height, max(screen.count, previousScreen.count))
        for index in 0..<count {
            let line = index < screen.count ? screen[index] : ""
            if resized || index >= previousScreen.count || previousScreen[index] != line {
                update += "\u{1b}[\(index + 1);1H" + line + "\u{1b}[K"
            }
        }
        update += "\u{1b}[\(min(height, screen.count));\((screen.last?.count ?? 0) + 1)H\u{1b}[?2026l"
        print(update, terminator: "")
        fflush(stdout)
        previousScreen = screen
        previousSize = (width, height)
    }

    private func pageLines(_ items: [String], width: Int, capacity: Int) -> [String] {
        var pages: [[String]] = [[]]
        for item in items {
            let fragments = wrap(item, width: width)
            if !pages[pages.count - 1].isEmpty && pages[pages.count - 1].count + fragments.count > capacity {
                pages.append([])
            }
            pages[pages.count - 1] += fragments
        }
        page = min(page, pages.count)
        return ["Page \(page)/\(pages.count) · \(items.count) results · next / prev"] + pages[page - 1]
    }

    private func quit() -> Never {
        if terminalChanged { _ = tcsetattr(STDIN_FILENO, TCSANOW, &originalTerm) }
        if interactive { print("\u{1b}[?1049l", terminator: ""); fflush(stdout) }
        exit(0)
    }
}

if CommandLine.arguments.contains("--terminal") {
    let dashboard = Dashboard()
    dashboard.start()
    CFRunLoopRun()
} else {
    TesterApp.main()
}
