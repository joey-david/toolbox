import AppKit
import CoreImage
import CoreVideo
import GazeCore

enum Paths {
    static let appSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("GazeMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static var configURL: URL { appSupport.appendingPathComponent("config.json") }
    static var dataURL: URL { appSupport.appendingPathComponent("data", isDirectory: true) }

    /// Model assets: inside the .app bundle, or ./Assets during development.
    static func asset(_ name: String) -> URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent(name)) }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(dir.appendingPathComponent("Assets").appendingPathComponent(name))
            dir = dir.deletingLastPathComponent()
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Assets").appendingPathComponent(name))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Main display geometry. Gaze is mapped to this display only.
enum ScreenGeometry {
    /// Global CoreGraphics coordinates (top-left origin), points.
    static var mainBounds: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    /// CG global (top-left) -> AppKit global (bottom-left).
    static func toAppKit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: mainBounds.height - p.y)
    }

    static func toAppKit(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: mainBounds.height - r.maxY, width: r.width, height: r.height)
    }

    static func toCG(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: mainBounds.height - p.y)
    }
}

enum ImageCoding {
    private static let ci = CIContext()

    static func png(_ buffer: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: buffer)
        return ci.pngRepresentation(of: image, format: .RGBA8,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.7) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}

enum Log {
    static let url = Paths.appSupport.appendingPathComponent("gazemac.log")
    private static let queue = DispatchQueue(label: "gazemac.log")

    static func info(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        FileHandle.standardError.write(Data(line.utf8))
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
