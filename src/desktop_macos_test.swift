// swiftc -DECO_VIDEO_TEST src/desktop_macos{,_test}.swift -o bin/desktop_macos_test
import Dispatch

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
    }
}
