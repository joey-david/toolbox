import AppKit
import CoreVideo
import GazeCore

// GazeMac — wink-to-click gaze control that learns from its own use.
//
//   GazeMac                 run the menu-bar app
//   GazeMac selftest        load models, time the pipeline on synthetic frames
//   GazeMac export <dir>    decrypt recorded events for offline training
//   GazeMac stats           print label/metric summary

let args = CommandLine.arguments.dropFirst()

switch args.first {
case "selftest":
    guard let dylib = Paths.asset("libmediapipe.dylib"),
          let face = Paths.asset("face_landmarker_v2_with_blendshapes.task"),
          let gaze = Paths.asset("blazegaze.mlmodelc") else {
        print("FAIL: model assets not found"); exit(1)
    }
    do {
        let t0 = CFAbsoluteTimeGetCurrent()
        let gpu = args.contains("--gpu")    // experimental: aborts with the v0.1.0 dylib
        let est = try GazeEstimator(dylibURL: dylib, faceModelURL: face, gazeModelURL: gaze, gpuLandmarks: gpu)
        print("mediapipe delegate: \(gpu ? "GPU" : "CPU")")
        print(String(format: "models loaded in %.0f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1760, 1328, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { print("FAIL: pixel buffer"); exit(1) }
        // Synthetic frame: a rendered face (emoji) on grey, so the full
        // landmarks -> eye patch -> BlazeGaze path can run without a camera.
        CVPixelBufferLockBaseAddress(pb, [])
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.setFillColor(gray: 0.5, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            if let imgPath = args.dropFirst().first(where: { !$0.hasPrefix("--") }),
               let src = NSImage(contentsOfFile: imgPath)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
            } else {
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                ("🧑" as NSString).draw(at: NSPoint(x: w / 2 - 300, y: h / 2 - 330),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: 520)])
                NSGraphicsContext.current = nil
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        if let lm = try? FaceLandmarker(dylibURL: dylib, modelURL: face, gpu: gpu) {
            do {
                let r = try lm.detect(pixelBuffer: pb, timestampMs: 0)
                print("direct detect: face=\(r != nil) landmarks=\(r?.landmarks.count ?? 0) blendshapes=\(r?.blendshapes.count ?? 0)"
                      + (r.map { String(format: " blinkL %.2f blinkR %.2f", $0.blinkLeft, $0.blinkRight) } ?? ""))
            } catch { print("direct detect threw: \(error.localizedDescription)") }
        }
        var lat: [Double] = []
        var withGaze = 0
        for i in 0..<60 {
            let o = est.process(pixelBuffer: pb, timestamp: Double(i) / 30)
            if i >= 10 { lat.append(o.latencyMs) }
            if o.features != nil { withGaze += 1 }
            if i == 59, let f = o.features {
                print(String(format: "gaze raw (%.3f, %.3f) yaw %.2f depth %.0f cm luma %.2f", f.rawX, f.rawY, f.yaw, f.originZ, f.luma ?? -1))
            }
        }
        lat.sort()
        print("frames with a gaze estimate: \(withGaze)/60")
        print(String(format: "full pipeline on 1760x1328: median %.1f ms, p90 %.1f ms (budget at 30 fps: 33 ms)",
                     lat[lat.count / 2], lat[lat.count * 9 / 10]))
        print("OK")
    } catch {
        print("FAIL: \(error.localizedDescription)"); exit(1)
    }

case "export":
    guard let dir = args.dropFirst().first else { print("usage: GazeMac export <dir>"); exit(2) }
    do {
        let store = try SampleStore(root: Paths.dataURL)
        let n = try store.export(to: URL(fileURLWithPath: dir))
        print("exported \(n) events to \(dir)")
    } catch {
        print("export failed: \(error)"); exit(1)
    }

case "dump-calibration":
    do {
        let store = try SampleStore(root: Paths.dataURL)
        guard let c = store.loadState(OnlineCalibrator.self, name: "calibrator") else { print("none"); exit(0) }
        for r in c.records {
            let f = r.sample.features
            print(String(format: "%@ target %@ raw (%.3f, %.3f) yaw %.2f pitch %.2f origin (%.1f, %.1f, %.1f) luma %.2f",
                         r.holdout ? "HOLD " : "train", "\(r.sample.target.center)", f.rawX, f.rawY, f.yaw, f.pitch,
                         f.originX, f.originY, f.originZ, f.luma ?? -1))
        }
    } catch { print(error) }

case "refit":
    // Refit the stored calibrator offline and report held-out scores per
    // model level. --save deploys the result if it beats the active model.
    do {
        let store = try SampleStore(root: Paths.dataURL)
        guard var c = store.loadState(OnlineCalibrator.self, name: "calibrator") else { print("no calibrator"); exit(0) }
        let size = CGDisplayBounds(CGMainDisplayID()).size
        func show(_ name: String, _ m: PersonalMapping?) {
            guard let m, let s = c.score(m, screen: size) else { print("\(name): -"); return }
            print(String(format: "%@ level %d  holdout median %.0f pt  p95 %.0f pt  hit(≤%.0fpt) %.0f%%  n=%d", name, m.level,
                         s.medianErrorPx, s.p95ErrorPx, c.policy.hitTolerancePx, s.hitRate * 100, s.count))
        }
        show("active   ", c.active)
        let train = c.trainingSamples(now: Date())
        for level in 0...3 {
            var h = c.hyper; h.maxLevel = level
            show("level≤\(level) ", PersonalMapping.fit(train, hyper: h))
        }
        if args.contains("--save") {
            c.forceRescore(screen: size)
            let d = c.refit(screen: size)
            print("deploy: \(d.deployed) (\(d.reason))")
            store.saveState(c, name: "calibrator")
        }
    } catch { print(error) }

case "bridge-test":
    // Starts the DOM bridge on a spare port and posts snapshots to it.
    let port = 47999
    let bridge = DOMBridge(port: port, token: "secret")
    func post(_ token: String) -> Int {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/dom")!)
        req.httpMethod = "POST"
        req.httpBody = Data(#"{"token":"\#(token)","url":"https://example.com/","title":"Ex","vw":1000,"vh":800,"ts":1,"elements":[{"x":10,"y":20,"w":100,"h":30,"tag":"button","label":"Go"}]}"#.utf8)
        let sem = DispatchSemaphore(value: 0)
        var code = -1
        URLSession.shared.dataTask(with: req) { _, r, _ in code = (r as? HTTPURLResponse)?.statusCode ?? -1; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return code
    }
    Thread.sleep(forTimeInterval: 0.3)
    let bad = post("wrong"), good = post("secret")
    let snap = bridge.snapshot(url: "https://example.com/", title: nil)
    let t = snap?.targets(webArea: CGRect(x: 0, y: 100, width: 500, height: 400), firstID: 0) ?? []
    print("wrong token → \(bad), right token → \(good), snapshot elements \(snap?.elements.count ?? 0), target \(t.first?.rect ?? .zero) \(t.first?.role ?? "-")")
    print(bad == 403 && good == 204 && t.first?.rect == CGRect(x: 5, y: 110, width: 50, height: 15) ? "OK" : "FAIL")

case "clear-labels":
    // GazeMac clear-labels pointer   (quit the app first)
    guard let kindName = args.dropFirst().first, let kind = LabelKind(rawValue: kindName) else {
        print("usage: GazeMac clear-labels <pointer|corrected|weak|confirmed|accidental>"); exit(2)
    }
    do {
        let store = try SampleStore(root: Paths.dataURL)
        if kind == .pointer {
            let dir = Paths.dataURL.appendingPathComponent("labels")
            let n = store.loadLabels().count
            try? FileManager.default.removeItem(at: dir)
            print("deleted \(n) pointer label events (+ eye patches)")
        }
        guard var c = store.loadState(OnlineCalibrator.self, name: "calibrator") else { print("no calibrator"); exit(0) }
        let removed = c.removeRecords(source: kind)
        let d = c.refit(screen: CGDisplayBounds(CGMainDisplayID()).size)
        store.saveState(c, name: "calibrator")
        print("removed \(removed) calibrator records; refit from remaining \(c.trainingCount) train / \(c.holdoutCount) holdout: deployed=\(d.deployed) median \(String(format: "%.0f", d.active?.medianErrorPx ?? -1)) pt")
    } catch { print(error); exit(1) }

case "relabel":
    // Re-applies the current label policy to every stored click event.
    do {
        let store = try SampleStore(root: Paths.dataURL)
        let policy = AppConfig.load(from: Paths.configURL).labels
        var changed = 0
        for var e in store.loadAll() {
            let l = policy.label(for: e)
            if l != e.label { e.label = l; try store.save(e); changed += 1 }
        }
        print("relabelled \(changed) events")
    } catch { print(error); exit(1) }

case "install-userscript":
    var cfg = AppConfig.load(from: Paths.configURL)
    if cfg.domBridgeToken.isEmpty {
        cfg.domBridgeToken = (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined()
        cfg.save(to: Paths.configURL)
    }
    print(AppController.installUserscript(config: cfg))

case "stats":
    do {
        let store = try SampleStore(root: Paths.dataURL)
        let events = store.loadAll()
        var byKind: [String: Int] = [:]
        for e in events { byKind[e.label?.kind.rawValue ?? "unlabelled", default: 0] += 1 }
        print("events: \(events.count)  " + byKind.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        let labels = store.loadLabels()
        if !labels.isEmpty {
            let offs = labels.map(\.offset).sorted()
            print(String(format: "recenters: %d, median offset %.0f pt (last 10: %.0f pt)", labels.count, offs[offs.count / 2],
                         labels.suffix(10).map(\.offset).sorted()[min(labels.suffix(10).count, 10) / 2]))
        }
        print("calibration sessions: \(store.loadCalibrations().count)")
        if let m = store.loadState(InteractionMetrics.self, name: "metrics") {
            print("first-attempt success /100: \(m.firstAttemptSuccess.map { String(format: "%.1f", $0) } ?? "-")")
            print("corrections /100 clicks: \(m.correctionsPer100Clicks.map { String(format: "%.1f", $0) } ?? "-")")
            print("false clicks /hour: \(m.falseClicksPerHour.map { String(format: "%.2f", $0) } ?? "-")")
            print("median wink-to-click latency: \(m.medianLatencyMs.map { String(format: "%.0f ms", $0) } ?? "-")")
        }
        if let c = store.loadState(OnlineCalibrator.self, name: "calibrator") {
            let s = c.activeScore
            print("calibrator: train \(c.trainingCount) holdout \(c.holdoutCount) identity=\(c.active.isIdentity)"
                  + (s.map { String(format: " holdout hit %.0f%% median %.0f px", $0.hitRate * 100, $0.medianErrorPx) } ?? ""))
        }
    } catch {
        print("stats failed: \(error)"); exit(1)
    }

default:
    let app = NSApplication.shared
    let delegate = AppController()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
