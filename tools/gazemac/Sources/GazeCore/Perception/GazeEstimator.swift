import Foundation
import CoreML
import CoreVideo

/// Features the personal mapping consumes. Everything the model "knows"
/// about one frame, minus the image itself.
public struct GazeFeatures: Codable, Sendable, Equatable {
    /// BlazeGaze raw output (roughly normalized screen coords, uncalibrated).
    public var rawX: Double
    public var rawY: Double
    /// Head orientation (radians) from the facial transformation matrix.
    public var yaw: Double
    public var pitch: Double
    /// Metric face origin (cm): lateral x, y and depth z.
    public var originX: Double
    public var originY: Double
    public var originZ: Double
    /// Mean eye-patch luminance [0,1]. Recorded to analyse and balance
    /// lighting conditions; deliberately not a mapping input.
    public var luma: Double?

    public init(rawX: Double, rawY: Double, yaw: Double = 0, pitch: Double = 0,
                originX: Double = 0, originY: Double = 0, originZ: Double = 60, luma: Double? = nil) {
        self.rawX = rawX; self.rawY = rawY; self.yaw = yaw; self.pitch = pitch
        self.originX = originX; self.originY = originY; self.originZ = originZ; self.luma = luma
    }

    /// Head-placement part of `vector` (orientation + position).
    public var poseVector: [Double] { Array(vector[2...]) }

    /// Scaled so each dimension has roughly comparable spread
    /// (raw gaze ~[0,1]; ~0.3 rad of head turn; ~10 cm of head travel).
    public var vector: [Double] {
        [rawX, rawY, yaw / 0.3, pitch / 0.3, originX / 10, originY / 10, (originZ - 60) / 15]
    }
}

/// One processed camera frame.
public struct GazeObservation: @unchecked Sendable {
    public let timestamp: TimeInterval
    public let faceFound: Bool
    public let blinkLeft: Float
    public let blinkRight: Float
    public let features: GazeFeatures?
    /// 512x128 BGRA eye patch fed to BlazeGaze (kept for training snapshots).
    public let eyePatch: CVPixelBuffer?
    public let landmarks: [[Double]]?
    public let latencyMs: Double
}

/// MediaPipe landmarks -> homography eye patch -> BlazeGaze, as in MacGaze,
/// plus blink scores for wink detection.
public final class GazeEstimator {
    private let landmarker: FaceLandmarker
    private let blazeGaze: BlazeGazeRunner
    /// Eyes this closed distort the eye patch; skip the gaze estimate.
    public var blinkGateForGaze: Float = 0.45

    public init(dylibURL: URL, faceModelURL: URL, gazeModelURL: URL, gpuLandmarks: Bool = false) throws {
        landmarker = try FaceLandmarker(dylibURL: dylibURL, modelURL: faceModelURL, gpu: gpuLandmarks)
        blazeGaze = try BlazeGazeRunner(modelURL: gazeModelURL)
    }

    public func process(pixelBuffer: CVPixelBuffer, timestamp: TimeInterval) -> GazeObservation {
        let t0 = CFAbsoluteTimeGetCurrent()
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        func done(_ face: FaceResult?, _ f: GazeFeatures?, _ patch: CVPixelBuffer?) -> GazeObservation {
            GazeObservation(timestamp: timestamp, faceFound: face != nil,
                            blinkLeft: face?.blinkLeft ?? 0, blinkRight: face?.blinkRight ?? 0,
                            features: f, eyePatch: patch, landmarks: face?.landmarks,
                            latencyMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }

        guard let face = try? landmarker.detect(pixelBuffer: pixelBuffer,
                                                timestampMs: Int64(timestamp * 1000)),
              face.landmarks.count >= 468 else { return done(nil, nil, nil) }

        if max(face.blinkLeft, face.blinkRight) > blinkGateForGaze {
            return done(face, nil, nil)
        }

        guard let patch = HomographyEyePatchExtractor.extract(
            pixelBuffer: pixelBuffer, landmarks: face.landmarks,
            frameWidth: width, frameHeight: height) else { return done(face, nil, nil) }

        // Head pose from the facial transformation matrix (MacGaze convention).
        var yaw = 0.0, pitch = 0.0
        var rotation: [[Double]]?
        var headVector: MLMultiArray?
        if let ft = face.faceTransform {
            let mPitch = asin(max(-1, min(1, -ft[2][0])))
            let mYaw = atan2(ft[2][1], ft[2][2])
            let hPitch = -mYaw, hYaw = mPitch
            yaw = hYaw; pitch = hPitch
            headVector = Self.vec([Float(cos(hPitch) * sin(hYaw)), Float(sin(hPitch)),
                                   Float(-cos(hPitch) * cos(hYaw))])
            rotation = (0..<3).map { r in (0..<3).map { ft[r][$0] } }
        }
        let origin = MetricFaceOrigin.compute(landmarks: face.landmarks, width: width,
                                              height: height, rotationR: rotation)
        guard let raw = blazeGaze.predict(eyePatch: patch, headVector: headVector,
                                          faceOrigin3D: Self.vec(origin)),
              raw.x.isFinite, raw.y.isFinite else { return done(face, nil, patch) }

        let ox = Double(origin[0]), oy = Double(origin[1]), oz = Double(origin[2])
        let features = GazeFeatures(rawX: Double(raw.x), rawY: Double(raw.y), yaw: yaw, pitch: pitch,
                                    originX: ox, originY: oy, originZ: oz, luma: Self.meanLuma(patch))
        return done(face, features, patch)
    }

    /// Mean luminance over a sparse grid of the BGRA eye patch.
    static func meanLuma(_ pb: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        var sum = 0.0, n = 0.0
        for y in stride(from: 0, to: h, by: 8) {
            for x in stride(from: 0, to: w, by: 8) {
                let o = y * row + x * 4
                sum += 0.114 * Double(base[o]) + 0.587 * Double(base[o + 1]) + 0.299 * Double(base[o + 2])
                n += 1
            }
        }
        return n > 0 ? sum / n / 255 : nil
    }

    private static func vec(_ v: [Float]) -> MLMultiArray? {
        guard v.count == 3, let a = try? MLMultiArray(shape: [1, 3], dataType: .float32) else { return nil }
        for i in 0..<3 { a[i] = NSNumber(value: v[i]) }
        return a
    }
}
