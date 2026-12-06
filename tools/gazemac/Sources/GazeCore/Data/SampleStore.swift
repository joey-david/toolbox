import Foundation
import CryptoKit

/// Local, encrypted-at-rest store for interaction events.
///
/// Layout: `<root>/events/<yyyy-MM-dd>/<uuid>.json.enc` (+ optional
/// `<uuid>.eye.png.enc`, `<uuid>.screen.jpg.enc`). AES-GCM, key in
/// `<root>/.key` (0600). Nothing leaves the machine.
public final class SampleStore: @unchecked Sendable {
    public let root: URL
    private let key: SymmetricKey
    private let fm = FileManager.default
    private let lock = NSLock()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let keyURL = root.appendingPathComponent(".key")
        if let data = try? Data(contentsOf: keyURL), data.count == 32 {
            key = SymmetricKey(data: data)
        } else {
            let k = SymmetricKey(size: .bits256)
            let data = k.withUnsafeBytes { Data($0) }
            try data.write(to: keyURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            key = k
        }
    }

    private func dayFolder(_ date: Date, kind: String = "events") -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return root.appendingPathComponent(kind).appendingPathComponent(f.string(from: date))
    }

    func seal(_ data: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return combined
    }

    func open(_ data: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
    }

    /// Writes an attachment (eye patch, screenshot) for an event; returns its file name.
    @discardableResult
    public func writeAttachment(_ data: Data, eventID: UUID, date: Date, suffix: String,
                                kind: String = "events") throws -> String {
        let folder = dayFolder(date, kind: kind)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(eventID.uuidString).\(suffix).enc"
        try seal(data).write(to: folder.appendingPathComponent(name), options: [.atomic])
        return name
    }

    public func save(_ event: ClickEvent) throws {
        lock.lock(); defer { lock.unlock() }
        let folder = dayFolder(event.time)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try encoder.encode(event)
        try seal(data).write(to: folder.appendingPathComponent("\(event.id.uuidString).json.enc"),
                             options: [.atomic])
    }

    public func save(_ label: GazeLabelEvent) throws {
        lock.lock(); defer { lock.unlock() }
        let folder = dayFolder(label.time, kind: "labels")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try seal(try encoder.encode(label)).write(to: folder.appendingPathComponent("\(label.id.uuidString).json.enc"),
                                                  options: [.atomic])
    }

    public func loadLabels() -> [GazeLabelEvent] {
        let base = root.appendingPathComponent("labels")
        guard let days = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        var out: [GazeLabelEvent] = []
        for day in days {
            for f in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasSuffix(".json.enc") {
                if let d = try? Data(contentsOf: f), let plain = try? open(d),
                   let e = try? decoder.decode(GazeLabelEvent.self, from: plain) { out.append(e) }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    public func save(_ session: CalibrationSession) throws {
        lock.lock(); defer { lock.unlock() }
        let folder = dayFolder(session.time, kind: "calibration")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try seal(try encoder.encode(session)).write(to: folder.appendingPathComponent("\(session.id.uuidString).json.enc"),
                                                    options: [.atomic])
    }

    public func loadCalibrations() -> [CalibrationSession] {
        let base = root.appendingPathComponent("calibration")
        guard let days = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        var out: [CalibrationSession] = []
        for day in days {
            for f in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasSuffix(".json.enc") {
                if let d = try? Data(contentsOf: f), let plain = try? open(d),
                   let s = try? decoder.decode(CalibrationSession.self, from: plain) { out.append(s) }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    public func loadAll() -> [ClickEvent] {
        let base = root.appendingPathComponent("events")
        guard let days = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        var out: [ClickEvent] = []
        for day in days {
            guard let files = try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil) else { continue }
            for f in files where f.lastPathComponent.hasSuffix(".json.enc") {
                if let d = try? Data(contentsOf: f), let plain = try? open(d),
                   let e = try? decoder.decode(ClickEvent.self, from: plain) {
                    out.append(e)
                }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    /// Decrypts everything into `dir` for the offline (Python/MLX) pipeline:
    /// `events.jsonl` + attachments named `<uuid>.<suffix>`.
    public func export(to dir: URL) throws -> Int {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let events = loadAll()
        var lines = Data()
        for e in events {
            lines.append(try encoder.encode(e)); lines.append(0x0A)
            let folder = dayFolder(e.time)
            for name in ([e.eyePatchFile, e.screenshotFile].compactMap({ $0 }) + (e.extraEyePatchFiles ?? [])) {
                let src = folder.appendingPathComponent(name)
                if let d = try? Data(contentsOf: src), let plain = try? open(d) {
                    try plain.write(to: dir.appendingPathComponent(String(name.dropLast(4))))
                }
            }
        }
        try lines.write(to: dir.appendingPathComponent("events.jsonl"))

        // Calibration sessions: dots with per-frame features, landmarks, eye patches.
        var cal = Data()
        for s in loadCalibrations() {
            cal.append(try encoder.encode(s)); cal.append(0x0A)
            let folder = dayFolder(s.time, kind: "calibration")
            for name in s.dots.flatMap({ $0.frames.compactMap(\.eyePatchFile) }) {
                if let d = try? Data(contentsOf: folder.appendingPathComponent(name)), let plain = try? open(d) {
                    try plain.write(to: dir.appendingPathComponent(String(name.dropLast(4))))
                }
            }
        }
        try cal.write(to: dir.appendingPathComponent("calibration.jsonl"))

        // Pointer (recenter) labels.
        var lab = Data()
        for l in loadLabels() {
            lab.append(try encoder.encode(l)); lab.append(0x0A)
            let folder = dayFolder(l.time, kind: "labels")
            for name in l.eyePatchFiles {
                if let d = try? Data(contentsOf: folder.appendingPathComponent(name)), let plain = try? open(d) {
                    try plain.write(to: dir.appendingPathComponent(String(name.dropLast(4))))
                }
            }
        }
        try lab.write(to: dir.appendingPathComponent("labels.jsonl"))
        return events.count
    }

    // MARK: Small JSON state files (calibrator, metrics, config).

    public func saveState<T: Encodable>(_ value: T, name: String) {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? encoder.encode(value), let sealed = try? seal(d) else { return }
        try? sealed.write(to: root.appendingPathComponent("\(name).enc"), options: [.atomic])
    }

    public func loadState<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard let d = try? Data(contentsOf: root.appendingPathComponent("\(name).enc")),
              let plain = try? open(d) else { return nil }
        return try? decoder.decode(type, from: plain)
    }
}
