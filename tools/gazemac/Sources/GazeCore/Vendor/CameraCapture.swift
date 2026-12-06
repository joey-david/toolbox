import Foundation
import AVFoundation
import CoreVideo

/// Errors surfaced by `CameraCapture`.
public enum CameraCaptureError: Error, LocalizedError {
    case noCameraAvailable
    case authorizationDenied
    case authorizationRestricted
    case sessionConfigurationFailed(String)
    case notRunning

    public var errorDescription: String? {
        switch self {
        case .noCameraAvailable:           return "No camera device is available."
        case .authorizationDenied:         return "Camera access was denied. Grant permission in System Settings → Privacy & Security → Camera."
        case .authorizationRestricted:     return "Camera access is restricted by device policy."
        case .sessionConfigurationFailed(let msg): return "AVCapture session configuration failed: \(msg)"
        case .notRunning:                  return "Capture session isn't running; call start() first."
        }
    }
}

/// Wraps an `AVCaptureSession` streaming 1280×720 32BGRA frames from the
/// FaceTime HD camera.
///
/// Frames are delivered on a dedicated serial dispatch queue (never the
/// main thread) via an `AsyncStream`. The session itself runs on its own
/// queue too — all `AVCaptureSession` mutations are dispatched there to
/// avoid the well-known main-thread-deadlock pitfall.
///
/// Usage:
/// ```swift
/// let camera = CameraCapture()
/// try await camera.start()
/// for await frame in camera.frames {
///     // consume frame.pixelBuffer synchronously before next iteration
/// }
/// ```
public final class CameraCapture: @unchecked Sendable {

    /// Configuration knobs exposed for testing + later tuning.
    public struct Configuration: Sendable {
        // MacBook Air (M5) camera: 1760x1328 is the widest-FOV 4:3 mode at
        // 30 fps; it keeps the face in frame across postures and gives ~3.4x
        // the pixels of 720p for the eye crop when sitting farther back.
        public var preferredWidth: Int = 1760
        public var preferredHeight: Int = 1328
        /// Center Stage pans/zooms the image as you move, corrupting head-pose
        /// geometry: keep it off.
        public var disableCenterStage = true
        public var preferredFrameRate: Double = 30
        public var pixelFormat: OSType = kCVPixelFormatType_32BGRA

        public init() {}

        /// The dedicated session queue label (visible in CrashLogs /
        /// Instruments; keep it stable).
        public static let sessionQueueLabel = "macgaze.capture.session"
        /// The dedicated video-output callback queue label.
        public static let videoQueueLabel = "macgaze.capture.video"
    }

    public let configuration: Configuration

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: Configuration.sessionQueueLabel)
    private let videoQueue = DispatchQueue(label: Configuration.videoQueueLabel)
    private let videoOutput = AVCaptureVideoDataOutput()
    private var selectedFormat: AVCaptureDevice.Format?

    /// Description of the active capture format (for diagnostics).
    public var activeFormatDescription: String {
        guard let f = selectedFormat else { return "default" }
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return "\(d.width)x\(d.height)"
    }

    /// Exact size match if available, else the largest format not above it
    /// that supports the frame rate.
    static func bestFormat(_ device: AVCaptureDevice, width: Int, height: Int, fps: Double) -> AVCaptureDevice.Format? {
        let ok = device.formats.filter { f in
            f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= fps - 0.5 }
        }
        func dims(_ f: AVCaptureDevice.Format) -> (Int, Int) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return (Int(d.width), Int(d.height))
        }
        if let exact = ok.first(where: { dims($0) == (width, height) }) { return exact }
        return ok.filter { let d = dims($0); return d.0 <= width && d.1 <= height && d.0 >= d.1 }
            .max { dims($0).0 * dims($0).1 < dims($1).0 * dims($1).1 }
    }

    /// Last error reported synchronously from configuration. Read on the
    /// main actor; written under `sessionQueue`.
    @MainActor private static var lastConfigurationError: String?
    private let errorBox = ErrorBox()

    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        func set(_ s: String?) { lock.lock(); defer { lock.unlock() }; value = s }
        func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Continuation backing `frames`. Held in a box so the delegate
    /// (which is a separate NSObject) can yield to it.
    private let continuationBox = ContinuationBox()

    private final class ContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<CameraFrame>.Continuation?
        func set(_ c: AsyncStream<CameraFrame>.Continuation) { lock.lock(); defer { lock.unlock() }; continuation = c }
        func clear() { lock.lock(); defer { lock.unlock() }; continuation = nil }
        func yield(_ f: CameraFrame) { lock.lock(); let c = continuation; lock.unlock(); c?.yield(f) }
    }

    /// Delegate object that owns the sample-buffer callback. Lives for the
    /// lifetime of the session; never accessed cross-actor outside the
    /// video queue.
    private lazy var sampleBufferDelegate = SampleBufferDelegate(
        onSample: { [weak continuationBox] frame in
            continuationBox?.yield(frame)
        }
    )

    private final class SampleBufferDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
        let onSample: (CameraFrame) -> Void
        private var firstSampleTime: TimeInterval?

        init(onSample: @escaping (CameraFrame) -> Void) {
            self.onSample = onSample
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            // Host-clock seconds (same clock as ProcessInfo.systemUptime), so
            // camera-to-click latency can be measured end to end.
            let secs = Double(pts.value) / Double(pts.timescale)
            onSample(CameraFrame(pixelBuffer: pixelBuffer, timestampSeconds: max(0, secs)))
        }
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    deinit {
        // Synchronous teardown — safe because sessionQueue is exclusive.
        sessionQueue.sync {
            if session.isRunning { session.stopRunning() }
        }
        continuationBox.clear()
    }

    // MARK: Lifecycle

    /// Request camera permission if not yet determined. Throws on denial.
    public static func ensureAuthorized() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted { throw CameraCaptureError.authorizationDenied }
        case .denied:
            throw CameraCaptureError.authorizationDenied
        case .restricted:
            throw CameraCaptureError.authorizationRestricted
        @unknown default:
            throw CameraCaptureError.authorizationRestricted
        }
    }

    /// Configure the session and start streaming. Safe to call once.
    public func start() async throws {
        try await Self.ensureAuthorized()

        // Set up the session on its dedicated queue. Capture any thrown
        // error into `errorBox` so we can rethrow from this async API.
        errorBox.set(nil)
        sessionQueue.sync {
            do {
                try configureSessionLocked()
                if !session.isRunning { session.startRunning() }
            } catch {
                errorBox.set(error.localizedDescription)
            }
        }
        if let msg = errorBox.get() {
            throw CameraCaptureError.sessionConfigurationFailed(msg)
        }
    }

    public func stop() {
        sessionQueue.sync {
            if session.isRunning { session.stopRunning() }
        }
        continuationBox.clear()
    }

    // MARK: Frame stream

    /// Async stream of camera frames. Single-consumer by design; the consumer
    /// (MacGazeTracker's frame loop) is demand-driven, so it stays fast enough
    /// to keep up with capture and frames never accumulate.
    public var frames: AsyncStream<CameraFrame> {
        // Newest frame only: if a frame takes long, skip stale ones instead of
        // queueing them (which would add latency and exhaust the buffer pool).
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuationBox.set(continuation)
            continuation.onTermination = { [weak self] _ in
                self?.continuationBox.clear()
            }
        }
    }

    // MARK: Session configuration (sessionQueue only)

    private func configureSessionLocked() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if configuration.disableCenterStage {
            AVCaptureDevice.centerStageControlMode = .app
            AVCaptureDevice.isCenterStageEnabled = false
        }

        guard let device = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .front
        ) else {
            throw CameraCaptureError.noCameraAvailable
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CameraCaptureError.sessionConfigurationFailed("Cannot add device input")
        }
        session.addInput(input)
        selectedFormat = Self.bestFormat(device, width: configuration.preferredWidth,
                                         height: configuration.preferredHeight,
                                         fps: configuration.preferredFrameRate)

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(configuration.pixelFormat)
        ]
        guard session.canAddOutput(videoOutput) else {
            throw CameraCaptureError.sessionConfigurationFailed("Cannot add video output")
        }
        session.addOutput(videoOutput)
        videoOutput.setSampleBufferDelegate(sampleBufferDelegate, queue: videoQueue)

        // Lock format + frame rate. A fixed 30 fps keeps wink timing stable
        // in dim light (auto-exposure would otherwise drop to 15 fps).
        do {
            try device.lockForConfiguration()
            if let f = selectedFormat { device.activeFormat = f }
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(configuration.preferredFrameRate))
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(configuration.preferredFrameRate))
            device.unlockForConfiguration()
        } catch {
            // Frame-rate lock is best-effort; carry on at default fps.
        }
    }
}
