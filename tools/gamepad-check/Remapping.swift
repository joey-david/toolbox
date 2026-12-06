import SwiftUI

struct ButtonMapping: Equatable {
    static let standard = ["A", "B", "X", "Y", "Up", "Right", "Down", "Left",
                           "L1", "R1", "L2", "R2", "L3", "R3", "Menu", "Options", "Home", "Share"]
    var overrides: [String: String] = [:]

    func output(for input: String) -> String { overrides[input] ?? input }

    mutating func set(_ input: String, to output: String) {
        overrides[input] = output == input ? nil : output
    }

    func apply(to levels: [String: Double]) -> [String: Double] {
        var mapped: [String: Double] = [:]
        for (input, value) in levels {
            let output = output(for: input)
            if !output.isEmpty { mapped[output] = max(mapped[output] ?? 0, value) }
        }
        return mapped
    }
}

enum ButtonPreset: String, CaseIterable {
    case defaultLayout = "Default"
    case swapAB = "Swap A and B"
    case swapFace = "Swap A/B and X/Y"
    case swapShoulders = "Swap left/right shoulders and triggers"

    var swaps: [(String, String)] {
        switch self {
        case .defaultLayout: return []
        case .swapAB: return [("A", "B")]
        case .swapFace: return [("A", "B"), ("X", "Y")]
        case .swapShoulders: return [("L1", "R1"), ("L2", "R2")]
        }
    }

    func available(for inputs: [String]) -> Bool {
        swaps.allSatisfy { inputs.contains($0.0) && inputs.contains($0.1) }
    }

    var mapping: ButtonMapping {
        var mapping = ButtonMapping()
        for (left, right) in swaps {
            mapping.set(left, to: right)
            mapping.set(right, to: left)
        }
        return mapping
    }
}

struct RemappingSheet: View {
    @ObservedObject var model: TesterModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Button Remapping").font(.title2.weight(.semibold))
                    Text(model.device?.name ?? "Controller disconnected")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("This profile previews remapping in Gamepad Check. Button diagnostics use the input macOS reports.")
                .font(.callout).foregroundStyle(.secondary)
            if model.input.expected.isEmpty {
                Text("Connect a controller that reports buttons to edit its profile.")
                Spacer()
            } else {
                HStack {
                    Menu("Presets") {
                        ForEach(ButtonPreset.allCases.filter { $0.available(for: model.input.expected) }, id: \.self) { preset in
                            Button(preset.rawValue) { model.saveMapping(preset.mapping) }
                        }
                    }
                    Button("Reset to Default") { model.saveMapping(ButtonMapping()) }
                        .disabled(model.mapping.overrides.isEmpty)
                    Spacer()
                    Text(model.mapping.overrides.isEmpty ? "Default mapping" : "\(model.mapping.overrides.count) changed")
                        .font(.caption).foregroundStyle(.secondary)
                }
                preview
                bindings
            }
            Divider()
            HStack {
                Text("For supported controllers, macOS can customize controls for apps. Check the result in RDR2.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Open Game Controllers Settings", action: model.controllerSettings)
            }
        }
        .padding(22)
        .frame(width: 620, height: 575)
    }

    private var preview: some View {
        let output = model.mapping.apply(to: model.input.levels)
        let active = output.filter { $0.value >= 0.05 }.sorted { $0.key < $1.key }
        return HStack {
            Label("Mapped output", systemImage: "gamecontroller").font(.callout.weight(.semibold))
            Spacer()
            if active.isEmpty { Text("Press a button to preview").foregroundStyle(.secondary) }
            else {
                Text(active.map { "\($0.key) \(String(format: "%.2f", $0.value))" }.joined(separator: "  ·  "))
                    .font(.system(.callout, design: .monospaced)).lineLimit(2)
            }
        }
        .accessibilityIdentifier("remapping-preview")
        .padding(10)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var bindings: some View {
        let inputs = model.input.expected
        let outputs = ButtonMapping.standard + inputs.filter { !ButtonMapping.standard.contains($0) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Reported input").frame(width: 123, alignment: .leading)
                Text("Mapped output")
                Spacer()
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(inputs, id: \.self) { source in
                        let current = model.mapping.output(for: source)
                        let choices = current.isEmpty || outputs.contains(current) ? outputs : outputs + [current]
                        HStack {
                            let value = model.input.levels[source] ?? 0
                            Image(systemName: value >= 0.5 ? "circle.inset.filled" : "circle")
                                .foregroundStyle(value >= 0.5 ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                            Text(source).frame(width: 96, alignment: .leading)
                            Picker("\(source) output", selection: Binding(
                                get: { model.mapping.output(for: source) },
                                set: { model.setMapping(source, to: $0) }
                            )) {
                                Text("Disabled").tag("")
                                ForEach(choices, id: \.self) { label in Text(label).tag(label) }
                            }
                            .labelsHidden()
                            .frame(width: 172, alignment: .leading)
                            .accessibilityLabel("\(source) output")
                            .accessibilityIdentifier("button-output-\(source)")
                            Spacer()
                            if current != source {
                                Button {
                                    model.setMapping(source, to: source)
                                } label: {
                                    Image(systemName: "arrow.uturn.backward")
                                }
                                .buttonStyle(.borderless)
                                .help("Restore \(source)")
                                .accessibilityLabel("Restore \(source)")
                            }
                        }
                        .frame(minHeight: 30)
                        Divider()
                    }
                }
            }
        }
    }
}
