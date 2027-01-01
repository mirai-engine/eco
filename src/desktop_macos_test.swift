// swiftc -DECO_VIDEO_TEST src/desktop_macos{,_test}.swift -o bin/desktop_macos_test
import CoreVideo
import Dispatch
import Foundation

@main
struct VideoHistoryTest {
    static func main() {
        var history = VideoHistory()
        let start = DispatchTime.now()
        let before = start + .milliseconds(1999)
        let due = start + .seconds(2)

        precondition(history.plan(1, force: false, now: start) == .key)
        history.sent(1, key: true, now: start)
        precondition(history.plan(1, force: false, now: before) == .delta)
        history.sent(1, key: false, now: before)
        precondition(history.plan(1, force: false, now: before) == .idle)
        precondition(history.plan(1, force: false, now: due) == .key)
        history.sent(1, key: true, now: due)
        precondition(history.plan(1, force: false, now: due) == .delta)
        history.sent(1, key: false, now: due)
        precondition(history.plan(1, force: false, now: due) == .idle)
        precondition(history.plan(1, force: true, now: due) == .key)

        // New samples may arrive while VideoToolbox encodes the previous one.
        for frame: UInt64 in [2, 4] {
            precondition(history.plan(frame, force: false, now: due) == .delta)
            history.sent(frame, key: false, now: due)
        }
        precondition(history.plan(4, force: false, now: due) == .delta)
        history.sent(4, key: false, now: due)
        precondition(history.plan(4, force: false, now: due) == .idle)

        encoders()
    }

    // A square that moves over a plain ground, so that no real screen is needed.
    static func picture(_ step: Int) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made) == kCVReturnSuccess)
        let image = made!
        CVPixelBufferLockBaseAddress(image, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(image, plane)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                for x in 0..<640 {
                    let inside = plane == 0 && (100..<200).contains(y) && (step..<(step + 100)).contains(x)
                    base[y * stride + x] = plane == 1 ? 128 : inside ? 220 : 60
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }

    // With a folder as argument, the frames of each kind stay there for desktop_viewer_test.py.
    static func encoders() {
        typealias Kind = VideoEncoder.Kind
        let kinds = VideoEncoder.kinds(VideoEncoder.hevc, adapt: true)
        precondition(kinds.map { $0.codec } == [3, 3, 2, 2, 1])
        precondition(VideoEncoder.kinds(5, adapt: true).map { $0.codec } == [2, 2, 3, 3, 1] && VideoEncoder.kinds(4, adapt: false).isEmpty)
        precondition(VideoEncoder.kinds(VideoEncoder.h264, adapt: false).map { $0.codec } == [2, 2])
        for kind in kinds {
            guard let (encoder, first) = VideoEncoder.open([kind], fps: 60, kbps: 8000, quality: 70, image: picture(0)) else {
                // A virtual machine has no hardware encoder. JPEG never fails.
                precondition(kind.codec != VideoEncoder.jpeg)
                print("no encoder: codec \(kind.codec), hardware \(kind.hardware)")
                continue
            }
            precondition(encoder.setRate(fps: 30, kbps: 4000))
            var frames = [first]
            for step in 1..<12 { frames.append(encoder.encode(picture(step * 20), key: step == 6)!) }
            for (i, frame) in frames.enumerated() {
                precondition(frame[0] == kind.codec && frame.count > 6 && (![0, 6].contains(i) || frame[1] == 1))
                precondition(kind.codec == 1 ? frame[2] == 0xff && frame[3] == 0xd8 : frame[2...5].elementsEqual([0, 0, 0, 1]))
            }
            print("encoded: codec \(kind.codec), hardware \(kind.hardware), \(frames.map { $0.count }) bytes")
            if CommandLine.arguments.count > 1 {
                var data = Data()
                for frame in frames {
                    withUnsafeBytes(of: UInt32(frame.count).littleEndian) { data.append(contentsOf: $0) }
                    data.append(contentsOf: frame)
                }
                let name = "/\(kind.codec)-\(kind.hardware ? "hardware" : "software").frames"
                try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1] + name))
            }
        }
    }
}
