import AppKit
import AVFoundation
import Carbon.HIToolbox
import GazeCore

/// Owns the whole loop: camera -> gaze -> wink -> target -> click ->
/// feedback window -> label -> calibrator.
final class AppController: NSObject, NSApplicationDelegate {
    // Model + state (main thread unless noted).
    private var config = AppConfig.load(from: Paths.configURL)
    private var store: SampleStore!
    private var calibrator: OnlineCalibrator!
    private var metrics = InteractionMetrics()
    private var winks = WinkDetector()
    private var history = GazeHistory()
    private var filterX = OneEuroFilter(), filterY = OneEuroFilter()
    private var frameRing: [(time: TimeInterval, patch: CVPixelBuffer?, landmarks: [[Double]]?)] = []

    // Perception (frame queue).
    private lazy var camera: CameraCapture = {
        var c = CameraCapture.Configuration()
        c.preferredWidth = config.captureWidth
        c.preferredHeight = config.captureHeight
        return CameraCapture(configuration: c)
    }()
    private var estimator: GazeEstimator?
    private var frameTask: Task<Void, Never>?

    // UI.
    private var statusItem: NSStatusItem!
    private var overlay: GazeOverlay!
    private let hotkeys = HotKeys()
    private var rightOption: RightOptionTap?
    private var correctionPanel: GazeCorrectionPanel?
    private var centerPanel: CorrectionCenterPanel?
    private var centerOpenedAt = 0.0

    /// Eye-closure episodes of the last ~15 s, with what the detector did.
    private struct EpisodeRecord {
        var episode: ClosureEpisode
        var end: TimeInterval
        var fired: WinkSide?
        var verdict: String
        var labeled = false
    }
    private var recentEpisodes: [EpisodeRecord] = []
    /// Labeled episodes the wink thresholds are tuned on.
    private var winkLabels: [LabeledEpisode] = []
    private var lastNoGaze: (time: TimeInterval, reason: String, fewSamples: Bool)?
    private var tuning = false
    private var escMonitor: Any?
    private let ax = AccessibilityTargets()
    private let axQueue = DispatchQueue(label: "gazemac.ax", qos: .userInteractive)
    private let snapshotter = ScreenSnapshotter()
    private var correction: CorrectionOverlay?
    private var calibrationWindow: CalibrationWindow?

    // Runtime flags.
    private var paused = false
    private var faceFound = false
    private var lastYaw = 0.0
    private var busyClicking = false
    private var fps = 0.0, lastFrameTime = 0.0, latencyMs = 0.0
    private var lastFeatures: GazeFeatures?
    private var calibrationSink: ((GazeObservation) -> Void)?
    private var episode: [(t: Double, l: Float, r: Float)] = []
    private var episodeBlockedReason: String?
    private var labelsSinceRefit = 0
    private var refitting = false
    private var trackedTickStart: Date?
    private var novelty = 0.0
    private var noveltySince: Date?
    private var lastNoveltyPrompt = Date.distantPast
    private var lastLuma: Double?
    private var domBridge: DOMBridge?
    /// Immediate offset from the recenter shortcut (normalized units),
    /// applied on top of the mapping until a refit trained on those labels
    /// is deployed.
    private var drift = CGVector(dx: 0, dy: 0)

    // The click awaiting feedback.
    private struct Pending {
        var event: ClickEvent
        var screenshot: CGImage?
        var eyePatch: CVPixelBuffer?
        var extraPatches: [CVPixelBuffer] = []
        var logging: Bool
        var deadline: Date
    }
    private var pending: Pending?
    private var finalizeTimer: Timer?

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ note: Notification) {
        config.save(to: Paths.configURL)            // write defaults so they're editable
        do {
            store = try SampleStore(root: Paths.dataURL)
        } catch {
            fatalError("cannot open data store: \(error)")
        }
        calibrator = store.loadState(OnlineCalibrator.self, name: "calibrator")
            ?? OnlineCalibrator(policy: config.calibratorPolicy)
        calibrator.policy = config.calibratorPolicy
        metrics = store.loadState(InteractionMetrics.self, name: "metrics") ?? InteractionMetrics()
        winkLabels = store.loadState([LabeledEpisode].self, name: "wink-labels") ?? []
        winks.config = config.wink
        if let b = store.loadState([Float].self, name: "wink-baseline"), b.count == 2 {
            winks.setBaseline(left: b[0], right: b[1])
        }
        MetricFaceOrigin.horizontalFOVDegrees = config.cameraHorizontalFOV
        filterX = OneEuroFilter(minCutoff: config.smoothingMinCutoff, beta: config.smoothingBeta)
        filterY = filterX

        overlay = GazeOverlay()
        overlay.view.showDot = config.showGazeDot
        overlay.view.subtle = config.gazeDotStyle != "full"
        startDOMBridge()
        setupMenu()
        setupHotkeys()
        observeApps()

        if !AccessibilityTargets.isTrusted { AccessibilityTargets.requestTrust() }
        if !ScreenSnapshotter.hasPermission { ScreenSnapshotter.requestPermission() }

        do {
            guard let dylib = Paths.asset("libmediapipe.dylib"),
                  let face = Paths.asset("face_landmarker_v2_with_blendshapes.task"),
                  let gaze = Paths.asset("blazegaze.mlmodelc") else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "model assets missing"])
            }
            // CPU (XNNPACK): ~8 ms/frame at 1760x1328 on M5. The bundled
            // dylib's GPU delegate aborts on macOS.
            estimator = try GazeEstimator(dylibURL: dylib, faceModelURL: face, gazeModelURL: gaze)
        } catch {
            alert("GazeMac can't load its models", error.localizedDescription)
            return
        }
        startCamera()
        Log.info("permissions: accessibility=\(AccessibilityTargets.isTrusted) screenRecording=\(ScreenSnapshotter.hasPermission)")
        if !calibrator.records.isEmpty { refitInBackground(reason: "launch") }
        if !config.winkTrained {
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
                self?.showBanner("Set up winks for your eyes: ⌥⇧W (30 s)", seconds: 6)
            }
        }
        Log.info("started; calibrator holdout=\(calibrator.holdoutCount) train=\(calibrator.trainingCount) identity=\(calibrator.active.isIdentity)")
        if calibrator.active.isIdentity {
            showBanner("Not calibrated yet: menu ◉ → Calibrate (⌥⇧C)", seconds: 6)
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        persist()
        camera.stop()
    }

    private func persist() {
        store.saveState(calibrator, name: "calibrator")
        store.saveState(metrics, name: "metrics")
        store.saveState([winks.baseline.left, winks.baseline.right], name: "wink-baseline")
        store.saveState(winkLabels, name: "wink-labels")
    }

    // MARK: Camera loop

    private func startCamera() {
        frameTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await self.camera.start()
                Log.info("camera started: \(self.camera.activeFormatDescription)")
            } catch {
                await MainActor.run { self.alert("Camera unavailable", error.localizedDescription) }
                return
            }
            for await frame in self.camera.frames {
                if Task.isCancelled { break }
                guard let estimator = self.estimator else { continue }
                let obs = estimator.process(pixelBuffer: frame.pixelBuffer, timestamp: frame.timestampSeconds)
                DispatchQueue.main.async { self.handle(obs) }
            }
        }
    }

    private func handle(_ obs: GazeObservation) {
        let t = obs.timestamp
        if lastFrameTime > 0 { fps = 0.9 * fps + 0.1 / max(1e-3, t - lastFrameTime) }
        lastFrameTime = t
        latencyMs = 0.9 * latencyMs + 0.1 * obs.latencyMs
        faceFound = obs.faceFound

        let screen = ScreenGeometry.mainBounds
        if let f = obs.features {
            lastFeatures = f
            lastYaw = f.yaw
            lastLuma = f.luma
            updateNovelty(f)
            let m = calibrator.active.predict(f)
            let n = CGPoint(x: m.x + drift.dx, y: m.y + drift.dy)
            let p = CGPoint(x: screen.minX + n.x * screen.width, y: screen.minY + n.y * screen.height)
            let clamped = CGPoint(x: min(max(p.x, screen.minX - 50), screen.maxX + 50),
                                  y: min(max(p.y, screen.minY - 50), screen.maxY + 50))
            history.append(GazeSampleRecord(time: t, point: clamped, features: f))
            let sx = filterX.filter(Double(clamped.x), at: t), sy = filterY.filter(Double(clamped.y), at: t)
            overlay.view.gaze = CGPoint(x: sx, y: sy)
            overlay.view.sigma = mappingSigma
            calibrationSink?(obs)
        } else if !obs.faceFound {
            overlay.view.gaze = nil
        }
        frameRing.append((t, obs.eyePatch, obs.landmarks))
        if frameRing.count > 45 { frameRing.removeFirst(frameRing.count - 45) }

        // Tracked-time accounting for false-clicks-per-hour.
        let tracking = obs.faceFound && !paused
        if tracking, trackedTickStart == nil { trackedTickStart = Date() }
        if !tracking, let s = trackedTickStart { metrics.trackedSeconds += Date().timeIntervalSince(s); trackedTickStart = nil }

        let blocked: String? = !obs.faceFound ? "no face" : paused ? "paused"
            : abs(lastYaw) >= config.maxHeadYaw ? String(format: "head turned (yaw %.2f)", lastYaw)
            : calibrationWindow != nil ? "calibrating" : correction != nil ? "correcting"
            : winkSetup != nil ? "wink setup" : correctionPanel != nil ? "gaze correction mode" : centerPanel != nil ? "correction center open" : busyClicking ? "previous click in progress" : nil
        let wink = winks.update(time: t, left: obs.blinkLeft, right: obs.blinkRight, allowed: blocked == nil)
        overlay.view.blink = winks.normalized
        overlay.view.blinkThresholds = (winks.config.closedThreshold, winks.config.otherEyeMax)
        recordWinkSetup(t: t)
        logEpisode(t: t, blocked: blocked)
        if let wink { handleWink(wink) }
        updateStatus()
        if overlay.view.showDebug { overlay.view.debugLines = debugLines() }
        overlay.view.refresh()
    }

    /// Uncertainty of the active mapping in px (large when uncalibrated),
    /// inflated when the head is somewhere the model hasn't been trained.
    private var mappingSigma: Double {
        guard let s = calibrator.activeScore, !calibrator.active.isIdentity else { return 150 }
        let base = max(config.sigmaFloorPx, s.medianErrorPx * 1.2)
        return base * (1 + max(0, novelty - 0.5 * config.noveltyThreshold))
    }

    /// Tracks how far the current head placement (distance, offset, angle)
    /// is from anything in the training data; suggests a quick
    /// recalibration when the user has settled into a new position.
    private func updateNovelty(_ f: GazeFeatures) {
        guard let n = calibrator.active.novelty(f) else { novelty = 0; return }
        novelty = 0.95 * novelty + 0.05 * n
        if novelty > config.noveltyThreshold {
            if noveltySince == nil { noveltySince = Date() }
            if Date().timeIntervalSince(noveltySince!) > 4, Date().timeIntervalSince(lastNoveltyPrompt) > 600,
               calibrationWindow == nil {
                lastNoveltyPrompt = Date()
                showBanner(String(format: "New position (%.0f cm from camera): quick 5-dot recalibration ⌥⇧R", f.originZ),
                           seconds: 5)
            }
        } else {
            noveltySince = nil
        }
    }

    // MARK: Wink -> click

    private func handleWink(_ wink: WinkEvent) {
        guard var fixationVar = history.fixation(before: wink.onset, window: config.fixationWindow,
                                              clusterRadius: config.fixationClusterRadius,
                                              minSamples: config.fixationMinSamples,
                                              sigmaFloor: config.sigmaFloorPx) else {
            let n = history.samples(from: wink.onset - 0.03 - config.fixationWindow, to: wink.onset - 0.03).count
            let few = n < config.fixationMinSamples
            let reason = few
                ? "only \(n) gaze samples in the \(Int(config.fixationWindow * 1000)) ms before the wink (eyes narrowing, face lost?)"
                : "gaze kept moving more than \(Int(config.fixationClusterRadius)) pt"
            lastNoGaze = (wink.onset, reason, few)
            Log.info("no stable gaze: \(reason)")
            flash(point: overlay.view.gaze ?? .zero, rect: nil, color: .systemGray)
            showBanner("No stable gaze before the wink · right ⌥ → S if that's wrong", seconds: 1.5)
            return
        }
        fixationVar.sigma = max(fixationVar.sigma, mappingSigma)
        let fixation = fixationVar
        let gazePoint = fixation.point
        let screen = ScreenGeometry.mainBounds
        nonisolated(unsafe) let ring = frameRing.last { $0.time <= wink.onset && $0.patch != nil }
        let fixationPatches = frameRing.filter { $0.time >= fixation.start && $0.time <= fixation.end }.compactMap(\.patch)
        nonisolated(unsafe) let extraPatches = stride(from: 0, to: fixationPatches.count, by: max(1, fixationPatches.count / 4)).map { fixationPatches[$0] }.prefix(4)
        let recent = history.samples(from: wink.onset - 0.3, to: wink.onset)
        busyClicking = true

        axQueue.async { [self] in
            var found = config.snapToTargets
                ? ax.collect(around: gazePoint, radius: config.candidateRadiusPx, screen: screen)
                : AccessibilityTargets.Result(targets: [], elements: [:], pid: nil, bundleID: nil, secure: false)
            if let web = found.webArea, let snap = domBridge?.snapshot(url: web.url, title: web.title) {
                let dom = snap.targets(webArea: web.frame, firstID: 10_000)
                let before = found.targets.count
                found.targets = TargetMerge.merge(ax: found.targets, dom: dom, near: gazePoint, radius: config.candidateRadiusPx)
                Log.info("DOM bridge: \(snap.elements.count) elements, +\(found.targets.count - before) targets near gaze")
            }
            let resolver = IntentResolver(config: config.resolver)
            let resolution = resolver.resolve(gaze: gazePoint, sigma: fixation.sigma,
                                              candidates: found.targets, screen: screen)
            let excluded = found.secure || config.excludedBundleIDs.contains(found.bundleID ?? "")
            let targetEl = resolution.target.flatMap { found.elements[$0.id] }
            let before = ax.uiState(target: targetEl)

            Task { @MainActor in
                let shot = excluded ? nil : await self.snapshotter.capture()
                self.execute(wink: wink, fixation: fixation, recent: recent, screen: screen,
                             found: found, resolution: resolution, excluded: excluded,
                             screenshot: shot, ring: ring, targetEl: targetEl, before: before)
                self.pending?.extraPatches = Array(extraPatches)
            }
        }
    }

    private func execute(wink: WinkEvent, fixation: Fixation, recent: [GazeSampleRecord], screen: CGRect,
                         found: AccessibilityTargets.Result, resolution: Resolution, excluded: Bool,
                         screenshot: CGImage?, ring: (time: TimeInterval, patch: CVPixelBuffer?, landmarks: [[Double]]?)?,
                         targetEl: AXUIElement?, before: AccessibilityTargets.UIState) {
        defer { busyClicking = false }
        // A previous click still awaiting feedback is finalized now.
        if pending != nil { finalizePending() }

        var shouldClick: Bool
        switch resolution.decision {
        case .snap, .raw: shouldClick = true
        case .ambiguous: shouldClick = config.ambiguousAction == "raw"
        case .refused: shouldClick = false
        }
        if paused { shouldClick = false }

        if shouldClick && !AccessibilityTargets.isTrusted {
            shouldClick = false
            Log.info("click blocked: Accessibility permission missing")
            showBanner("GazeMac needs Accessibility permission to click (System Settings → Privacy & Security → Accessibility)", seconds: 4)
        }
        if shouldClick {
            Clicker.click(at: resolution.clickPoint, side: wink.side)
            metrics.recordLatency((ProcessInfo.processInfo.systemUptime - wink.onset) * 1000)
        }
        let color: NSColor = !shouldClick ? .systemRed
            : resolution.decision == .snap ? .systemGreen : .systemOrange
        flash(point: resolution.clickPoint, rect: resolution.target?.rect, color: color)
        if resolution.decision == .refused {
            showBanner("Not clicking “\(resolution.target?.title ?? "")” on an inferred target. Look right at it.", seconds: 2.5)
        }

        var event = ClickEvent(wink: wink.side, appBundleID: found.bundleID, screen: screen, fixation: fixation,
                               gazeHistory: recent, candidates: found.targets, resolution: resolution,
                               clicked: shouldClick)
        event.landmarks = ring?.landmarks?.map { $0.map(Float.init) }
        pending = Pending(event: event, screenshot: screenshot, eyePatch: ring?.patch, logging: !excluded,
                          deadline: Date().addingTimeInterval(config.feedbackWindow))
        let id = event.id

        // Did the UI react like a hit should?
        if shouldClick {
            DispatchQueue.main.asyncAfter(deadline: .now() + config.uiChangeCheckDelay) { [self] in
                axQueue.async { [self] in
                    let after = ax.uiState(target: targetEl)
                    DispatchQueue.main.async { [self] in
                        guard pending?.event.id == id else { return }
                        pending?.event.outcome.uiChanged = after != before
                    }
                }
            }
        }
        finalizeTimer?.invalidate()
        finalizeTimer = Timer.scheduledTimer(withTimeInterval: config.feedbackWindow, repeats: false) { [weak self] _ in
            guard let self, self.correction == nil, self.centerPanel == nil, self.pending?.event.id == id else { return }
            self.finalizePending()
        }
    }

    /// Labels the pending event, stores it, and feeds the calibrator.
    private func finalizePending() {
        guard var p = pending else { return }
        pending = nil
        finalizeTimer?.invalidate()
        p.event.outcome.finalizedAt = Date()
        let label = config.labels.label(for: p.event)
        p.event.label = label
        metrics.record(label.kind, clicked: p.event.clicked, refused: p.event.resolution.decision == .refused)

        if p.logging {
            if config.saveEyePatches, let patch = p.eyePatch, let png = ImageCoding.png(patch) {
                p.event.eyePatchFile = try? store.writeAttachment(png, eventID: p.event.id, date: p.event.time, suffix: "eye.png")
            }
            if config.saveEyePatches, !p.extraPatches.isEmpty {
                p.event.extraEyePatchFiles = p.extraPatches.enumerated().compactMap { i, patch in
                    ImageCoding.png(patch).flatMap {
                        try? store.writeAttachment($0, eventID: p.event.id, date: p.event.time, suffix: "eye\(i + 1).png")
                    }
                }
            }
            if config.saveScreenshots,
               let img = p.screenshot, let jpg = ImageCoding.jpeg(img) {
                p.event.screenshotFile = try? store.writeAttachment(jpg, eventID: p.event.id, date: p.event.time, suffix: "screen.jpg")
            }
            do { try store.save(p.event) } catch { Log.info("save failed: \(error)") }

            if let sample = LabelPolicy.mappingSample(for: p.event, label: label) {
                calibrator.add(sample, source: label.kind)
                labelsSinceRefit += label.kind.isStrong || label.kind == .confirmed ? 3 : 1
                if labelsSinceRefit >= 10 { refitInBackground(reason: "online") }
            }
        }
        Log.info("click \(p.event.wink) \(p.event.resolution.decision) label=\(label.kind) target=\(p.event.resolution.target?.role ?? "-") post=\(String(format: "%.2f", p.event.resolution.posterior))")
        persist()
    }

    private func refitInBackground(reason: String, then: ((DeploymentDecision) -> Void)? = nil) {
        guard !refitting else { return }
        refitting = true
        labelsSinceRefit = 0
        var copy = calibrator!
        let size = ScreenGeometry.mainBounds.size
        DispatchQueue.global(qos: .utility).async { [self] in
            let decision = copy.refit(screen: size)
            DispatchQueue.main.async { [self] in
                refitting = false
                // Labels may have arrived meanwhile; keep them, adopt the model.
                if decision.deployed {
                    calibrator.adopt(from: copy)
                    drift = .zero          // the new model has learned from the recenter labels
                }
                Log.info("refit(\(reason)): deployed=\(decision.deployed) \(decision.reason) active=\(fmt(decision.active)) cand=\(fmt(decision.candidate))")
                persist()
                then?(decision)
            }
        }
    }

    private func fmt(_ s: MappingScore?) -> String {
        guard let s else { return "-" }
        return String(format: "hit %.0f%% med %.0fpx p95 %.0fpx n=%d", s.hitRate * 100, s.medianErrorPx, s.p95ErrorPx, s.count)
    }

    // MARK: Correction

    private func openCorrection(precise: Bool = false) {
        guard correction == nil, calibrationWindow == nil else { return }
        guard let p = pending, Date() <= p.deadline.addingTimeInterval(1) else {
            showBanner("Nothing to correct (window is \(Int(config.feedbackWindow)) s)", seconds: 1.5)
            return
        }
        finalizeTimer?.invalidate()
        let instruction = precise
            ? "Click the exact spot you were looking at  ·  A = wink was accidental  ·  Esc = cancel"
            : "Click the element you meant  ·  A = wink was accidental  ·  Esc = cancel"
        let overlayWindow = CorrectionOverlay(screenshot: p.screenshot, event: p.event, instruction: instruction) { [weak self] outcome in
            guard let self else { return }
            self.correction = nil
            switch outcome {
            case .corrected(let q):
                let hit = (self.pending?.event.candidates ?? [])
                    .filter { $0.rect.contains(q) }
                    .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
                self.pending?.event.outcome.correctedPoint = q
                self.pending?.event.outcome.correctedTarget = precise ? nil : hit
                self.finalizePending()
                self.confirm(precise ? "Exact position recorded" : (hit != nil ? "Intended element recorded" : "Recorded (no element there: kept as a point)"),
                             at: q)
            case .accidental:
                self.pending?.event.outcome.accidental = true
                self.finalizePending()
                self.showBanner("Marked as accidental wink", seconds: 1.2)
            case .cancelled:
                self.finalizePending()
            }
        }
        correction = overlayWindow
        overlayWindow.present()
    }

    // MARK: Calibration

    /// Full: 12 training + 4 held-out dots. Quick (new posture/lighting):
    /// 4 training + 1 held-out dot, added on top of earlier sessions so the
    /// mapping covers every position the user actually sits in. Every frame
    /// (features, landmarks, eye patch) is saved for later model training.
    private var calibrationSession: CalibrationSession?

    private func startCalibration(quick: Bool = false) {
        guard calibrationWindow == nil, correction == nil, winkSetup == nil, estimator != nil else { return }
        var points: [(CGPoint, Bool)] = []
        if quick {
            for (x, y) in [(0.12, 0.12), (0.88, 0.12), (0.12, 0.88), (0.88, 0.88)] { points.append((CGPoint(x: x, y: y), false)) }
            points.append((CGPoint(x: 0.5, y: 0.5), true))
        } else {
            for y in [0.08, 0.5, 0.92] { for x in [0.06, 0.35, 0.65, 0.94] { points.append((CGPoint(x: x, y: y), false)) } }
            for y in [0.3, 0.7] { for x in [0.22, 0.78] { points.append((CGPoint(x: x, y: y), true)) } }
        }
        points.shuffle()
        // Warm-up dot: the first dot of a session is consistently off (eyes
        // and posture still settling), so it is recorded but not trained on.
        points.insert((CGPoint(x: 0.5, y: 0.5), false), at: 0)
        noveltySince = nil
        calibrationSession = CalibrationSession(kind: quick ? "quick" : "full", screen: ScreenGeometry.mainBounds,
                                                captureFormat: camera.activeFormatDescription)

        let win = CalibrationWindow()
        calibrationWindow = win
        win.onCancel = { [weak self] in self?.endCalibration(message: nil) }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        runCalibrationPoint(points, index: 0, retry: false)
    }

    private func runCalibrationPoint(_ points: [(CGPoint, Bool)], index: Int, retry: Bool) {
        guard let win = calibrationWindow else { return }
        guard index < points.count else {
            if let session = calibrationSession {
                do { try store.save(session) } catch { Log.info("calibration save failed: \(error)") }
                let frames = session.dots.reduce(0) { $0 + $1.frames.count }
                Log.info("calibration session \(session.kind): \(session.dots.filter(\.accepted).count)/\(session.dots.count) dots accepted, \(frames) frames saved")
            }
            calibrationSession = nil
            win.dotView.dot = nil
            win.dotView.message = "Fitting…"
            win.dotView.needsDisplay = true
            refitInBackground(reason: "calibration") { [weak self] d in
                guard let self else { return }
                let s = self.calibrator.activeScore
                let msg = d.deployed
                    ? String(format: "Calibrated: median error %.0f pt on held-out dots", d.active?.medianErrorPx ?? 0)
                    : String(format: "Kept current model (median %.0f pt); this session's data is still used", s?.medianErrorPx ?? 0)
                self.endCalibration(message: msg)
            }
            return
        }
        let (pt, holdout) = points[index]
        let warmup = index == 0
        let screen = ScreenGeometry.mainBounds
        win.dotView.dot = pt
        win.dotView.message = warmup ? "Look at each dot until it shrinks. Esc cancels." : (retry ? "Again, please: hold your gaze on the dot" : nil)
        var frames: [CalibrationFrame] = []
        let start = Date()
        let settle = warmup ? 1.0 : 0.7, collect = warmup ? 0.8 : 1.2
        let sessionDate = calibrationSession?.time ?? Date()
        var frameCount = 0
        calibrationSink = { [weak self] obs in
            guard let self, let f = obs.features else { return }
            let age = Date().timeIntervalSince(start)
            guard age >= settle && age <= settle + collect else { return }
            frameCount += 1
            var file: String?
            if frameCount % 2 == 0, let patch = obs.eyePatch {
                // PNG encoding off the main thread; the name is known up front.
                let frameID = UUID(), store = self.store!, day = sessionDate
                file = "\(frameID.uuidString).eye.png.enc"
                DispatchQueue.global(qos: .utility).async {
                    if let png = ImageCoding.png(patch) {
                        _ = try? store.writeAttachment(png, eventID: frameID, date: day, suffix: "eye.png", kind: "calibration")
                    }
                }
            }
            frames.append(CalibrationFrame(time: obs.timestamp, features: f,
                                           landmarks: obs.landmarks?.map { $0.map(Float.init) }, eyePatchFile: file))
        }
        let tick = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak win] t in
            guard let win else { t.invalidate(); return }
            win.dotView.progress = min(1, Date().timeIntervalSince(start) / (settle + collect))
            win.dotView.needsDisplay = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + settle + collect + 0.05) { [weak self] in
            tick.invalidate()
            guard let self, self.calibrationWindow != nil else { return }
            self.calibrationSink = nil
            let summary = CalibrationSession.summarize(frames)
            let steady = (summary?.1 ?? 1) <= 0.06          // ~90 pt of raw-gaze scatter
            let accepted = frames.count >= 10 && steady && !warmup
            self.calibrationSession?.dots.append(CalibrationDot(
                target: pt, targetPoints: CGPoint(x: screen.minX + pt.x * screen.width, y: screen.minY + pt.y * screen.height),
                holdout: holdout, warmup: warmup, frames: frames, dispersion: summary?.1 ?? .nan, accepted: accepted))
            if accepted, let (f, _) = summary {
                self.calibrator.add(MappingSample(features: f, target: .point(pt), weight: 1),
                                    source: .calibration, holdout: holdout)
            }
            if warmup || accepted || retry {
                self.runCalibrationPoint(points, index: index + 1, retry: false)
            } else {
                Log.info(String(format: "calibration dot %@ rejected: %d frames, scatter %.3f", "\(pt)", frames.count, summary?.1 ?? -1))
                self.runCalibrationPoint(points, index: index, retry: true)
            }
        }
    }

    private func endCalibration(message: String?) {
        calibrationSink = nil
        calibrationSession = nil
        guard let win = calibrationWindow else { return }
        if let message {
            win.dotView.message = message
            win.dotView.needsDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                win.orderOut(nil); self?.calibrationWindow = nil
            }
        } else {
            win.orderOut(nil); calibrationWindow = nil
        }
    }

    // MARK: Wink setup

    /// Guided: a few left winks, right winks and natural blinks, then
    /// thresholds are fitted to this user's eyes, camera and lighting.
    private struct WinkSetup {
        var phase = 0
        var frames: [[(t: Double, l: Float, r: Float)]] = [[], [], []]
        var phaseStart = Date()
    }
    private var winkSetup: WinkSetup?
    private let winkPhases = [("Wink your LEFT eye 3 times, about half a second each", 8.0),
                              ("Now wink your RIGHT eye 3 times", 8.0),
                              ("Now blink normally 3–4 times (both eyes)", 7.0)]

    private func startWinkSetup() {
        guard winkSetup == nil, calibrationWindow == nil, correction == nil else { return }
        winkSetup = WinkSetup()
        advanceWinkSetup()
    }

    private func advanceWinkSetup() {
        guard var ws = winkSetup else { return }
        if ws.phase >= winkPhases.count {
            finishWinkSetup(ws)
            return
        }
        ws.phaseStart = Date()
        winkSetup = ws
        let (text, seconds) = winkPhases[ws.phase]
        showBanner("Wink setup \(ws.phase + 1)/3 · \(text)", seconds: seconds)
        let phase = ws.phase
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.winkSetup?.phase == phase else { return }
            self.winkSetup?.phase += 1
            self.advanceWinkSetup()
        }
    }

    private func recordWinkSetup(t: Double) {
        guard var ws = winkSetup, ws.phase < 3 else { return }
        // Skip the first 0.8 s of each phase (reading the prompt).
        guard Date().timeIntervalSince(ws.phaseStart) > 0.8 else { return }
        ws.frames[ws.phase].append((t, winks.normalized.left, winks.normalized.right))
        winkSetup = ws
    }

    private func finishWinkSetup(_ ws: WinkSetup) {
        winkSetup = nil
        let eps = ws.frames.map { WinkTraining.episodes($0) }
        for (i, name) in ["left", "right", "blink"].enumerated() {
            for e in eps[i] {
                Log.info(String(format: "wink setup %@: L %.2f R %.2f other %.2f hold %.0f ms", name,
                                e.leftPeak, e.rightPeak, e.otherMax, e.holdDuration * 1000))
            }
        }
        let res = WinkTraining.fit(leftPhase: eps[0], rightPhase: eps[1], blinkPhase: eps[2], base: config.wink)
        Log.info("wink setup: ok=\(res.ok) \(res.summary)")
        if res.ok {
            config.wink = res.config
            config.wink.adaptBaseline = true
            config.winkTrained = true
            winks.config = config.wink
            config.save(to: Paths.configURL)
            showBanner("Winks set up. " + res.summary, seconds: 8)
        } else {
            showBanner("Wink setup failed: " + res.summary + " (⌥⇧W to retry)", seconds: 8)
        }
    }

    static func median(_ v: [Double]) -> Double {
        let s = v.sorted(); return s.isEmpty ? .nan : s[s.count / 2]
    }

    // MARK: Menu, hotkeys, status

    private var statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var metricsLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var pauseItem: NSMenuItem!
    private var dotItem: NSMenuItem!
    private var debugItem: NSMenuItem!
    private var snapItem: NSMenuItem!

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◌"
        let menu = NSMenu()
        menu.addItem(statusLine)
        menu.addItem(metricsLine)
        menu.addItem(.separator())
        pauseItem = item("Pause (⌥⇧P)", #selector(togglePause))
        menu.addItem(pauseItem)
        menu.addItem(item("Calibrate… (⌥⇧C)", #selector(calibrateAction)))
        menu.addItem(item("Quick recalibration, 5 dots (⌥⇧R)", #selector(quickCalibrateAction)))
        menu.addItem(item("Set up winks… (⌥⇧W)", #selector(winkSetupAction)))
        menu.addItem(item("Correction center (right ⌥)", #selector(centerAction)))
        menu.addItem(item("Gaze correction: point & click", #selector(gazeCorrectionAction)))
        menu.addItem(item("Fix last wink click (⌥⇧`)", #selector(correctAction)))
        menu.addItem(.separator())
        dotItem = item("Show gaze dot (⌥⇧G)", #selector(toggleDot))
        debugItem = item("Show debug HUD (⌥⇧D)", #selector(toggleDebug))
        snapItem = item("Snap to UI elements", #selector(toggleSnap))
        menu.addItem(dotItem); menu.addItem(debugItem); menu.addItem(snapItem)
        menu.addItem(.separator())
        menu.addItem(item("Reset personal calibration…", #selector(resetCalibration)))
        menu.addItem(item("Install Safari userscript", #selector(installUserscriptAction)))
        menu.addItem(item("Open data folder", #selector(openData)))
        menu.addItem(item("Edit config (restart to apply)", #selector(openConfig)))
        menu.addItem(.separator())
        menu.addItem(item("Quit GazeMac", #selector(quit)))
        statusItem.menu = menu
        refreshMenuChecks()
    }

    private func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    private func refreshMenuChecks() {
        pauseItem.state = paused ? .on : .off
        dotItem.state = config.showGazeDot ? .on : .off
        debugItem.state = overlay.view.showDebug ? .on : .off
        snapItem.state = config.snapToTargets ? .on : .off
    }

    private func setupHotkeys() {
        let mods = optionKey | shiftKey
        hotkeys.register(keyCode: kVK_ANSI_Grave, modifiers: mods) { [weak self] in self?.openCorrection() }
        hotkeys.register(keyCode: kVK_ANSI_P, modifiers: mods) { [weak self] in self?.togglePause() }
        hotkeys.register(keyCode: kVK_ANSI_C, modifiers: mods) { [weak self] in self?.startCalibration() }
        hotkeys.register(keyCode: kVK_ANSI_R, modifiers: mods) { [weak self] in self?.startCalibration(quick: true) }
        hotkeys.register(keyCode: kVK_ANSI_W, modifiers: mods) { [weak self] in self?.startWinkSetup() }
        rightOption = RightOptionTap()
        rightOption?.onTap = { [weak self] _ in self?.toggleCenter() }
        hotkeys.register(keyCode: kVK_ANSI_G, modifiers: mods) { [weak self] in self?.toggleDot() }
        hotkeys.register(keyCode: kVK_ANSI_D, modifiers: mods) { [weak self] in self?.toggleDebug() }
    }

    private func observeApps() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                AccessibilityTargets.enableAccessibility(for: app)
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.overlay.refit(); self?.snapshotter.invalidate()
        }
    }

    private func updateStatus() {
        let symbol = paused ? "❚❚" : !faceFound ? "◌" : calibrator.active.isIdentity ? "◎" : "◉"
        if statusItem.button?.title != symbol { statusItem.button?.title = symbol }
        statusLine.title = paused ? "Paused" : !faceFound ? "No face" :
            String(format: "Tracking %.0f fps · %.0f ms/frame", fps, latencyMs)
        let success = metrics.firstAttemptSuccess.map { String(format: "%.0f%%", $0) } ?? "–"
        metricsLine.title = "First-attempt success \(success) · \(metrics.clicks) clicks · \(metrics.corrections) corrections"
    }

    private func debugLines() -> [String] {
        var l = [String(format: "fps %.1f  frame %.0f ms  face %@", fps, latencyMs, faceFound ? "yes" : "no")]
        if let f = lastFeatures {
            l.append(String(format: "raw (%.2f, %.2f) yaw %.2f pitch %.2f z %.0fcm", f.rawX, f.rawY, f.yaw, f.pitch, f.originZ))
        }
        l.append("mapping: " + (calibrator.active.isIdentity ? "uncalibrated" : fmt(calibrator.activeScore)))
        l.append(String(format: "camera %@  novelty %.2f  σ %.0f px  luma %.2f", camera.activeFormatDescription,
                        novelty, mappingSigma, lastLuma ?? .nan))
        l.append(String(format: "wink baseline L %.2f R %.2f", winks.baseline.left, winks.baseline.right))
        l.append("labels train \(calibrator.trainingCount) holdout \(calibrator.holdoutCount)")
        let s = metrics.firstAttemptSuccess.map { String(format: "%.0f", $0) } ?? "–"
        let lat = metrics.medianLatencyMs.map { String(format: "%.0f", $0) } ?? "–"
        l.append("success/100 \(s)  clicks \(metrics.clicks)  corr \(metrics.corrections)  click latency \(lat) ms")
        return l
    }

    private func flash(point: CGPoint, rect: CGRect?, color: NSColor) {
        overlay.view.flash = .init(rect: rect, point: point, color: color, until: Date().addingTimeInterval(0.7))
        overlay.view.needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in self?.overlay.view.refresh() }
    }

    private var bannerToken = 0
    private func showBanner(_ text: String, seconds: Double) {
        bannerToken += 1
        let token = bannerToken
        overlay.view.banner = text
        overlay.view.needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.bannerToken == token else { return }
            self.overlay.view.banner = nil
            self.overlay.view.needsDisplay = true
        }
    }

    private func alert(_ title: String, _ text: String) {
        Log.info("ALERT \(title): \(text)")
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: Actions

    @objc private func togglePause() {
        paused.toggle()
        showBanner(paused ? "GazeMac paused (⌥⇧P to resume)" : "GazeMac active", seconds: 1.5)
        refreshMenuChecks()
    }
    @objc private func calibrateAction() { startCalibration() }
    @objc private func quickCalibrateAction() { startCalibration(quick: true) }
    @objc private func winkSetupAction() { startWinkSetup() }
    @objc private func gazeCorrectionAction() { toggleGazeCorrection() }
    @objc private func centerAction() { toggleCenter() }

    // MARK: Wink labels

    private func addWinkLabel(_ l: LabeledEpisode) {
        winkLabels.append(l)
        // Keep every explicit label (newest 300) and the newest 300 implicit ones.
        let explicit = winkLabels.filter { $0.source == "explicit" }.suffix(300)
        let implicit = winkLabels.filter { $0.source != "explicit" }.suffix(300)
        winkLabels = (Array(explicit) + Array(implicit)).sorted { $0.time < $1.time }
    }

    /// Fired winks nobody flagged within 8 s count as real winks.
    private func promoteImplicitWinkLabels(now t: TimeInterval) {
        for i in recentEpisodes.indices where !recentEpisodes[i].labeled && recentEpisodes[i].fired != nil
            && t - recentEpisodes[i].end > 8 {
            recentEpisodes[i].labeled = true
            addWinkLabel(LabeledEpisode(episode: recentEpisodes[i].episode, truth: recentEpisodes[i].fired,
                                        source: "implicit", weight: 1))
        }
    }

    private func retuneWinks() {
        guard !tuning else { return }
        tuning = true
        let data = winkLabels, current = winks.config
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let report = WinkTuner.tune(data, current: current)
            DispatchQueue.main.async { [self] in
                tuning = false
                guard let report else { return }
                Log.info("wink retune: \(report.summary) (\(data.count) labels)")
                if report.errorsAfter < report.errorsBefore {
                    config.wink = report.config
                    winks.config = report.config
                    config.save(to: Paths.configURL)
                    showBanner("Wink thresholds updated: " + report.summary, seconds: 4)
                }
                persist()
            }
        }
    }

    // MARK: Correction center (right ⌥)

    private func toggleCenter() {
        if let c = centerPanel { c.close(); return }
        if correctionPanel != nil { endGazeCorrection(); return }
        guard calibrationWindow == nil, correction == nil, winkSetup == nil else { return }
        let now = CACurrentMediaTime()
        centerOpenedAt = now
        let window = 5.5
        let recent = recentEpisodes.filter { now - $0.end <= window }
        let lastFired = recent.last { $0.fired != nil }
        let missedL = bestMissed(.left, in: recent), missedR = bestMissed(.right, in: recent)
        let hasClick = pending != nil
        let noGaze = lastNoGaze.map { now - $0.time <= window } ?? false
        let clickAge = pending.map { String(format: "%.0f s ago", Date().timeIntervalSince($0.event.time)) } ?? ""
        let clickDesc = pending.map { p -> String in
            let t = p.event.resolution.target.map { "\($0.role.replacingOccurrences(of: "AX", with: "")) “\($0.title.prefix(24))”" } ?? "raw point"
            return "Last click \(clickAge): \(t)"
        } ?? "No click in the last \(Int(config.feedbackWindow)) s"

        func kc(_ codes: Int...) -> [UInt16] { codes.map(UInt16.init) }
        let items: [CenterItem] = [
            CenterItem(key: "L", keyCodes: kc(kVK_ANSI_L), title: "Missed LEFT wink",
                       detail: missedL.map { String(format: "closure seen: L %.2f / R %.2f", $0.episode.leftPeak, $0.episode.rightPeak) } ?? "no eye closure seen in the last 5 s",
                       enabled: missedL != nil) { [weak self] in self?.labelMissed(.left, missedL) },
            CenterItem(key: "R", keyCodes: kc(kVK_ANSI_R), title: "Missed RIGHT wink",
                       detail: missedR.map { String(format: "closure seen: L %.2f / R %.2f", $0.episode.leftPeak, $0.episode.rightPeak) } ?? "no eye closure seen in the last 5 s",
                       enabled: missedR != nil) { [weak self] in self?.labelMissed(.right, missedR) },
            CenterItem(key: "F", keyCodes: kc(kVK_ANSI_F), title: "False click: I didn't wink",
                       detail: lastFired.map { "\($0.fired!.rawValue) wink fired \(String(format: "%.1f", now - $0.end)) s ago" } ?? "no wink fired in the last 5 s",
                       enabled: lastFired != nil) { [weak self] in self?.labelFalseWink(lastFired) },
            CenterItem(key: "X", keyCodes: kc(kVK_ANSI_X), title: "Wrong click type (left ↔ right)",
                       detail: lastFired.map { "detected \($0.fired!.rawValue), I winked the other eye" } ?? "no wink fired in the last 5 s",
                       enabled: lastFired != nil) { [weak self] in self?.labelWrongSide(lastFired) },
            CenterItem(key: "E", keyCodes: kc(kVK_ANSI_E), title: "Wrong UI element clicked",
                       detail: hasClick ? "\(clickDesc) → show the element you meant" : clickDesc,
                       enabled: hasClick) { [weak self] in self?.openCorrection(precise: false) },
            CenterItem(key: "P", keyCodes: kc(kVK_ANSI_P), title: "Wrong position clicked",
                       detail: hasClick ? "→ click the exact spot you were looking at" : clickDesc,
                       enabled: hasClick) { [weak self] in self?.openCorrection(precise: true) },
            CenterItem(key: "S", keyCodes: kc(kVK_ANSI_S), title: "“No stable gaze” was wrong",
                       detail: noGaze ? (lastNoGaze?.reason ?? "") : "no such message in the last 5 s",
                       enabled: noGaze) { [weak self] in self?.relaxFixation() },
            CenterItem(key: "G", keyCodes: kc(kVK_ANSI_G, kVK_Space), title: "Gaze is off: point & click",
                       detail: "look at a spot, point at it, click (also Space)", enabled: true) { [weak self] in self?.toggleGazeCorrection() },
            CenterItem(key: "C", keyCodes: kc(kVK_ANSI_C), title: "Quick recalibration",
                       detail: "5 dots, ~10 s", enabled: estimator != nil) { [weak self] in self?.startCalibration(quick: true) },
        ]
        let panel = CorrectionCenterPanel(title: "Correction center", subtitle: clickDesc, items: items)
        panel.onClose = { [weak self] in
            guard let self else { return }
            self.centerPanel = nil
            // A click whose feedback window ran out while the center was open.
            if let p = self.pending, Date() > p.deadline, self.correction == nil { self.finalizePending() }
        }
        centerPanel = panel
        panel.present()
    }

    /// The unfired closure in `recent` that looks most like a wink of `side`.
    private func bestMissed(_ side: WinkSide, in recent: [EpisodeRecord]) -> EpisodeRecord? {
        recent.filter { $0.fired == nil }.max { a, b in
            func score(_ e: ClosureEpisode) -> Float {
                side == .left ? e.leftPeak - e.rightPeak : e.rightPeak - e.leftPeak
            }
            return score(a.episode) < score(b.episode)
        }
    }

    /// ✓ at the location the correction is about (corrected spot, original
    /// click), or where the correction center was when there's none.
    private func confirm(_ text: String, at point: CGPoint? = nil) {
        let c = ScreenGeometry.mainBounds
        overlay.view.check = (point ?? CGPoint(x: c.midX, y: c.midY), Date().addingTimeInterval(0.8))
        overlay.view.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in self?.overlay.view.refresh() }
        showBanner(text, seconds: 2)
    }

    private func markLabeled(_ r: EpisodeRecord) {
        if let i = recentEpisodes.firstIndex(where: { $0.end == r.end }) { recentEpisodes[i].labeled = true }
    }

    private func labelMissed(_ side: WinkSide, _ r: EpisodeRecord?) {
        guard let r else { return }
        markLabeled(r)
        addWinkLabel(LabeledEpisode(episode: r.episode, truth: side, source: "explicit", weight: 3))
        let mirrored = (side == .left) != (r.episode.leftPeak >= r.episode.rightPeak)
        Log.info("correction: missed \(side) wink (\(r.verdict))")
        confirm("Missed \(side) wink recorded" + (mirrored ? " · note: the other eye looked more closed" : "") + " · retuning…")
        retuneWinks()
    }

    private func labelFalseWink(_ r: EpisodeRecord?) {
        if let r {
            markLabeled(r)
            addWinkLabel(LabeledEpisode(episode: r.episode, truth: nil, source: "explicit", weight: 3))
        }
        let clickPoint = pending?.event.resolution.clickPoint
        if pending != nil {
            pending?.event.outcome.accidental = true
            finalizePending()
        }
        Log.info("correction: false wink click")
        confirm("False click recorded · retuning…", at: clickPoint)
        retuneWinks()
    }

    private func labelWrongSide(_ r: EpisodeRecord?) {
        guard let r, let fired = r.fired else { return }
        markLabeled(r)
        let truth: WinkSide = fired == .left ? .right : .left
        addWinkLabel(LabeledEpisode(episode: r.episode, truth: truth, source: "explicit", weight: 3))
        Log.info("correction: wrong side, was \(truth)")
        confirm("Recorded: that was a \(truth) wink · retuning…", at: pending?.event.resolution.clickPoint)
        retuneWinks()
    }

    private func relaxFixation() {
        guard let ng = lastNoGaze else { return }
        lastNoGaze = nil
        if ng.fewSamples {
            config.fixationWindow = min(0.5, config.fixationWindow + 0.05)
            config.fixationMinSamples = max(2, config.fixationMinSamples - 1)
        } else {
            config.fixationClusterRadius = min(260, config.fixationClusterRadius + 30)
        }
        config.save(to: Paths.configURL)
        Log.info("correction: no-stable-gaze false positive (\(ng.reason)); window \(config.fixationWindow) min \(config.fixationMinSamples) radius \(config.fixationClusterRadius)")
        confirm(String(format: "Gaze stability relaxed: window %.0f ms, ≥%d samples, radius %.0f pt",
                       config.fixationWindow * 1000, config.fixationMinSamples, config.fixationClusterRadius))
    }

    // MARK: Gaze correction mode (right ⌥)

    private func toggleGazeCorrection() {
        if correctionPanel != nil { endGazeCorrection(); return }
        guard calibrationWindow == nil, correction == nil, winkSetup == nil else { return }
        let panel = GazeCorrectionPanel()
        panel.onClick = { [weak self] p, t in
            guard let self else { return }
            self.endGazeCorrection()
            self.recordPointerLabel(target: p, at: t)
        }
        correctionPanel = panel
        panel.present()
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { DispatchQueue.main.async { self?.endGazeCorrection() } }
        }
    }

    private func endGazeCorrection() {
        correctionPanel?.orderOut(nil)
        correctionPanel = nil
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
    }
    @objc private func installUserscriptAction() {
        let r = AppController.installUserscript(config: config)
        showBanner(r, seconds: 6)
    }

    // MARK: DOM bridge

    private func startDOMBridge() {
        if config.domBridgeToken.isEmpty {
            config.domBridgeToken = (0..<4).map { _ in String(format: "%08x", UInt32.random(in: .min ... .max)) }.joined()
            config.save(to: Paths.configURL)
        }
        domBridge = DOMBridge(port: config.domBridgePort, token: config.domBridgeToken)
        let js = DOMBridge.userscript(port: config.domBridgePort, token: config.domBridgeToken)
        try? js.write(to: Paths.appSupport.appendingPathComponent("gazemac-bridge.user.js"), atomically: true, encoding: .utf8)
    }

    static let userscriptsFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/com.userscripts.macos.Userscripts-Extension/Data/Documents/scripts")

    /// Writes the userscript into the Userscripts app's scripts folder.
    static func installUserscript(config: AppConfig) -> String {
        guard !config.domBridgeToken.isEmpty else { return "Start GazeMac once first (creates the bridge token)" }
        let js = DOMBridge.userscript(port: config.domBridgePort, token: config.domBridgeToken)
        let dest = userscriptsFolder.appendingPathComponent("gazemac-bridge.user.js")
        guard FileManager.default.fileExists(atPath: userscriptsFolder.path) else {
            return "Userscripts folder not found; add \(Paths.appSupport.path)/gazemac-bridge.user.js manually"
        }
        do {
            try js.write(to: dest, atomically: true, encoding: .utf8)
            return "Installed gazemac-bridge.user.js: open the Userscripts app once so it picks it up"
        } catch {
            return "Install failed: \(error.localizedDescription)"
        }
    }

    // MARK: Recenter on pointer

    /// Gaze-correction click: the user looked at `mouse` and clicked it at
    /// host time `now`. Snaps the gaze estimate there right away (drift
    /// offset) and stores a strong training label with eye patches.
    private func recordPointerLabel(target mouse: CGPoint, at now: TimeInterval) {
        guard let fix = history.fixation(before: now, window: 0.4, guardInterval: 0.02,
                                         sigmaFloor: config.sigmaFloorPx) else {
            showBanner("No stable gaze before the click (face tracked?): right ⌥ to try again", seconds: 2)
            return
        }
        let screen = ScreenGeometry.mainBounds
        guard screen.insetBy(dx: -2, dy: -2).contains(mouse) else {
            showBanner("Click on the main display", seconds: 2)
            return
        }
        let target = CGPoint(x: (mouse.x - screen.minX) / screen.width, y: (mouse.y - screen.minY) / screen.height)
        let model = calibrator.active.predict(fix.features)
        drift = CGVector(dx: target.x - model.x, dy: target.y - model.y)
        filterX.reset(); filterY.reset()

        var label = GazeLabelEvent(kind: .pointer, screen: screen, fixation: fix,
                                   gazeHistory: history.samples(from: fix.start - 0.1, to: now),
                                   target: mouse, predicted: fix.point)
        label.appBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let ring = frameRing.filter { $0.time >= fix.start && $0.time <= fix.end }
        label.landmarks = ring.last?.landmarks?.map { $0.map(Float.init) }
        let patches = ring.compactMap(\.patch)
        let picked = stride(from: 0, to: patches.count, by: max(1, patches.count / 5)).prefix(5).map { patches[$0] }
        let excluded = config.excludedBundleIDs.contains(label.appBundleID ?? "")
        if !excluded {
            let store = self.store!
            DispatchQueue.global(qos: .utility).async {
                var l = label
                l.eyePatchFiles = picked.enumerated().compactMap { i, p in
                    ImageCoding.png(p).flatMap { try? store.writeAttachment($0, eventID: l.id, date: l.time,
                                                                             suffix: "eye\(i).png", kind: "labels") }
                }
                do { try store.save(l) } catch { Log.info("label save failed: \(error)") }
            }
            calibrator.add(MappingSample(features: fix.features, target: .point(target), weight: 1), source: .pointer)
            labelsSinceRefit += 3
            if labelsSinceRefit >= 6 { refitInBackground(reason: "recenter") }
        }
        persist()
        overlay.view.check = (mouse, Date().addingTimeInterval(0.7))
        overlay.view.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in self?.overlay.view.refresh() }
        Log.info(String(format: "gaze correction: offset %.0f pt, %d patches%@", label.offset, picked.count,
                        excluded ? " (excluded app, not saved)" : ""))
    }

    /// Logs every eye-closure episode with the detector's verdict, so a
    /// missed or spurious wink can be diagnosed from gazemac.log.
    private func logEpisode(t: Double, blocked: String?) {
        let (l, r) = winks.normalized
        // Low capture threshold so weak missed winks can still be labeled.
        if max(l, r) >= 0.18 {
            episode.append((t, l, r))
            if let blocked { episodeBlockedReason = blocked }
            return
        }
        guard !episode.isEmpty else { return }
        defer { episode = []; episodeBlockedReason = nil; promoteImplicitWinkLabels(now: t) }
        guard let e = WinkTraining.episodes(episode, start: 0.18).first else { return }
        let decision = winks.takeDecision()
        let verdict = decision ?? (episodeBlockedReason.map { "ignored: \($0)" }
            ?? String(format: "ignored: closing eye peaked %.2f (needs %.2f L / %.2f R)", e.closingPeak,
                      winks.config.closedThreshold, winks.config.closedThresholdRight))
        let fired: WinkSide? = decision?.hasPrefix("fired left") == true ? .left : decision?.hasPrefix("fired right") == true ? .right : nil
        recentEpisodes.append(EpisodeRecord(episode: e, end: t, fired: fired, verdict: verdict))
        recentEpisodes.removeAll { t - $0.end > 15 }
        // Clear blinks are implicit negatives (sampled, low weight).
        if decision?.hasPrefix("blink") == true, e.weakerPeak >= 0.35, Int.random(in: 0..<3) == 0 {
            addWinkLabel(LabeledEpisode(episode: e, truth: nil, source: "implicit", weight: 0.5))
        }
        if e.closingPeak >= 0.25 || fired != nil {
            Log.info(String(format: "eyes: L %.2f R %.2f other %.2f hold %.0f ms → %@", e.leftPeak, e.rightPeak,
                            e.otherMax, e.holdDuration * 1000, verdict))
        }
    }
    @objc private func correctAction() { openCorrection() }
    @objc private func toggleDot() {
        config.showGazeDot.toggle(); overlay.view.showDot = config.showGazeDot
        overlay.view.needsDisplay = true; config.save(to: Paths.configURL); refreshMenuChecks()
    }
    @objc private func toggleDebug() {
        overlay.view.showDebug.toggle(); overlay.view.needsDisplay = true; refreshMenuChecks()
    }
    @objc private func toggleSnap() {
        config.snapToTargets.toggle(); config.save(to: Paths.configURL); refreshMenuChecks()
    }
    @objc private func resetCalibration() {
        let a = NSAlert()
        a.messageText = "Reset personal calibration?"
        a.informativeText = "Discards the learned gaze mapping and its labels (recorded click events stay on disk)."
        a.addButton(withTitle: "Reset"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        calibrator.reset(); persist()
    }
    @objc private func openData() { NSWorkspace.shared.open(Paths.appSupport) }
    @objc private func openConfig() { NSWorkspace.shared.open(Paths.configURL) }
    @objc private func quit() { NSApp.terminate(nil) }
}
