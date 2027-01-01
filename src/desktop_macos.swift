import CoreImage
import Dispatch
import Foundation
import VideoToolbox

struct VideoHistory {
    enum Plan { case key, delta, idle }

    private var previous: UInt64?
    private var repeated = false
    private var nextKey: DispatchTime?

    func plan(_ generation: UInt64, force: Bool, now: DispatchTime) -> Plan {
        guard !force, let nextKey, now < nextKey else { return .key }
        return repeated && previous == generation ? .idle : .delta
    }

    mutating func sent(_ generation: UInt64, key: Bool, now: DispatchTime) {
        if key { nextKey = now + .seconds(2) }
        // A trailing delta makes loss of the final change detectable before idle.
        repeated = !key && previous == generation
        previous = generation
    }
}

// One way to encode the pictures, fixed once its first keyframe came out.
final class VideoEncoder {
    struct Kind { let codec: UInt8, hardware: Bool }
    static let jpeg: UInt8 = 1, h264: UInt8 = 2, hevc: UInt8 = 3

    let kind: Kind
    private var codec: UInt8 { kind.codec }
    private var session: VTCompressionSession?
    private var fps: Int
    private let quality: Double
    private let output = DispatchSemaphore(value: 0)
    private var result: [UInt8]?

    // Adapting goes on to another codec and then to JPEG, which needs no encoder.
    static func kinds(_ codec: UInt8, adapt: Bool) -> [Kind] {
        if codec == jpeg { return [Kind(codec: jpeg, hardware: false)] }
        let codecs = ([codec] + (adapt ? [h264, hevc].filter { $0 != codec } : [])).filter { $0 <= hevc }
        return codecs.flatMap { [Kind(codec: $0, hardware: true), Kind(codec: $0, hardware: false)] } +
               (adapt ? [Kind(codec: jpeg, hardware: false)] : [])
    }

    // The first of them that turns this picture into a keyframe.
    static func open(_ kinds: [Kind], fps: Int, kbps: Int, quality: Int, image: CVPixelBuffer) -> (VideoEncoder, [UInt8])? {
        for kind in kinds {
            if let encoder = VideoEncoder(kind, fps: fps, kbps: kbps, quality: quality, width: CVPixelBufferGetWidth(image),
                                          height: CVPixelBufferGetHeight(image)),
               let frame = encoder.encode(image, key: true) { return (encoder, frame) }
        }
        return nil
    }

    init?(_ kind: Kind, fps: Int, kbps: Int, quality: Int, width: Int, height: Int) {
        self.kind = kind
        self.fps = fps
        self.quality = Double(quality) / 100
        if kind.codec == Self.jpeg { return }
        let spec = [kind.hardware ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder :
                        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kind.hardware] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kind.codec == Self.h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { ref, _, status, _, sample in
                guard let ref else { return }
                let encoder = Unmanaged<VideoEncoder>.fromOpaque(ref).takeUnretainedValue()
                defer { encoder.output.signal() }
                if status == noErr, let sample { encoder.result = encoder.annexB(sample) }
            }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &session)
        guard status == noErr, let session,
              VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                                   value: kCFBooleanFalse) == noErr,
              setRate(fps: fps, kbps: kbps) else { return nil }
        // Not every encoder knows this one.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { return nil }
    }

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    func setRate(fps: Int, kbps: Int) -> Bool {
        self.fps = fps
        guard let session else { return true }
        return VTSessionSetProperties(session, propertyDictionary: [
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 2 * fps,
            kVTCompressionPropertyKey_AverageBitRate: kbps * 1000,
        ] as CFDictionary) == noErr
    }

    // Codec, whether it is a keyframe, and the picture. Nil when the encoder failed.
    func encode(_ image: CVPixelBuffer, key: Bool) -> [UInt8]? {
        guard let session else {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let data = Self.context.jpegRepresentation(of: CIImage(cvPixelBuffer: image), colorSpace: space, options: [
                      CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]),
                  data.count <= 4 * 1024 * 1024 else { return nil }
            return [codec, 1] + data
        }
        // A frame counter divided by a changing frame rate can move backwards.
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        result = nil
        guard VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: pts,
                  duration: CMTime(value: 1, timescale: Int32(fps)),
                  frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: key] as CFDictionary,
                  sourceFrameRefcon: nil, infoFlagsOut: nil) == noErr,
              VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts) == noErr,
              output.wait(timeout: .now() + 3) == .success, let result, !key || result[1] == 1 else { return nil }
        return result
    }

    private static let context = CIContext()

    private func annexB(_ sample: CMSampleBuffer) -> [UInt8]? {
        guard let format = sample.formatDescription, let block = sample.dataBuffer else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]]
        let key = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        let prefix: [UInt8] = [0, 0, 0, 1]
        var bytes: [UInt8] = [codec, key ? 1 : 0]
        var lengthSize: Int32 = 0
        var count = 0, index = 0
        repeat {
            var pointer: UnsafePointer<UInt8>?
            var length = 0
            let status = codec == 2 ?
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length, parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: &lengthSize) :
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &length, parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: &lengthSize)
            guard status == noErr, let pointer, (1...4).contains(lengthSize) else { return nil }
            if key {
                bytes += prefix
                bytes.append(contentsOf: UnsafeBufferPointer(start: pointer, count: length))
            }
            index += 1
        } while key && index < count
        let size = CMBlockBufferGetDataLength(block)
        guard size > 0, size <= 4 * 1024 * 1024 else { return nil }
        var raw = [UInt8](repeating: 0, count: size)
        guard raw.withUnsafeMutableBytes({ dest in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: dest.baseAddress!)
        }) == noErr else { return nil }
        var pos = 0
        while pos < size {
            guard size - pos >= Int(lengthSize) else { return nil }
            var length = 0
            for _ in 0..<Int(lengthSize) { length = length * 256 + Int(raw[pos]); pos += 1 }
            guard length > 0, length <= size - pos else { return nil }
            bytes += prefix
            bytes += raw[pos..<(pos + length)]
            pos += length
        }
        return bytes.count <= 4 * 1024 * 1024 + 2 ? bytes : nil
    }
}

#if !ECO_VIDEO_TEST
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Darwin
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// Desktop protocol v2; constants come from desktop_ipc.h and the math matches desktop_wire.
private let protocolVersion = UInt8(DESKTOP_VERSION)
private let requestMax = Int(DESKTOP_REQUEST_MAX)
private let errorMax = Int(DESKTOP_ERROR_MAX)
private let dimMax = Int(DESKTOP_DIM_MAX)
private let monitorsMax = Int(DESKTOP_MONITORS_MAX)
private let dragSteps = Int(DESKTOP_DRAG_STEPS)

private struct DesktopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let invalid = DesktopError("invalid desktop helper request")
    static let inputUnavailable = DesktopError("could not create a desktop input event")
    static let screenPermission = DesktopError("enable Screen Recording for the desktop helper")
    static let inputPermission = DesktopError("enable Accessibility for the desktop helper")
    static let ownWindow = DesktopError("Eco's own windows take no remote input")
    static let ownerBusy = DesktopError("the mouse of that computer is in use")
    static let layoutChanged = DesktopError("desktop layout changed; capture again")
}

private enum Action: UInt8 {
    case capture = 1, info, move, mouseDown, mouseUp, click, drag, scroll, type, key, clipboardGet, clipboardSet
    case video, control, keyDown, keyUp, release
}

private func get16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
private func get32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}
private func put16(_ out: inout [UInt8], _ value: Int) {
    out.append(UInt8(value & 0xff))
    out.append(UInt8((value >> 8) & 0xff))
}
private func put32(_ out: inout [UInt8], _ value: UInt32) {
    for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8((value >> UInt32(shift)) & 0xff)) }
}

// AppKit and Text Input Sources run on the main thread, which only serves the main queue.
private func onMain(_ body: () -> Void) {
    if Thread.isMainThread { body() } else { DispatchQueue.main.sync(execute: body) }
}

// Hands a result from a Swift task back to the GCD worker waiting for it.
private final class ResultBox: @unchecked Sendable {
    var value: Result<[UInt8], Error> = .failure(DesktopError("desktop helper failed"))
}

private func fit(_ width: Int, _ height: Int, _ maxDim: Int) -> (Int, Int) {
    let longest = max(width, height)
    if maxDim == 0 || longest <= maxDim { return (width, height) }
    return (max(1, (width * maxDim + longest / 2) / longest), max(1, (height * maxDim + longest / 2) / longest))
}
private func imageToPixel(_ value: Int, _ image: Int, _ pixel: Int) -> Int { ((2 * value + 1) * pixel) / (2 * image) }

private struct Monitor {
    var id = 0
    var primary = false
    let display: CGDirectDisplayID
    let pixelWidth: Int, pixelHeight: Int
    let x: Int, y: Int, width: Int, height: Int
    let name: String

    // Global CG points of the center of an image pixel.
    func point(x ix: Int, y iy: Int, maxDim: Int) throws -> CGPoint {
        let (w, h) = fit(pixelWidth, pixelHeight, maxDim)
        guard ix >= 0, iy >= 0, ix < w, iy < h else {
            throw DesktopError("point \(ix),\(iy) is outside the \(w)x\(h) image")
        }
        let px = imageToPixel(ix, w, pixelWidth), py = imageToPixel(iy, h, pixelHeight)
        return CGPoint(x: Double(x) + (Double(px) + 0.5) * Double(width) / Double(pixelWidth),
                       y: Double(y) + (Double(py) + 0.5) * Double(height) / Double(pixelHeight))
    }
}

private struct Layout {
    var monitors: [Monitor] = []
    var serial: UInt32 = 0

    static func current() throws -> Layout {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: monitorsMax)
        guard CGGetActiveDisplayList(UInt32(monitorsMax), &ids, &count) == .success, count > 0 else {
            throw DesktopError("no desktop monitor found")
        }
        var names: [CGDirectDisplayID: String] = [:]
        onMain {
            for screen in NSScreen.screens {
                if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    names[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
                }
            }
        }
        var monitors: [Monitor] = []
        let main = CGMainDisplayID()
        for id in ids.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            guard let mode = CGDisplayCopyDisplayMode(id) else { continue }
            let width = Int(bounds.width.rounded()), height = Int(bounds.height.rounded())
            guard width >= 1, height >= 1, width <= 65535, height <= 65535,
                  mode.pixelWidth >= 1, mode.pixelHeight >= 1,
                  mode.pixelWidth <= dimMax, mode.pixelHeight <= dimMax else { continue }
            var monitor = Monitor(display: id, pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
                                  x: Int(bounds.minX.rounded()), y: Int(bounds.minY.rounded()),
                                  width: width, height: height, name: names[id] ?? "Display \(id)")
            monitor.primary = id == main
            monitors.append(monitor)
        }
        guard !monitors.isEmpty else { throw DesktopError("no desktop monitor found") }
        monitors.sort { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        if !monitors.contains(where: { $0.primary }) { monitors[0].primary = true }
        var hash: UInt32 = 2166136261
        for i in monitors.indices {
            monitors[i].id = i + 1
            var record: [UInt8] = [UInt8(i + 1), monitors[i].primary ? 1 : 0]
            put16(&record, monitors[i].pixelWidth)
            put16(&record, monitors[i].pixelHeight)
            put32(&record, UInt32(bitPattern: Int32(monitors[i].x)))
            put32(&record, UInt32(bitPattern: Int32(monitors[i].y)))
            put16(&record, monitors[i].width)
            put16(&record, monitors[i].height)
            for byte in record {
                hash ^= UInt32(byte)
                hash = hash &* 16777619
            }
        }
        return Layout(monitors: monitors, serial: hash == 0 ? 1 : hash)
    }

    func monitor(_ id: Int) throws -> Monitor {
        if id == 0, let primary = monitors.first(where: { $0.primary }) { return primary }
        guard id >= 1, id <= monitors.count else { throw DesktopError("no such desktop monitor; see desktop info") }
        return monitors[id - 1]
    }

    func encodeInfo(remote: CGPoint?) -> [UInt8] {
        var pointerMonitor = 0, pointerX = 0, pointerY = 0
        if let location = remote ?? CGEvent(source: nil)?.location {
            for monitor in monitors {
                let dx = Double(location.x) - Double(monitor.x), dy = Double(location.y) - Double(monitor.y)
                if dx >= 0, dy >= 0, dx < Double(monitor.width), dy < Double(monitor.height) {
                    pointerMonitor = monitor.id
                    pointerX = min(monitor.pixelWidth - 1, Int(dx * Double(monitor.pixelWidth) / Double(monitor.width)))
                    pointerY = min(monitor.pixelHeight - 1, Int(dy * Double(monitor.pixelHeight) / Double(monitor.height)))
                    break
                }
            }
        }
        var out: [UInt8] = []
        put32(&out, serial)
        out += [1, UInt8(monitors.count), UInt8(pointerMonitor), 0]
        put16(&out, pointerX)
        put16(&out, pointerY)
        for monitor in monitors {
            out += [UInt8(monitor.id), monitor.primary ? 1 : 0]
            put16(&out, monitor.pixelWidth)
            put16(&out, monitor.pixelHeight)
            put32(&out, UInt32(bitPattern: Int32(monitor.x)))
            put32(&out, UInt32(bitPattern: Int32(monitor.y)))
            put16(&out, monitor.width)
            put16(&out, monitor.height)
            var name = Array(monitor.name.utf8)
            if name.count > Int(DESKTOP_NAME_MAX) {
                var end = Int(DESKTOP_NAME_MAX)
                while end > 0 && name[end] & 0xc0 == 0x80 { end -= 1 }
                name = Array(name[0..<end])
            }
            out.append(UInt8(name.count))
            out += name
        }
        return out
    }
}

// ScreenCaptureKit may stop producing samples while the screen is idle. Keep the latest
// complete surface so the peer can still request a new IDR, including on a static desktop.
private final class VideoFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var settings: SCStreamConfiguration?
    private var encoder: VideoEncoder?
    private var config: [UInt8] = []
    private let lock = NSCondition()
    private var latest: CVPixelBuffer?
    private var generation: UInt64 = 0
    private var history = VideoHistory()
    private var stopped = false

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        stopped = true
        lock.broadcast()
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let image = sampleBuffer.imageBuffer,
              let items = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = items.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        lock.lock()
        latest = image
        // Only complete samples advance the image, including composited cursor updates.
        generation &+= 1
        lock.signal()
        lock.unlock()
    }

    func close() {
        if let stream { stream.stopCapture(completionHandler: nil) }
        stream = nil
        encoder = nil
    }

    private func start(_ r: [UInt8]) async throws {
        guard CGPreflightScreenCaptureAccess() else { throw DesktopError.screenPermission }
        let monitor = try Layout.current().monitor(Int(r[6]))
        let (iw, ih) = fit(monitor.pixelWidth, monitor.pixelHeight, get16(r, 2))
        let w = iw & ~1, h = ih & ~1
        guard w >= 16, h >= 16 else { throw DesktopError.invalid }
        let pointer = Overlay.shared.id()
        let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = available.displays.first(where: { $0.displayID == monitor.display }) else {
            throw DesktopError.layoutChanged
        }
        let filter = SCContentFilter(display: display, excludingWindows: available.windows.filter { $0.windowID == pointer })
        let settings = SCStreamConfiguration()
        settings.width = w
        settings.height = h
        settings.showsCursor = r[7] != 0
        settings.minimumFrameInterval = CMTime(value: 1, timescale: Int32(r[5]))
        settings.queueDepth = 3
        settings.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let capture = SCStream(filter: filter, configuration: settings, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "eco.frames"))
        stream = capture
        try await capture.startCapture()
        self.settings = settings
        config = Array(r.prefix(12))
    }

    private func updateRate(_ r: [UInt8]) async throws {
        guard let stream, let settings, config.count == 12,
              r[0..<5].elementsEqual(config[0..<5]),
              r[6..<8].elementsEqual(config[6..<8]) else { throw DesktopError.invalid }
        let fps = Int(r[5])
        settings.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        try await stream.updateConfiguration(settings)
        // One that cannot change its rate is replaced by the next frame.
        if let encoder, !encoder.setRate(fps: fps, kbps: Int(get32(r, 8))) { self.encoder = nil }
        config = Array(r.prefix(12))
        history = VideoHistory()
    }

    func frame(_ r: [UInt8]) throws -> [UInt8] {
        guard r.count == 14, get16(r, 2) <= dimMax, (1...5).contains(r[4]), (1...60).contains(r[5]),
              Int(r[6]) <= monitorsMax, r[7] <= 1, (100...200000).contains(get32(r, 8)), r[12] <= 3,
              (1...100).contains(r[13]) else { throw DesktopError.invalid }
        if !config.elementsEqual(r.prefix(12)) {
            let ready = DispatchSemaphore(value: 0)
            let box = ResultBox()
            Task.detached {
                defer { ready.signal() }
                do {
                    if self.stream == nil { try await self.start(r) }
                    else { try await self.updateRate(r) }
                    box.value = .success([])
                }
                catch { box.value = .failure(error) }
            }
            ready.wait()
            _ = try box.value.get()
        }
        lock.lock()
        let deadline = Date(timeIntervalSinceNow: 3)
        while latest == nil && !stopped && lock.wait(until: deadline) {}
        let image = stopped ? nil : latest
        let captured = generation
        lock.unlock()
        guard let image else { throw DesktopError("the screen sends no picture") }
        let now = DispatchTime.now()
        let plan = history.plan(captured, force: r[12] & 1 != 0, now: now)
        if plan == .idle { return [] }
        var result = encoder?.encode(image, key: plan == .key)
        if result == nil {
            history = VideoHistory()
            guard let (opened, first) = VideoEncoder.open(VideoEncoder.kinds(r[4], adapt: r[12] & 2 != 0),
                fps: Int(r[5]), kbps: Int(get32(r, 8)), quality: Int(r[13]), image: image) else {
                encoder = nil
                throw DesktopError("no encoder for this codec and size; try --codec mjpeg")
            }
            (encoder, result) = (opened, first)
        }
        guard let result else { throw DesktopError.invalid }
        history.sent(captured, key: result[1] == 1, now: now)
        return result
    }
}

private actor Screen {
    private var cachedDisplay: CGDirectDisplayID?
    private var cachedBounds: CGRect?
    private var cachedFilter: SCContentFilter?

    func capture(_ request: [UInt8]) async throws -> [UInt8] {
        guard request.count == Int(DESKTOP_CAPTURE_SIZE) else { throw DesktopError.invalid }
        let maxDim = get16(request, 2), format = request[4], quality = Int(request[5])
        let monitorID = Int(request[6]), flags = request[7], maxBytes = Int(get32(request, 8))
        guard maxDim <= dimMax, format == 1 || format == 2, (1...100).contains(quality), monitorID <= monitorsMax,
              flags & ~1 == 0, (1...Int(DESKTOP_CAPTURE_MAX)).contains(maxBytes) else {
            throw DesktopError.invalid
        }
        guard CGPreflightScreenCaptureAccess() else { throw DesktopError.screenPermission }
        let layout = try Layout.current()
        let monitor = try layout.monitor(monitorID)
        let (width, height) = fit(monitor.pixelWidth, monitor.pixelHeight, maxDim)
        let image: CGImage
        do {
            image = try await grab(monitor, width: width, height: height, cursor: flags & 1 != 0)
        } catch {
            // The WindowServer can invalidate filters when the display configuration changes.
            cachedFilter = nil
            throw error
        }
        let encoded = try encode(image, png: format == 2, quality: quality, maxBytes: maxBytes)
        var out: [UInt8] = []
        put32(&out, layout.serial)
        out += [UInt8(monitor.id), format]
        put16(&out, maxDim)
        put16(&out, monitor.pixelWidth)
        put16(&out, monitor.pixelHeight)
        put16(&out, width)
        put16(&out, height)
        put32(&out, UInt32(bitPattern: Int32(monitor.x)))
        put32(&out, UInt32(bitPattern: Int32(monitor.y)))
        put16(&out, monitor.width)
        put16(&out, monitor.height)
        return out + encoded
    }

    private func grab(_ monitor: Monitor, width: Int, height: Int, cursor: Bool) async throws -> CGImage {
        let bounds = CGDisplayBounds(monitor.display)
        let filter: SCContentFilter
        if cachedDisplay == monitor.display, cachedBounds == bounds, let cachedFilter {
            filter = cachedFilter
        } else {
            let pointer = Overlay.shared.id()
            let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = available.displays.first(where: { $0.displayID == monitor.display }) else {
                throw DesktopError("the display is unavailable")
            }
            filter = SCContentFilter(display: display, excludingWindows: available.windows.filter { $0.windowID == pointer })
            cachedDisplay = monitor.display
            cachedBounds = bounds
            cachedFilter = filter
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = cursor
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        if image.width == width, image.height == height { return image }
        // Keep the image exactly the size that input coordinates refer to.
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw DesktopError("cannot scale the desktop image")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { throw DesktopError("cannot scale the desktop image") }
        return scaled
    }

    private func encode(_ image: CGImage, png: Bool, quality: Int, maxBytes: Int) throws -> [UInt8] {
        let qualities = png ? [quality] : [quality, max(1, quality * 6 / 10), max(1, quality * 3 / 10)]
        for step in qualities {
            let output = NSMutableData()
            let type = (png ? UTType.png : UTType.jpeg).identifier as CFString
            guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { continue }
            let settings = [kCGImageDestinationLossyCompressionQuality: Double(step) / 100] as CFDictionary
            CGImageDestinationAddImage(destination, image, png ? nil : settings)
            if CGImageDestinationFinalize(destination), output.length <= maxBytes {
                return [UInt8](output as Data)
            }
        }
        throw DesktopError("image exceeds \(maxBytes) bytes; lower --max-dim or --quality")
    }
}

// Virtual key codes of the named keys in desktop_wire's order; nil keys do not exist on a Mac.
// Insert is Help, Num_Lock is Clear, and Print, Scroll_Lock and Pause are F13, F14 and F15.
private let namedKeys: [UInt16?] = [
    nil, 0x24, 0x35, 0x30, 0x31, 0x33, 0x75, 0x72, 0x73, 0x77, 0x74, 0x79,
    0x7B, 0x7C, 0x7E, 0x7D,
    0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,
    0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A, nil, nil, nil, nil,
    0x39, 0x47, 0x6B, 0x69, 0x71, 0x6E, 0x38, 0x3B, 0x3A, 0x37,
    0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C,
    0x41, 0x45, 0x4E, 0x43, 0x4B, 0x4C, 0x51,
]

// US ANSI positions, used when the current layout cannot be read.
private let usANSI: [Character: UInt16] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08,
    "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12,
    "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B,
    "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25,
    "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E,
    ".": 0x2F, "`": 0x32, " ": 0x31,
]

private struct ResolvedKey {
    let code: UInt16
    let shift: Bool
}

// Character to key code for the current input source, rebuilt when the source changes.
private final class KeyboardLayout: @unchecked Sendable {
    private var sourceID = ""
    private var table: [UInt32: ResolvedKey] = [:]

    func resolve(_ scalar: UInt32) -> ResolvedKey? {
        // Text Input Sources must be read on the main thread.
        onMain { refresh() }
        if let key = table[scalar] { return key }
        if let char = Unicode.Scalar(scalar), let code = usANSI[Character(char)] { return ResolvedKey(code: code, shift: false) }
        return nil
    }

    private func refresh() {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        var id = ""
        if let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        }
        if id == sourceID && !table.isEmpty { return }
        sourceID = id
        table = [:]
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())
        for shift in [false, true] {
            let modifiers = shift ? UInt32((shiftKey >> 8) & 0xff) : 0
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modifiers, keyboardType,
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, chars.count,
                                            &length, &chars)
                guard status == noErr, length == 1 else { continue }
                let scalar = UInt32(chars[0])
                if table[scalar] == nil { table[scalar] = ResolvedKey(code: UInt16(code), shift: shift) }
            }
        }
    }
}

private let modifierCodes: [(UInt8, UInt16, CGEventFlags)] = [
    (1, 0x38, .maskShift), (2, 0x3B, .maskControl), (4, 0x3A, .maskAlternate), (8, 0x37, .maskCommand),
]

private func flags(_ mods: UInt8) -> CGEventFlags {
    var result: CGEventFlags = []
    for (bit, _, flag) in modifierCodes where mods & bit != 0 { result.insert(flag) }
    return result
}

// The arrow and name of the remote pointer. macOS 15 ignores sharingType, so captures leave the window
// out by its number, which exists before the first capture and never changes. Main thread only.
private final class Overlay: @unchecked Sendable {
    static let shared = Overlay()
    private var window: NSWindow?
    private var drawn: (name: String, scale: Double)?

    private func open() -> NSWindow {
        if let window { return window }
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.sharingType = .none
        window.level = NSWindow.Level(Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView?.wantsLayer = true
        self.window = window
        return window
    }

    var number: Int { window?.windowNumber ?? 0 }

    // Ask before listing the windows: the list only has those that exist by then.
    func id() -> CGWindowID {
        var id = 0
        onMain { id = open().windowNumber }
        return CGWindowID(max(0, id))
    }

    static func picture(_ name: String, scale: Double) -> CGImage? {
        var pixels = [UInt32](repeating: 0, count: Int(ECO_POINTER_PIXELS))
        var width: Int32 = 0, height: Int32 = 0
        guard eco_pointer_draw(name, 1, scale, &pixels, Int32(pixels.count), &width, &height) != 0,
              let data = CGDataProvider(data: Data(bytes: pixels, count: Int(width * height) * 4) as CFData) else { return nil }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Int(width) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: info), provider: data, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    func show(_ name: String, at point: CGPoint) {
        let window = open()
        let top = CGDisplayBounds(CGMainDisplayID()).height
        let spot = NSPoint(x: point.x, y: top - point.y)
        let scale = Double(NSScreen.screens.first { NSMouseInRect(spot, $0.frame, false) }?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if drawn?.name != name || drawn?.scale != scale {
            guard let image = Overlay.picture(name, scale: scale) else { return CATransaction.commit() }
            window.setContentSize(NSSize(width: Double(image.width) / scale, height: Double(image.height) / scale))
            window.contentView?.layer?.contentsScale = scale
            window.contentView?.layer?.contents = image
            drawn = (name, scale)
        }
        let tip = Double(ECO_POINTER_TIP)
        window.setFrameTopLeftPoint(NSPoint(x: ((point.x - tip) * scale).rounded() / scale,
                                            y: ((spot.y + tip) * scale).rounded() / scale))
        CATransaction.commit()
        window.orderFrontRegardless()
    }

    func hide() { window?.orderOut(nil) }
}

// Eco's windows belong to the eco-tray beside this helper.
private func isTray(_ pid: pid_t) -> Bool {
    func path(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }
    let own = path(getpid()) as NSString
    return own.length > 0 && path(pid) == own.deletingLastPathComponent + "/eco-tray"
}

// The keyboard can be with a panel of a program that is not the active one, so ask for both.
private func trayHasFocus() -> Bool {
    var active: pid_t?
    onMain { active = NSWorkspace.shared.frontmostApplication?.processIdentifier }
    if let active, isTray(active) { return true }
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.1)
    var focused: CFTypeRef?
    var pid: pid_t = 0
    guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &focused) == .success,
          let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
          AXUIElementGetPid(focused as! AXUIElement, &pid) == .success else { return false }
    return isTray(pid)
}

// The pointer of whoever controls this Mac. macOS has one real pointer: desktop_pointer.c says when to
// borrow it. Posting to the program under the point instead would leave it alone, but background
// programs may ignore such clicks, and menus and drags follow the real pointer. Input queue only.
private final class RemotePointer: @unchecked Sendable {
    private var state = EcoPointer()
    private var steps = [EcoPointerStep](repeating: EcoPointerStep(), count: Int(ECO_POINTER_STEPS))
    private let queue: DispatchQueue
    private let timer: DispatchSourceTimer
    private let source: CGEventSource?
    private var home = CGPoint.zero, placed = CGPoint.zero
    private var returned = DispatchTime(uptimeNanoseconds: 1)
    private var pressed: Int32?
    private var mods: UInt8 = 0
    private var controllers: [(id: ObjectIdentifier, name: String)] = []
    private var used = DispatchTime(uptimeNanoseconds: 1)

    init(queue: DispatchQueue) {
        self.queue = queue
        timer = DispatchSource.makeTimerSource(queue: queue)
        // A state of its own keeps these buttons out of what the hardware reports.
        source = CGEventSource(stateID: .privateState)
        // The owner's mouse keeps working right after a posted event.
        source?.localEventsSuppressionInterval = 0
        timer.setEventHandler { [weak self] in try? self?.run { eco_pointer_tick(&$0, $1, $2, &$3) } }
        timer.activate()
    }

    var location: CGPoint? { state.placed != 0 ? CGPoint(x: state.x, y: state.y) : nil }

    private func seen() -> Int32 {
        var result = 0
        if state.held == 0 {
            for button in [CGMouseButton.left, .right, .center]
                where CGEventSource.buttonState(.hidSystemState, button: button) { result |= ECO_OWNER_HOLDS }
        }
        var x = 0.0, y = 0.0
        eco_pointer_target(&state, &x, &y)
        var window = 0
        onMain {
            let point = NSPoint(x: x, y: CGDisplayBounds(CGMainDisplayID()).height - y)
            window = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: Overlay.shared.number)
        }
        if window > 0, let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window)) as? [[CFString: Any]],
           let pid = info.first?[kCGWindowOwnerPID] as? pid_t, isTray(pid) { result |= ECO_OWN_WINDOW }
        return Int32(result)
    }

    private var waiting: Bool { state.pressed != 0 || state.clicks != 0 }

    // Only a press or a scroll asks what is under the pointer.
    private func run(look: Bool = false, _ call: (inout EcoPointer, Int32, Int64, inout [EcoPointerStep]) -> Int32) throws {
        let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let count = call(&state, look || waiting ? seen() : 0, now, &steps)
        defer {
            let wait = eco_pointer_wait(&state, now)
            timer.schedule(deadline: wait < 0 ? .distantFuture : .now() + .milliseconds(Int(wait)))
        }
        for step in steps.prefix(Int(count)) { try perform(step) }
    }

    private func perform(_ step: EcoPointerStep) throws {
        let point = CGPoint(x: step.x, y: step.y)
        switch Int(step.kind) {
        case ECO_POINTER_TAKE:
            // The pointer may still be on its way back.
            if DispatchTime.now() > returned + .milliseconds(50) { home = CGEvent(source: nil)?.location ?? home }
        case ECO_POINTER_MOVE:
            try move(to: point)
            placed = point
        case ECO_POINTER_DOWN, ECO_POINTER_UP:
            let down = Int(step.kind) == ECO_POINTER_DOWN
            let types: [(CGEventType, CGEventType, CGMouseButton)] = [
                (.leftMouseDown, .leftMouseUp, .left), (.rightMouseDown, .rightMouseUp, .right),
                (.otherMouseDown, .otherMouseUp, .center),
            ]
            let (downType, upType, button) = types[Int(step.button)]
            let event = CGEvent(mouseEventSource: source, mouseType: down ? downType : upType,
                                mouseCursorPosition: point, mouseButton: button)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(step.count))
            try post(event)
            pressed = down ? step.button : nil
        case ECO_POINTER_SCROLL:
            try post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(-step.y),
                             wheel2: Int32(-step.x), wheel3: 0))
        case ECO_POINTER_GIVE_BACK:
            // With what the owner moved meanwhile, unless the pointer never got here.
            if let now = CGEvent(source: nil)?.location, hypot(now.x - home.x, now.y - home.y) >= 1 {
                home.x += now.x - placed.x
                home.y += now.y - placed.y
            }
            // An event, not a warp: it stays behind the click in the same queue.
            try move(to: home)
            returned = .now()
        default: break
        }
    }

    private func move(to point: CGPoint) throws {
        let drags: [(CGEventType, CGMouseButton)] = [(.leftMouseDragged, .left), (.rightMouseDragged, .right),
                                                      (.otherMouseDragged, .center)]
        let (type, button) = pressed.map { drags[Int($0)] } ?? (.mouseMoved, .left)
        try post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button))
    }

    private func post(_ event: CGEvent?) throws {
        guard let event else { throw DesktopError.inputUnavailable }
        event.flags = flags(mods)
        event.post(tap: .cghidEventTap)
    }

    // Shows the pointer now, and takes it away some time after the last single command.
    func touch() {
        used = .now()
        let point = CGPoint(x: state.x, y: state.y), name = controllers.last?.name ?? ""
        DispatchQueue.main.async { Overlay.shared.show(name, at: point) }
        if controllers.isEmpty { queue.asyncAfter(deadline: .now() + 3) { self.rest() } }
    }

    private func rest() {
        guard controllers.isEmpty, DispatchTime.now() >= used + 3 else { return }
        // A button that a single command pressed does not stay down for good.
        if state.held != 0, DispatchTime.now() >= used + 30 { release() }
        if state.held != 0 { queue.asyncAfter(deadline: .now() + 1) { self.rest() } }
        else { DispatchQueue.main.async { Overlay.shared.hide() } }
    }

    func attach(_ input: Input, name: String) { controllers.append((ObjectIdentifier(input), name)) }
    func detach(_ input: Input) {
        controllers.removeAll { $0.id == ObjectIdentifier(input) }
        guard controllers.isEmpty else { return }
        if state.held != 0 { queue.asyncAfter(deadline: .now() + 3) { self.rest() } }
        DispatchQueue.main.async { Overlay.shared.hide() }
    }

    func start() {
        guard state.placed == 0, let now = CGEvent(source: nil)?.location else { return }
        (state.x, state.y, state.placed) = (now.x, now.y, 1)
    }
    func move(to point: CGPoint, mods: UInt8) throws {
        if !waiting { self.mods = mods }
        try run { eco_pointer_move(&$0, point.x, point.y, $1, $2, &$3) }
    }
    func button(_ button: UInt8, down: Bool, mods: UInt8) throws {
        self.mods = mods
        try run(look: true) { eco_pointer_button(&$0, Int32(button), down ? 1 : 0, $1, $2, &$3) }
    }
    func scroll(_ dx: Int, _ dy: Int, mods: UInt8) throws {
        self.mods = mods
        try run(look: true) { eco_pointer_scroll(&$0, Int32(dx), Int32(dy), $1, $2, &$3) }
    }
    func commit() throws {
        if state.pressed != 0 { try run { eco_pointer_commit(&$0, $1, $2, &$3) } }
    }
    func cancel() { eco_pointer_cancel(&state) }
    func release() {
        try? run { state, _, _, steps in eco_pointer_release(&state, &steps) }
    }

    // A single command cannot be taken back later, so it waits for the owner here and says when it fails.
    func ready() throws {
        let deadline = DispatchTime.now() + .milliseconds(500)
        while true {
            let seen = Int(self.seen())
            if seen & ECO_OWN_WINDOW != 0 { throw DesktopError.ownWindow }
            if seen & ECO_OWNER_HOLDS == 0 { break }
            if DispatchTime.now() >= deadline { throw DesktopError.ownerBusy }
            usleep(15_000)
        }
        state.count = 0
    }
}

// The keys and buttons that one connection holds; only touched on the input queue.
private final class Input: @unchecked Sendable {
    let keyboard = KeyboardLayout()
    let remote: RemotePointer
    // From a person: a press may still become a click or a drag.
    let live: Bool
    var heldButtons: Set<UInt8> = []
    var heldMods: UInt8 = 0
    var heldKeys: [UInt64: UInt16] = [:]

    init(_ remote: RemotePointer, live: Bool = false) {
        self.remote = remote
        self.live = live
    }

    func post(_ event: CGEvent?, mods: UInt8) throws {
        guard let event else { throw DesktopError.inputUnavailable }
        event.flags = flags(mods | heldMods)
        event.post(tap: .cghidEventTap)
    }

    func setMods(_ mods: UInt8, down: Bool) throws {
        let order = down ? modifierCodes : Array(modifierCodes.reversed())
        for (bit, code, _) in order where mods & bit != 0 {
            if down { heldMods |= bit } else { heldMods &= ~bit }
            try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down), mods: heldMods)
        }
    }

    func pointer(_ action: Action, _ r: [UInt8]) throws {
        guard r.count == Int(DESKTOP_POINTER_SIZE), r[21] == 0, r[22] == 0, r[23] == 0, r[7] & ~1 == 0,
              Int(r[6]) <= monitorsMax, get16(r, 8) <= dimMax, r[18] <= 2, r[20] <= 15 else {
            throw DesktopError.invalid
        }
        let layoutSerial = get32(r, 2), hasPoint = r[7] & 1 != 0, maxDim = get16(r, 8)
        let button = r[18], count = Int(r[19]), mods = r[20]
        let dx = Int(Int16(bitPattern: UInt16(get16(r, 14)))), dy = Int(Int16(bitPattern: UInt16(get16(r, 16))))
        guard (action == .click) == (1...3).contains(count), action == .click || count == 0,
              hasPoint || (action != .move && action != .drag),
              action != .scroll || (abs(dx) <= 100 && abs(dy) <= 100 && (dx != 0 || dy != 0)) else {
            throw DesktopError.invalid
        }
        var point = CGPoint.zero, end = CGPoint.zero
        if hasPoint || layoutSerial != 0 {
            let layout = try Layout.current()
            if layoutSerial != 0 && layoutSerial != layout.serial { throw DesktopError.layoutChanged }
            let monitor = try layout.monitor(Int(r[6]))
            if hasPoint { point = try monitor.point(x: get16(r, 10), y: get16(r, 12), maxDim: maxDim) }
            if action == .drag { end = try monitor.point(x: get16(r, 14), y: get16(r, 16), maxDim: maxDim) }
        }
        remote.start()
        defer { remote.touch() }
        if hasPoint { try remote.move(to: point, mods: heldMods) }
        if !live && action != .move && action != .mouseUp { try remote.ready() }
        try setMods(mods, down: true)
        defer { try? setMods(mods, down: false) }
        switch action {
        case .mouseDown:
            heldButtons.insert(button)
            try remote.button(button, down: true, mods: heldMods)
            if !live { try remote.commit() }
        case .mouseUp:
            heldButtons.remove(button)
            try remote.button(button, down: false, mods: heldMods)
        case .click:
            for _ in 1...count {
                try remote.button(button, down: true, mods: heldMods)
                try remote.button(button, down: false, mods: heldMods)
            }
        case .drag:
            try remote.button(button, down: true, mods: heldMods)
            try remote.commit()
            for step in 1...dragSteps {
                usleep(useconds_t(150_000 / dragSteps))
                let t = Double(step) / Double(dragSteps)
                try remote.move(to: CGPoint(x: point.x + (end.x - point.x) * t, y: point.y + (end.y - point.y) * t),
                                mods: heldMods)
            }
            try remote.button(button, down: false, mods: heldMods)
        case .scroll: try remote.scroll(dx, dy, mods: heldMods)
        default: break
        }
    }

    func resolve(mods: UInt8, named: UInt8, char: UInt32) throws -> (UInt16, UInt8) {
        if named != 0 {
            guard Int(named) < namedKeys.count else { throw DesktopError.invalid }
            guard let code = namedKeys[Int(named)] else {
                throw DesktopError("key 'F\(Int(named) - 15)' is not available on macOS")
            }
            return (code, mods)
        }
        guard let key = keyboard.resolve(char) else {
            let text = Unicode.Scalar(char).map { String(Character($0)) } ?? "?"
            throw DesktopError("key '\(text)' is not on the current keyboard layout")
        }
        return (key.code, key.shift ? mods | 1 : mods)
    }

    func keys(_ r: [UInt8]) throws {
        guard r.count >= 3, (1...Int(DESKTOP_KEYS_MAX)).contains(Int(r[2])),
              r.count == 3 + Int(r[2]) * Int(DESKTOP_KEY_SIZE) else { throw DesktopError.invalid }
        var resolved: [(UInt16, UInt8)] = []
        for i in 0..<Int(r[2]) {
            let base = 3 + i * Int(DESKTOP_KEY_SIZE)
            let mods = r[base], named = r[base + 1], char = get32(r, base + 2)
            guard mods <= 15, (named == 0) != (char == 0) else { throw DesktopError.invalid }
            resolved.append(try resolve(mods: mods, named: named, char: char))
        }
        if trayHasFocus() { throw DesktopError.ownWindow }
        for (code, mods) in resolved {
            try setMods(mods, down: true)
            defer { try? setMods(mods, down: false) }
            try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true), mods: mods)
            try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false), mods: mods)
        }
    }

    func type(_ text: String) throws {
        if trayHasFocus() { throw DesktopError.ownWindow }
        let scalars = Array(text.unicodeScalars)
        for (i, scalar) in scalars.enumerated() {
            if scalar == "\r" && i + 1 < scalars.count && scalars[i + 1] == "\n" { continue }
            if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                let code: UInt16 = scalar == "\t" ? 0x30 : 0x24
                try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true), mods: 0)
                try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false), mods: 0)
                continue
            }
            let units = Array(String(scalar).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else {
                    throw DesktopError.inputUnavailable
                }
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                }
                event.post(tap: .cghidEventTap)
            }
        }
    }

    func transition(_ r: [UInt8], down: Bool) throws {
        guard r.count == 9, r[2] == 1, r[3] == 0 else { throw DesktopError.invalid }
        let named = r[4], char = get32(r, 5)
        guard (named == 0) != (char == 0) else { throw DesktopError.invalid }
        let id = (UInt64(named) << 32) | UInt64(char)
        try remote.commit()
        let code: UInt16
        if down {
            if heldKeys[id] != nil || trayHasFocus() { return }
            guard heldKeys.count < 64 else { throw DesktopError.invalid }
            code = try resolve(mods: 0, named: named, char: char).0
            heldKeys[id] = code
        } else {
            guard let saved = heldKeys.removeValue(forKey: id) else { return }
            code = saved
        }
        if let bit = modifierCodes.first(where: { $0.1 == code })?.0 {
            try setMods(bit, down: down)
        } else {
            try post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down), mods: heldMods)
        }
    }

    func releaseAll() {
        for code in heldKeys.values where !modifierCodes.contains(where: { $0.1 == code }) {
            try? post(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false), mods: heldMods)
        }
        heldKeys.removeAll()
        for button in heldButtons { try? remote.button(button, down: false, mods: heldMods) }
        heldButtons = []
        try? setMods(heldMods, down: false)
    }
}

private func validText(_ bytes: ArraySlice<UInt8>, typing: Bool) -> String? {
    guard let text = String(bytes: bytes, encoding: .utf8), !bytes.contains(0) else { return nil }
    if typing {
        guard !bytes.isEmpty, bytes.count <= Int(DESKTOP_TYPE_MAX) else { return nil }
        for scalar in text.unicodeScalars where scalar.value < 0x20 || (0x7f...0x9f).contains(scalar.value) {
            if scalar != "\t" && scalar != "\n" && scalar != "\r" { return nil }
        }
    } else if bytes.count > Int(DESKTOP_CLIPBOARD_SET_MAX) {
        return nil
    }
    return text
}

private func clipboard(get: Bool, text: String = "") throws -> [UInt8] {
    var result: [UInt8] = []
    onMain {
        let board = NSPasteboard.general
        if get {
            result = Array((board.string(forType: .string) ?? "").utf8)
        } else {
            board.clearContents()
            if !text.isEmpty { board.setString(text, forType: .string) }
        }
    }
    if result.count > Int(DESKTOP_CLIPBOARD_GET_MAX) { throw DesktopError("the clipboard holds more than 1 MiB of text") }
    return result
}

private func readExactly(_ fd: Int32, length: Int) -> [UInt8]? {
    var data = [UInt8](repeating: 0, count: length)
    let ok = data.withUnsafeMutableBytes { buffer -> Bool in
        guard let base = buffer.baseAddress else { return length == 0 }
        var offset = 0
        while offset < length {
            let count = Darwin.read(fd, base + offset, length - offset)
            if count <= 0 { return false }
            offset += count
        }
        return true
    }
    return ok ? data : nil
}

private func writeAll(_ fd: Int32, _ data: [UInt8]) -> Bool {
    data.withUnsafeBytes { buffer in
        guard let base = buffer.baseAddress else { return true }
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.write(fd, base + offset, buffer.count - offset)
            if count <= 0 { return false }
            offset += count
        }
        return true
    }
}

private func writeResponse(_ fd: Int32, ok: Bool, payload: [UInt8] = []) -> Bool {
    var header: [UInt8] = []
    put32(&header, UInt32(1 + payload.count))
    header.append(ok ? 0 : 1)
    return writeAll(fd, header) && writeAll(fd, payload)
}

private func errorPayload(_ error: Error) -> [UInt8] {
    var message = Array(error.localizedDescription.utf8)
    if message.count > errorMax {
        var end = errorMax
        while end > 0 && message[end] & 0xc0 == 0x80 { end -= 1 }
        message = Array(message[0..<end])
    }
    return message
}

private func handle(_ request: [UInt8], screen: Screen, input: Input, inputQueue: DispatchQueue) throws -> [UInt8] {
    guard request.count >= 2, request[0] == protocolVersion else {
        throw DesktopError("eco-desktop speaks v2; rebuild it with this eco")
    }
    guard let action = Action(rawValue: request[1]) else { throw DesktopError("unknown desktop action") }
    switch action {
    case .video, .control: throw DesktopError.invalid
    case .keyDown, .keyUp, .release:
        guard CGPreflightPostEventAccess() else { throw DesktopError.inputPermission }
        try inputQueue.sync {
            if action == .release { input.releaseAll() }
            else { try input.transition(request, down: action == .keyDown) }
        }
        return []
    case .capture:
        // Keep the blocking socket on a GCD worker and ScreenCaptureKit on Swift's executor.
        let result = ResultBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do { result.value = .success(try await screen.capture(request)) } catch { result.value = .failure(error) }
        }
        done.wait()
        return try result.value.get()
    case .info:
        guard request.count == 2 else { throw DesktopError.invalid }
        return try Layout.current().encodeInfo(remote: inputQueue.sync { input.remote.location })
    case .clipboardGet:
        guard request.count == 2 else { throw DesktopError.invalid }
        return try clipboard(get: true)
    case .clipboardSet:
        guard let text = validText(request[2...], typing: false) else { throw DesktopError.invalid }
        _ = try clipboard(get: false, text: text)
        return []
    case .type, .key, .move, .mouseDown, .mouseUp, .click, .drag, .scroll:
        guard CGPreflightPostEventAccess() else { throw DesktopError.inputPermission }
        try inputQueue.sync {
            switch action {
            case .type:
                guard let text = validText(request[2...], typing: true) else { throw DesktopError.invalid }
                try input.type(text)
            case .key:
                try input.keys(request)
            default:
                try input.pointer(action, request)
            }
        }
        return []
    }
}

private func servePeer(_ fd: Int32, screen: Screen, input: Input, inputQueue: DispatchQueue) {
    let feed = VideoFeed()
    var controller: Input?
    defer {
        feed.close()
        if let controller { inputQueue.sync { controller.remote.cancel(); controller.releaseAll(); controller.remote.detach(controller) } }
        Darwin.close(fd)
    }
    while let header = readExactly(fd, length: 4) {
        let size = Int(get32(header, 0))
        guard (2...requestMax).contains(size), let request = readExactly(fd, length: size) else { return }
        let written: Bool
        do {
            let action = Action(rawValue: request[1])
            let payload: [UInt8]
            if request[0] == protocolVersion && action == .video {
                payload = try feed.frame(request)
            } else if request[0] == protocolVersion && action == .control && controller == nil,
                      request.count <= 2 + Int(DESKTOP_LABEL_MAX), request[2...].allSatisfy({ (0x20...0x7e).contains($0) }) {
                let person = Input(input.remote, live: true)
                inputQueue.sync { person.remote.attach(person, name: String(decoding: request[2...], as: UTF8.self)) }
                controller = person
                payload = []
            } else {
                if controller == nil && (action == .keyDown || action == .keyUp || action == .release) {
                    throw DesktopError.invalid
                }
                payload = try handle(request, screen: screen, input: controller ?? input, inputQueue: inputQueue)
            }
            written = writeResponse(fd, ok: true, payload: payload)
        } catch {
            written = writeResponse(fd, ok: false, payload: errorPayload(error))
        }
        if !written { return }
    }
}

@main
private struct DesktopHelper {
    static func main() {
        let args = CommandLine.arguments
        let usage = "usage: eco-desktop SOCKET | --permissions | --request-permissions [screen|input]"
        guard args.count == 2 || args.count == 3 && args[1] == "--request-permissions" &&
              ["screen", "input"].contains(args[2]) else { fail(usage) }
        if args[1] == "--permissions" {
            // A new process sees a change that the running helper does not.
            print("screen\t\(CGPreflightScreenCaptureAccess())\ninput\t\(CGPreflightPostEventAccess())")
            return
        }
        if args[1] == "--request-permissions" {
            let only = args.count == 3 ? args[2] : ""
            if only != "input" { print("Screen Recording: \(CGRequestScreenCaptureAccess())") }
            if only != "screen" { print("Accessibility: \(CGRequestPostEventAccess())") }
            return
        }
        eco_install_signals()
        let path = args[1]
        let parent = (path as NSString).deletingLastPathComponent
        guard path.hasPrefix("/"), !path.utf8.contains(0), eco_check_private_dir(parent) == 1 else {
            fail("use an absolute socket path in a private directory owned by this user")
        }
        let lock = eco_lock_local(path + ".lock")
        guard lock >= 0 else { fail("another process owns the desktop socket") }
        guard eco_prepare_socket(path) == 0 else { fail("cannot prepare the desktop socket") }
        let listener = eco_listen_local(path)
        guard listener >= 0 else { fail("cannot listen on the desktop socket") }

        let screen = Screen()
        let workers = DispatchQueue.global(qos: .userInitiated)
        let inputQueue = DispatchQueue(label: "eco.desktop.input", qos: .userInteractive)
        let input = Input(RemotePointer(queue: inputQueue))
        let slots = DispatchSemaphore(value: 8)
        // The main thread runs a loop for the main queue (Text Input Sources and the pasteboard) and the
        // remote pointer's window; a worker thread accepts connections.
        Thread.detachNewThread {
            while eco_stopping() == 0 {
                guard eco_wait(listener, 250) != 0 else { continue }
                let fd = eco_accept_local(listener)
                guard fd >= 0 else { continue }
                var uid: uid_t = 0
                var gid: gid_t = 0
                let flags = fcntl(fd, F_GETFL)
                guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
                      flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0,
                      slots.wait(timeout: .now()) == .success else {
                    Darwin.close(fd)
                    continue
                }
                workers.async {
                    defer { slots.signal() }
                    servePeer(fd, screen: screen, input: input, inputQueue: inputQueue)
                }
            }
            inputQueue.sync { input.releaseAll(); input.remote.release() }
            Darwin.close(listener)
            unlink(path)
            Darwin.close(lock)
            exit(0)
        }
        RunLoop.main.add(NSMachPort(), forMode: .default)
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("eco-desktop: \(message)\n".utf8))
        exit(125)
    }
}
#endif
