import AppKit
import Combine
import GameController
import IOKit.hid
import SwiftUI

struct PadSnapshot: Equatable {
    var left: StickPoint?
    var right: StickPoint?
    var levels: [String: Double] = [:]
    var expected: [String] = []
    var source = "Waiting for a controller"

    var available: Bool { left != nil || right != nil || !expected.isEmpty }
    func stick(_ side: StickSide) -> StickPoint? { side == .left ? left : right }

    init(_ row: DeviceRow?) {
        guard let row else { return }
        if let pad = row.gc?.extendedGamepad {
            source = "GameController · mapped controls"
            left = StickPoint(x: Double(pad.leftThumbstick.xAxis.value), y: Double(pad.leftThumbstick.yAxis.value))
            right = StickPoint(x: Double(pad.rightThumbstick.xAxis.value), y: Double(pad.rightThumbstick.yAxis.value))
            let buttons: [(String, GCControllerButtonInput?)] = [
                ("A", pad.buttonA), ("B", pad.buttonB), ("X", pad.buttonX), ("Y", pad.buttonY),
                ("Up", pad.dpad.up), ("Right", pad.dpad.right), ("Down", pad.dpad.down), ("Left", pad.dpad.left),
                ("L1", pad.leftShoulder), ("R1", pad.rightShoulder), ("L2", pad.leftTrigger), ("R2", pad.rightTrigger),
                ("L3", pad.leftThumbstickButton), ("R3", pad.rightThumbstickButton),
                ("Menu", pad.buttonMenu), ("Options", pad.buttonOptions)
            ]
            expected = buttons.map(\.0)
            for (name, input) in buttons {
                if let input { levels[name] = Double(input.value) }
            }
            for (name, button) in row.gc?.physicalInputProfile.buttons ?? [:] where ["Button Home", "Button Share"].contains(name) {
                let label = String(name.dropFirst(7))
                expected.append(label)
                levels[label] = Double(button.value)
            }
        } else if let hid = row.hid.first(where: { $0.controller && $0.changed })
                    ?? row.hid.first(where: { $0.controller }) {
            source = "Generic HID · axes inferred from the HID descriptor"
            let readings = hid.values.values
            let buttons = hid.buttonUsages.sorted().map { "B\($0)" }
            expected = buttons
            for button in readings where button.page == 9 {
                levels["B\(button.usage)"] = button.value > 0 ? 1 : 0
            }

            func axis(_ page: UInt32, _ usage: UInt32, bipolar: Bool = true) -> Double? {
                guard let input = readings.first(where: { $0.page == page && $0.usage == usage }),
                      input.maximum > input.minimum else { return nil }
                let unit = Double(input.value - input.minimum) / Double(input.maximum - input.minimum)
                return bipolar ? min(1, max(-1, 2 * unit - 1)) : min(1, max(0, unit))
            }
            if let x = axis(1, 0x30), let y = axis(1, 0x31) { left = StickPoint(x: x, y: -y) }
            if let x = axis(1, 0x33), let y = axis(1, 0x34) { right = StickPoint(x: x, y: -y) }
            else if let x = axis(1, 0x32), let y = axis(1, 0x35) { right = StickPoint(x: x, y: -y) }
            for (name, usage) in [("Brake", UInt32(0xc5)), ("Accelerator", UInt32(0xc4))] {
                if let value = axis(2, usage, bipolar: false) {
                    expected.append(name)
                    levels[name] = value
                }
            }
            let directions = ["Up", "Right", "Down", "Left"]
            if let hat = readings.first(where: { $0.page == 1 && $0.usage == 0x39 }) {
                let slot = hat.value - hat.minimum
                let range = hat.maximum - hat.minimum + 1
                let positions = range == 9 ? 8 : range
                let direction = slot >= 0 && slot < positions && [4, 8].contains(positions) ? slot * 8 / positions : -1
                for (index, label) in directions.enumerated() {
                    expected.append(label)
                    let step = index * 2
                    levels[label] = [step, (step + 1) % 8, (step + 7) % 8].contains(direction) ? 1 : 0
                }
            } else {
                for (name, usage) in [("Up", UInt32(0x90)), ("Down", 0x91), ("Right", 0x92), ("Left", 0x93)] {
                    if let reading = readings.first(where: { $0.page == 1 && $0.usage == usage }) {
                        expected.append(name)
                        levels[name] = reading.value > 0 ? 1 : 0
                    }
                }
            }
        } else if let profile = row.gc?.physicalInputProfile {
            source = "GameController · limited profile"
            expected = profile.buttons.keys.sorted()
            levels = profile.buttons.mapValues { Double($0.value) }
        }
    }
}

enum GuideStep: Equatable {
    case drift, sweep, train, validate
    var duration: Double {
        switch self { case .drift: return 4; case .sweep: return 9; case .train, .validate: return 12 }
    }
    var title: String {
        switch self {
        case .drift: return "Hands off"
        case .sweep: return "Full travel"
        case .train: return "Calibration pass"
        case .validate: return "Validation pass"
        }
    }
    var trace: Bool { self == .train || self == .validate }
}

struct StickResults {
    var drift: DriftResult?
    var sweep: SweepResult?
    var training: [TraceSample] = []
    var compensation: CompensationResult?
}

final class TesterModel: ObservableObject {
    private let monitor = Dashboard()
    @Published var devices: [DeviceRow] = []
    @Published var nearby: [BluetoothRow] = []
    @Published var bluetoothStatus = ""
    @Published var classicStatus = ""
    @Published var latest = ""
    @Published var showBluetooth = false
    @Published var showAll = false
    @Published var showRemapping = false
    @Published private(set) var mapping = ButtonMapping()
    private var mappingKey: String?
    @Published var input = PadSnapshot(nil)
    @Published var selection: Int? { didSet { if selection != oldValue { resetDevice(); readInput() } } }
    @Published var side = StickSide.left { didSet { if side != oldValue { cancel() } } }
    @Published var observed: Set<String> = []
    @Published var completed: Set<String> = []
    @Published var buttonsChecked = false
    @Published var results: [StickSide: StickResults] = [:]
    @Published var step: GuideStep?
    @Published var progress = 0.0
    @Published var countdown = 0
    @Published var target = StickPoint.zero
    @Published var runningSweep = SweepResult()
    @Published var notice = ""
    @Published var fitting = false
    private var startedAt = 0.0
    private var timer: Timer?
    private var neutral: [StickPoint] = []
    private var trace: [TraceSample] = []
    private var fitID = UUID()
    private var refreshInitialized = false

    var device: DeviceRow? { devices.first { $0.id == selection } }
    var current: StickResults { results[side] ?? StickResults() }
    var inputDenied: Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeDenied }

    init() {
        monitor.onRefresh = { [weak self] in self?.refresh() }
        monitor.onGameInput = { [weak self] controller in
            guard let self, let row = self.device, row.gc === controller else { return }
            self.trackButtons(PadSnapshot(row))
        }
        monitor.start(terminal: false)
    }

    private func refresh() {
        let previous = Set(devices.filter(\.controller).map(\.id))
        devices = monitor.rows()
        let nearbyRows = monitor.bluetooth.rows
        if nearby != nearbyRows { nearby = nearbyRows }
        let newestEvent = monitor.recent.first ?? ""
        if latest != newestEvent { latest = newestEvent }
        if bluetoothStatus != monitor.bluetooth.bleStatus { bluetoothStatus = monitor.bluetooth.bleStatus }
        if classicStatus != monitor.bluetooth.classicStatus { classicStatus = monitor.bluetooth.classicStatus }
        let pads = devices.filter(\.controller)
        if selection == nil || device == nil {
            selection = pads.last?.id
        } else if refreshInitialized, step == nil, !fitting, !showBluetooth, !showRemapping,
                  let new = pads.last(where: { !previous.contains($0.id) }) {
            selection = new.id
        }
        refreshInitialized = true
        readInput()
    }

    private func readInput() {
        let snapshot = PadSnapshot(device)
        if input != snapshot { input = snapshot }
        trackButtons(snapshot)
        let key = device.map { "button-mapping|" + [$0.name, $0.ids, $0.transport, snapshot.source].joined(separator: "|") }
        if key != mappingKey {
            mappingKey = key
            let saved = key.flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: String] } ?? [:]
            mapping = ButtonMapping(overrides: saved)
        }
    }

    func saveMapping(_ newMapping: ButtonMapping) {
        guard let mappingKey else { return }
        mapping = newMapping
        if newMapping.overrides.isEmpty { UserDefaults.standard.removeObject(forKey: mappingKey) }
        else { UserDefaults.standard.set(newMapping.overrides, forKey: mappingKey) }
    }

    func setMapping(_ input: String, to output: String) {
        var updated = mapping
        updated.set(input, to: output)
        saveMapping(updated)
    }

    private func trackButtons(_ snapshot: PadSnapshot) {
        for (name, value) in snapshot.levels {
            if value >= 0.5, !observed.contains(name) { observed.insert(name) }
            if value <= 0.2, observed.contains(name), !completed.contains(name) { completed.insert(name) }
        }
    }

    func resetButtons() {
        observed = []
        completed = []
        buttonsChecked = false
    }

    private func resetDevice() {
        cancel()
        resetButtons()
        results = [:]
        notice = ""
    }

    func scan() {
        showBluetooth = true
        monitor.reloadUSB()
        monitor.bluetooth.scan()
    }

    func pair() { openSettings("com.apple.BluetoothSettings") }
    func controllerSettings() { openSettings("com.apple.Game-Controller-Settings.extension") }
    func privacy() { openSettings("com.apple.preference.security?Privacy_ListenEvent") }
    func bluetoothPrivacy() { openSettings("com.apple.preference.security?Privacy_Bluetooth") }

    private func openSettings(_ path: String) {
        if let url = URL(string: "x-apple.systempreferences:" + path) { NSWorkspace.shared.open(url) }
    }

    func begin(_ next: GuideStep) {
        guard input.stick(side) != nil, step == nil, !fitting else { return }
        if next == .validate && current.training.isEmpty { return }
        step = next
        notice = ""
        neutral = []
        trace = []
        runningSweep = SweepResult()
        target = .zero
        progress = 0
        countdown = 2
        startedAt = ProcessInfo.processInfo.systemUptime + 2
        let work = Timer(timeInterval: 1 / 50, repeats: true) { [weak self] _ in self?.sample() }
        RunLoop.main.add(work, forMode: .common)
        timer = work
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        step = nil
        countdown = 0
        progress = 0
        fitID = UUID()
        fitting = false
    }

    private func sample() {
        guard let step else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let remaining = max(0, Int(ceil(-elapsed)))
        if remaining != countdown { countdown = remaining }
        guard elapsed >= 0 else { return }
        guard let raw = PadSnapshot(device).stick(side) else {
            cancel()
            notice = "The selected stick stopped reporting. Reconnect it and repeat the test."
            return
        }
        progress = min(1, elapsed / step.duration)
        switch step {
        case .drift: neutral.append(raw)
        case .sweep: runningSweep.record(raw)
        case .train, .validate:
            target = traceTarget(fraction: progress, validation: step == .validate)
            trace.append(TraceSample(raw: raw, target: target))
        }
        if progress >= 1 { finish(step) }
    }

    private func finish(_ completedStep: GuideStep) {
        timer?.invalidate()
        timer = nil
        step = nil
        var result = current
        switch completedStep {
        case .drift:
            result.drift = DriftResult(neutral)
            notice = result.drift == nil ? "Too few samples. Repeat the rest test." : "Rest test complete."
        case .sweep:
            result.sweep = runningSweep
            notice = "Sweep complete. Repeat if you missed part of the rim."
        case .train:
            if trace.count < 120 || !trace.contains(where: { $0.raw.radius > 0.2 }) {
                notice = "Calibration saw too little stick motion. Repeat the pass."
            } else {
                result.training = trace
                result.compensation = nil
                notice = "Calibration saved. Follow the separate validation pass."
            }
        case .validate:
            let side = self.side
            let training = result.training
            let validation = trace
            let token = UUID()
            fitID = token
            fitting = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let fit = CompensationResult(training: training, validation: validation)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.fitID == token else { return }
                    self.results[side]?.compensation = fit
                    self.fitting = false
                    self.notice = fit == nil ? "Too few samples. Repeat validation." : "Validation complete."
                }
            }
        }
        results[side] = result
    }
}

private let ink = Color(red: 0.105, green: 0.14, blue: 0.145)
private let paper = Color(red: 0.946, green: 0.954, blue: 0.932)
private let moss = Color(red: 0.22, green: 0.40, blue: 0.31)
private let pale = Color(red: 0.82, green: 0.91, blue: 0.73)
private let amber = Color(red: 0.65, green: 0.37, blue: 0.05)

struct TesterApp: App {
    @StateObject private var model = TesterModel()
    var body: some Scene {
        WindowGroup("Gamepad Check", id: "main") {
            TesterWindow(model: model)
                .frame(minWidth: 870, minHeight: 630)
                .preferredColorScheme(.light)
        }
        .defaultSize(width: 1060, height: 790)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

struct TesterWindow: View {
    @ObservedObject var model: TesterModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
                if model.showBluetooth { bluetooth }
                else if let device = model.device { devicePage(device) }
                else { empty }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(paper)
        }
        .foregroundStyle(ink)
        .sheet(isPresented: $model.showRemapping) { RemappingSheet(model: model) }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 21, weight: .medium)).foregroundStyle(pale)
                Text("Gamepad Check").font(.system(size: 19, weight: .semibold))
            }
            Toggle("Show all USB and HID", isOn: $model.showAll)
                .toggleStyle(.checkbox).font(.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    let devices = model.devices.filter { model.showAll || $0.controller }
                    if devices.isEmpty {
                        Text("No controller connected").font(.callout).foregroundStyle(.white.opacity(0.60))
                            .padding(.vertical, 10)
                    }
                    ForEach(devices, id: \.id) { row in
                        Button {
                            model.selection = row.id
                            model.showBluetooth = false
                        } label: {
                            let selected = row.id == model.selection && !model.showBluetooth
                            HStack(alignment: .top, spacing: 9) {
                                Image(systemName: row.controller ? "gamecontroller" : "cable.connector")
                                    .foregroundStyle(selected ? moss : pale).padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.name).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                                    Text(row.transport + (row.ids == "????:????" ? "" : "  " + row.ids))
                                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(selected ? ink.opacity(0.72) : .white.opacity(0.67))
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(selected ? ink : .white)
                            .background(selected ? pale : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button(action: model.scan) {
                Label("Scan nearby Bluetooth", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            Button("Open Bluetooth Settings", action: model.pair)
                .buttonStyle(.plain).foregroundStyle(pale).font(.callout)
            if !model.latest.isEmpty {
                Text(model.latest).font(.caption).foregroundStyle(.white.opacity(0.65)).lineLimit(3)
                    .accessibilityLabel("Latest device event. " + model.latest)
            }
        }
        .padding(16)
        .frame(width: 229)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(ink)
        .foregroundStyle(.white)
        .tint(pale)
    }

    var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.showBluetooth ? "Bluetooth discovery" : model.device?.name ?? "Controller diagnostics")
                    .font(.system(size: 27, weight: .semibold)).lineLimit(1)
                if !model.showBluetooth, let row = model.device {
                    Text("\(row.maker)  ·  \(row.transport)  ·  \(row.ids)")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(model.showBluetooth ? "Nearby advertisements and paired devices" : "Connect a controller to begin")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let device = model.device, !model.showBluetooth {
                if !model.input.expected.isEmpty {
                    Button {
                        model.showRemapping = true
                    } label: {
                        Label("Remap Buttons", systemImage: "arrow.left.arrow.right")
                    }
                }
                let verdict = device.verdict
                Badge(text: verdict.components(separatedBy: " · ")[0])
                    .help(verdict)
            }
        }.padding(.horizontal, 24).padding(.vertical, 15)
    }

    var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "gamecontroller").font(.system(size: 47, weight: .light)).foregroundStyle(moss)
            Text("Connect a controller").font(.title2.weight(.semibold))
            Text("Use a USB data cable or pair it in Bluetooth Settings.").foregroundStyle(.secondary)
            Button("Open Bluetooth Settings", action: model.pair)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var bluetooth: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.bluetoothStatus).font(.callout)
            Text(model.classicStatus).font(.callout).foregroundStyle(.secondary)
            if model.bluetoothStatus.contains("denied") { Button("Bluetooth Permissions", action: model.bluetoothPrivacy) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.nearby, id: \.id) { row in
                        HStack(spacing: 14) {
                            Image(systemName: row.likely ? "gamecontroller" : "dot.radiowaves.left.and.right")
                                .frame(width: 23).foregroundStyle(moss)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.name).font(.callout.weight(.semibold))
                                Text(row.id).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(row.likely ? "Likely controller  ·  " + row.status : row.status)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 9)
                        Divider()
                    }
                }
            }
        }.padding(24)
    }

    func devicePage(_ device: DeviceRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Panel {
                    Text(device.verdict).font(.headline)
                    Text(device.mode).font(.callout)
                    Text(device.wine).font(.callout).foregroundStyle(.secondary)
                    if !model.input.available {
                        Text("Move a stick or press a button. If nothing reports, try a data cable or a mode from the manual.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if model.inputDenied && device.gc == nil {
                        Button("Input Monitoring Settings", action: model.privacy)
                    }
                }
                if model.input.available {
                    HStack(alignment: .top, spacing: 14) {
                        stickPanel.frame(maxWidth: .infinity)
                        buttonPanel.frame(width: 248)
                    }
                }
            }.padding(22)
        }
    }

    var stickPanel: some View {
        Panel {
            HStack {
                Text("Stick diagnostics").font(.system(size: 17, weight: .semibold))
                Spacer()
                Picker("Stick", selection: $model.side) {
                    ForEach(StickSide.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
                .disabled(model.step != nil)
            }
            Text(model.input.source).font(.caption).foregroundStyle(.secondary)
            let step = model.step
            let map = model.input.stick(model.side)
            let sweep = step == .sweep ? model.runningSweep : model.current.sweep
            HStack(alignment: .center, spacing: 12) {
                StickPlot(point: step?.trace == true ? nil : map,
                          target: step?.trace == true ? model.target : nil, sweep: sweep)
                    .frame(width: 148, height: 148)
                VStack(alignment: .leading, spacing: 7) {
                    if let step {
                        Text(step.title).font(.headline)
                        Text(instruction(step)).font(.callout)
                        if model.countdown > 0 { Text("Starting in \(model.countdown)…").font(.callout.monospacedDigit()) }
                        else { ProgressView(value: model.progress).tint(moss) }
                        Button("Cancel", action: model.cancel)
                    } else {
                        if let map { Text(String(format: "X %+.2f   Y %+.2f", map.x, map.y)).font(.system(.callout, design: .monospaced)) }
                        else { Text("No axes reported for the \(model.side.rawValue.lowercased()) stick.").font(.callout) }
                        if let result = model.current.drift {
                            HStack(spacing: 4) { Badge(text: result.verdict); Text(String(format: "Rest p95 %.1f%% · peak %.1f%%", result.p95 * 100, result.peak * 100)).font(.caption) }
                        }
                        if let result = model.current.sweep {
                            HStack(spacing: 4) { Badge(text: result.verdict); Text("\(result.weakSectors)/16 below 80%, \(result.emptySectors) unseen").font(.caption) }
                        }
                        Text(model.notice).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("1  Rest test") { model.begin(.drift) }
                Button("2  Rim sweep") { model.begin(.sweep) }
            }
            .disabled(step != nil || map == nil || model.fitting)
            Text("Leave the stick untouched for 4 seconds. Then make two slow circles against the rim, one each way.")
                .font(.caption).foregroundStyle(.secondary)
            Divider().padding(.vertical, 4)
            Text("Compensation estimate").font(.system(size: 15, weight: .semibold))
            Text("Follow the green guide for two 12-second passes. Match its angle and distance using the physical stick travel. The measured dot is hidden during the passes.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("3  Calibrate") { model.begin(.train) }
                    .disabled(step != nil || map == nil || model.fitting)
                Button("4  Validate") { model.begin(.validate) }
                    .disabled(step != nil || model.current.training.isEmpty || map == nil || model.fitting)
                if model.fitting { ProgressView().scaleEffect(0.60).frame(width: 24, height: 18) }
            }
            if let result = model.current.compensation { compensation(result) }
        }
    }

    func compensation(_ result: CompensationResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                metric("Raw", result.raw)
                metric("Center + scale", result.calibrated)
                metric("Neighbors", result.learned)
                metric("+ history", result.temporal)
            }
            Text("Lowest validation error: \(result.best)  ·  \(result.trainingCount) fit / \(result.validationCount) held-out samples")
                .font(.caption.weight(.medium))
            Text(String(format: "Best neighbor model %+.0f%% vs raw. Errors are RMS distance on a normalized stick.", result.improvement * 100))
                .font(.caption)
            if let error = result.collapsedError {
                Text(String(format: "%d near-center readings while aiming past 35%% travel, across %d sectors. History model error there: %.1f%%.",
                            result.collapsed, result.sectors.count, error * 100))
                    .font(.caption).foregroundStyle(amber)
            }
            Text("\(result.ambiguousBins) reported-position groups matched widely separated targets. Hand tracking affects the estimate. A model cannot recover distinct positions from identical input histories.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
    }

    func metric(_ label: String, _ error: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(String(format: "%.1f%%", error * 100)).font(.system(size: 18, weight: .semibold, design: .monospaced))
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        .background(paper, in: RoundedRectangle(cornerRadius: 7))
    }

    var buttonPanel: some View {
        Panel {
            Text("Button check").font(.system(size: 17, weight: .semibold))
            Text("Press each physical control firmly, then release it. Test each D-pad direction and pull each trigger past halfway.")
                .font(.caption).foregroundStyle(.secondary)
            if model.input.source.hasPrefix("Generic HID") {
                Text("Checks listed HID controls. A missing physical button may be absent from the descriptor.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 6)], spacing: 6) {
                ForEach(model.input.expected, id: \.self) { name in
                    let value = model.input.levels[name]
                    let tested = model.completed.contains(name)
                    let pressed = (value ?? 0) >= 0.5
                    let pendingRelease = model.observed.contains(name) && !tested
                    let warned = model.buttonsChecked && !tested
                    let status = pressed ? "Pressed" : tested ? "Press and release seen" : pendingRelease ? "Release missing" : value == nil ? "No reading" : "Untested"
                    VStack(spacing: 2) {
                        Text(name).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(value.map { String(format: "%.2f", $0) } ?? "—").font(.system(.caption2, design: .monospaced))
                    }
                    .frame(maxWidth: .infinity, minHeight: 33)
                    .padding(.horizontal, 2)
                    .foregroundStyle(pressed ? .white : warned ? amber : ink)
                    .background(pressed ? moss : warned ? .orange.opacity(0.15) : tested ? pale : paper, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("\(name), \(status)")
                    .help(status)
                }
            }
            let passed = model.input.expected.filter { model.completed.contains($0) }.count
            let total = model.input.expected.count
            let stuck = model.input.expected.filter { model.observed.contains($0) && !model.completed.contains($0) }
            if model.buttonsChecked && total > 0 {
                Badge(text: passed == total ? "PASS" : "PARTIAL")
                if !stuck.isEmpty { Text("Release unseen: \(stuck.joined(separator: ", "))").font(.caption).foregroundStyle(amber) }
                Text("Amber controls need a repeat check. If a physical control still gives no event, try another documented mode.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("\(passed) of \(total) press and release pairs").font(.caption.monospacedDigit())
            HStack {
                Button("Mark checked") { model.buttonsChecked = true }.disabled(total == 0)
                Button("Reset", action: model.resetButtons)
            }
        }
    }

    func instruction(_ step: GuideStep) -> String {
        switch step {
        case .drift: return "Set the controller down and leave the stick centered."
        case .sweep: return "Keep the stick against the rim. Circle all the way around in both directions."
        case .train, .validate: return "Match the green dot with the physical stick. Half the distance means half the travel."
        }
    }
}

private struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(ink.opacity(0.08)))
    }
}

private struct Badge: View {
    let text: String
    var body: some View {
        let light = text == "PASS" ? pale : text == "FAIL" ? Color.red.opacity(0.12) : Color.orange.opacity(0.14)
        return Text(text).font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 7).padding(.vertical, 4).background(light, in: Capsule())
    }
}

private struct StickPlot: View {
    var point: StickPoint?
    var target: StickPoint?
    var sweep: SweepResult?

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 8
            func xy(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: center.x + x * radius, y: center.y - y * radius) }
            func dot(_ p: CGPoint, _ r: CGFloat) -> Path { Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)) }
            for scale in [0.25, 0.50, 0.75, 1.0] {
                context.stroke(dot(center, radius * scale), with: .color(ink.opacity(0.14)), lineWidth: 1)
            }
            var grid = Path()
            grid.move(to: xy(-1, 0)); grid.addLine(to: xy(1, 0))
            grid.move(to: xy(0, -1)); grid.addLine(to: xy(0, 1))
            context.stroke(grid, with: .color(ink.opacity(0.13)), lineWidth: 1)
            if let sweep, target == nil {
                for (index, value) in sweep.maxima.enumerated() {
                    let angle = Double(index) * 2 * .pi / Double(SweepResult.count)
                    let marker = xy(cos(angle), sin(angle))
                    if value == 0 { context.stroke(dot(marker, 3), with: .color(amber), lineWidth: 1) }
                    else { context.fill(dot(marker, 3.2), with: .color(value >= 0.8 ? moss : amber)) }
                }
            }
            if let point {
                let shown = point.radius > 1 ? StickPoint(x: point.x / point.radius, y: point.y / point.radius) : point
                context.fill(dot(xy(shown.x, shown.y), 5), with: .color(ink))
            }
            if let target {
                let position = xy(target.x, target.y)
                context.fill(dot(position, 10), with: .color(pale))
                context.fill(dot(position, 5), with: .color(moss))
            }
        }
        .background(paper, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityLabel(target == nil ? "Stick position plot" : "Target position plot")
    }
}
