package eco

import "core:strings"
import "core:testing"
import dw "desktop_wire"

@(test)
video_replies_are_checked :: proc(t: ^testing.T) {
    response := []byte{0, 2, 1, 0, 0, 0, 1, 0x65}
    h264 := dw.Video{codec = .H264}
    testing.expect(t, valid_video_response(h264, response) && !valid_video_response({codec = .Hevc}, response) &&
                   valid_video_response({codec = .Hevc, adapt = true}, response))
    for i in 0..<len(response) { testing.expect(t, !valid_video_response(h264, response[:i])) }
    response[1] = 9
    testing.expect(t, !valid_video_response({codec = .Hevc, adapt = true}, response))
    jpeg := []byte{0, 1, 1, 0xff, 0xd8, 0xff, 0xd9}
    testing.expect(t, valid_video_response({codec = .Mjpeg}, jpeg) && !valid_video_response(h264, jpeg))
    av1 := []byte{0, 4, 1, 0x12, 0, 0x0a, 0x0b}
    testing.expect(t, valid_video_response({codec = .Av1}, av1) && !valid_video_response(h264, av1))
    av1[4] = 1
    testing.expect(t, !valid_video_response({codec = .Av1}, av1))
    tiles := []byte{0, 5, 1, dw.TILES_KEY, 0, 8, 0, 8, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0xfd, 0xc1}
    testing.expect(t, valid_video_response({codec = .Tiles}, tiles) && !valid_video_response({codec = .Tiles}, tiles[:20]))
    tiles[2] = 0
    testing.expect(t, !valid_video_response({codec = .Tiles}, tiles), "both say whether it is a key")
}

@(test)
persistent_input :: proc(t: ^testing.T) {
    d := Desktop_Call{control = true}
    defer { delete(d.fragments); delete(d.request) }
    call := Server_Call{desktop = &d, op = .Desktop_Control}
    event := []byte{2, byte(dw.Action.Key_Down), 1, 0, 0, 'z', 0, 0, 0}
    receive_control(nil, &call, .Arguments, event[:5])
    testing.expect(t, d.phase == .Waiting)
    receive_control(nil, &call, .Input, event[5:])
    testing.expect(t, d.phase == .Write_Request && get_u32(d.request) == 9 &&
                   string(d.request[4:]) == string(event))
    d.phase = .Waiting
    event[1] = byte(dw.Action.Key_Up)
    receive_control(nil, &call, .Input, event)
    testing.expect(t, string(d.request[4:]) == string(event))
}

@(test)
viewer_reasons :: proc(t: ^testing.T) {
    for entry in ([]struct{reason: string, shown: bool, heading: string}{
        {RELAY_SCREEN, false, "No direct connection to pc"},
        {connect_failure(.Absent), false, "Cannot reach pc"},
        {connect_failure(.Connect_Timeout), false, "Cannot reach pc"},
        {"desktop requires Run mode and permission to watch the screen", false, "pc does not allow this computer"},
        {"desktop requires Run mode and permission to watch the screen", true, "pc ended the session"},
        {"connection lost: no answer from the other computer; remote outcome may be unknown", true, "Lost the connection to pc"},
        {HELPER_ABSENT, false, "Screen sharing is not running on pc"},
        {"something new", false, "Cannot show the screen of pc"},
    }) {
        heading, detail := view_reason(entry.reason, "pc", entry.shown)
        testing.expect_value(t, heading, entry.heading)
        testing.expect(t, detail == "" || strings.has_suffix(detail, "."))
    }
}
