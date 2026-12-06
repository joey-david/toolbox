import Foundation
import CoreVideo
import Accelerate
import CMediaPipe

/// One face observation from MediaPipe: 478 normalized landmarks, the facial
/// transformation matrix, and the 52 ARKit-style blendshape scores.
public struct FaceResult: Sendable {
    public let landmarks: [[Double]]        // N x 3, normalized, top-left origin
    public let faceTransform: [[Double]]?    // 4x4 row-major
    public let blendshapes: [String: Float]

    public var blinkLeft: Float { blendshapes["eyeBlinkLeft"] ?? 0 }
    public var blinkRight: Float { blendshapes["eyeBlinkRight"] ?? 0 }
}

/// Native MediaPipe Face Landmarker (VIDEO mode) via libmediapipe.dylib.
public final class FaceLandmarker {
    public enum LandmarkerError: Error, LocalizedError {
        case libraryLoad(String, Int32)
        case create(Int32)
        case detect(Int32)
        public var errorDescription: String? {
            switch self {
            case .libraryLoad(let p, let s): return "Could not load \(p) (status \(s))"
            case .create(let s): return "FaceLandmarker create failed (status \(s))"
            case .detect(let s): return "FaceLandmarker detect failed (status \(s))"
            }
        }
    }

    private var handle: MPFaceLandmarkerHandle?
    private var rgb: UnsafeMutablePointer<UInt8>?
    private var rgbCapacity = 0
    private var lastTimestamp: Int64 = -1

    public init(dylibURL: URL, modelURL: URL, gpu: Bool = false) throws {
        let load = cmp_load_library(dylibURL.path)
        guard load == 0 else { throw LandmarkerError.libraryLoad(dylibURL.path, load) }
        cmp_set_delegate(gpu ? 1 : 0)
        var status: Int32 = 0
        let h = modelURL.path.withCString { cmp_face_landmarker_create($0, &status) }
        guard status == 0, let h else { throw LandmarkerError.create(status) }
        handle = h
    }

    deinit {
        if let handle { cmp_face_landmarker_close(handle) }
        rgb?.deallocate()
    }

    /// Detects a face. Returns nil when no face is present.
    public func detect(pixelBuffer: CVPixelBuffer, timestampMs: Int64) throws -> FaceResult? {
        guard let handle else { return nil }
        // MediaPipe VIDEO mode rejects non-increasing timestamps.
        let ts = max(timestampMs, lastTimestamp + 1)
        lastTimestamp = ts

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let needed = width * height * 3
        if needed > rgbCapacity {
            rgb?.deallocate()
            rgb = .allocate(capacity: needed)
            rgbCapacity = needed
        }
        guard let rgb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            return nil
        }
        // vImage BGRA -> RGB (the per-pixel Swift loop was MacGaze's main bottleneck).
        var src = vImage_Buffer(data: base, height: vImagePixelCount(height),
                                width: vImagePixelCount(width),
                                rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        var dst = vImage_Buffer(data: rgb, height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: width * 3)
        vImageConvert_BGRA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

        var c = MPFaceLandmarkerResult()
        let status = cmp_face_landmarker_detect_video(handle, rgb, Int32(width), Int32(height), ts, &c)
        defer { cmp_face_landmarker_free_result(&c) }
        guard status == 0, c.success != 0 else { throw LandmarkerError.detect(status) }
        let count = Int(c.landmark_count)
        guard count > 0, let lm = c.landmarks else { return nil }

        var landmarks = [[Double]]()
        landmarks.reserveCapacity(count)
        for i in 0..<count {
            landmarks.append([Double(lm[i * 3]), Double(lm[i * 3 + 1]), Double(lm[i * 3 + 2])])
        }

        var transform: [[Double]]?
        if c.has_transform != 0 {
            let flat: [Float] = withUnsafeBytes(of: c.transform) { Array($0.bindMemory(to: Float.self)) }
            var m = Array(repeating: Array(repeating: 0.0, count: 4), count: 4)
            for col in 0..<4 { for row in 0..<4 { m[row][col] = Double(flat[col * 4 + row]) } }
            transform = m
        }

        var shapes: [String: Float] = [:]
        let n = Int(c.blendshape_count)
        if n > 0 {
            let scores: [Float] = withUnsafeBytes(of: c.blendshape_scores) { Array($0.bindMemory(to: Float.self)) }
            withUnsafeBytes(of: c.blendshape_names) { raw in
                let nameLen = Int(CMP_NAME_LEN)
                for i in 0..<n {
                    let start = raw.baseAddress!.advanced(by: i * nameLen).assumingMemoryBound(to: CChar.self)
                    shapes[String(cString: start)] = scores[i]
                }
            }
        }
        return FaceResult(landmarks: landmarks, faceTransform: transform, blendshapes: shapes)
    }
}
