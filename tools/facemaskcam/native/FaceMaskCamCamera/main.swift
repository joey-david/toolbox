import Foundation
import CoreMediaIO
import CoreGraphics
import ImageIO
import os.log

private let log = Logger(subsystem: "com.example.FaceMaskCam", category: "camera")

final class FrameFetcher {
    private let lock = NSLock()
    private var image: CGImage?
    private var loading = false
    private let url = URL(string: "http://127.0.0.1:4173/api/frame")!
    func current() -> CGImage? { lock.lock(); defer { lock.unlock() }; return image }
    func requestIfNeeded() {
        lock.lock(); if loading { lock.unlock(); return }; loading = true; lock.unlock()
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            var decoded: CGImage?
            if let data, let source = CGImageSourceCreateWithData(data as CFData, nil) { decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) }
            self.lock.lock(); self.image = decoded ?? self.image; self.loading = false; self.lock.unlock()
        }.resume()
    }
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    var stream: CMIOExtensionStream!
    private let fetcher = FrameFetcher()
    private let queue = DispatchQueue(label: "facemaskcam.frames", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var format: CMFormatDescription!
    init(device: CMIOExtensionDevice) {
        let dims = CMVideoDimensions(width: 1920, height: 1080)
        var desc: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA, width: dims.width, height: dims.height, extensions: nil, formatDescriptionOut: &desc)
        format = desc
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: dims.width, kCVPixelBufferHeightKey: dims.height, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
        pool = p
        super.init()
        stream = CMIOExtensionStream(localizedName: "FaceMaskCam Video", streamID: UUID(uuidString: "A3A7E59B-3F41-4DA8-9A6A-CCF1B5E1B2A4")!, direction: .source, clockType: .hostTime, source: self)
    }
    var formats: [CMIOExtensionStreamFormat] { [CMIOExtensionStreamFormat(formatDescription: format, maxFrameDuration: CMTime(value: 1, timescale: 30), minFrameDuration: CMTime(value: 1, timescale: 30), validFrameDurations: nil)] }
    var availableProperties: Set<CMIOExtensionProperty> { [] }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties { CMIOExtensionStreamProperties(dictionary: [:]) }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws {
        let t = DispatchSource.makeTimerSource(queue: queue); t.schedule(deadline: .now(), repeating: .milliseconds(33)); t.setEventHandler { [weak self] in self?.emit() }; t.resume(); timer = t
    }
    func stopStream() throws { timer?.cancel(); timer = nil }
    private func emit() {
        fetcher.requestIfNeeded(); guard let pool, let format else { return }
        var pb: CVPixelBuffer?; guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { return }
        CVPixelBufferLockBaseAddress(buffer, []); defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let image = fetcher.current() { let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height)); let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale); ctx.draw(image, in: CGRect(x: (CGFloat(width)-size.width)/2, y: (CGFloat(height)-size.height)/2, width: size.width, height: size.height)) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?; if CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample { stream.send(sample, discontinuity: [], hostTimeInNanoseconds: mach_absolute_time()) }
    }
}

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    var device: CMIOExtensionDevice!
    override init() { super.init(); device = CMIOExtensionDevice(localizedName: "FaceMaskCam", deviceID: UUID(uuidString: "B8A0D2CD-93BF-4B21-9D78-0A4D8A3E1A1F")!, legacyDeviceID: nil, source: self); let stream = StreamSource(device: device); _ = try? device.addStream(stream.stream) }
    func connected() -> Bool { true }
    var availableProperties: Set<CMIOExtensionProperty> { [] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties { CMIOExtensionDeviceProperties(dictionary: [:]) }
    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}
}

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    var provider: CMIOExtensionProvider!
    override init() { super.init(); provider = CMIOExtensionProvider(source: self, clientQueue: nil); _ = try? provider.addDevice(DeviceSource().device) }
    var availableProperties: Set<CMIOExtensionProperty> { [] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties { CMIOExtensionProviderProperties(dictionary: [:]) }
    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
}

let source = ProviderSource(); CMIOExtensionProvider.startService(provider: source.provider); CFRunLoopRun()
