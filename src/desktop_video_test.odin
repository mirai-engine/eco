package eco

import "core:testing"
import dw "desktop_wire"

@(test)
video_replies_are_checked :: proc(t: ^testing.T) {
    response := []byte{0, 2, 1, 0, 0, 0, 1, 0x65}
    testing.expect(t, valid_video_response(.H264, response) && !valid_video_response(.Hevc, response))
    for i in 0..<len(response) { testing.expect(t, !valid_video_response(.H264, response[:i])) }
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
