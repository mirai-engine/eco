package eco

import "core:net"
import "core:testing"
import "core:time"
import dw "desktop_wire"

@(test)
reassemble_video :: proc(t: ^testing.T) {
    v := new(Video_Receiver)
    defer free(v)
    v.codec = .Hevc
    p: [KCP_MTU]byte
    video_header(p[:], 91, 1, 1, 2, .Hevc, dw.VIDEO_KEY, 1234)
    p[VIDEO_CHUNK_HEADER] = 42
    last := p[:VIDEO_CHUNK_HEADER+1]
    receive_video_chunk(v, last)
    receive_video_chunk(v, last)
    testing.expect(t, v.received == 1 && v.output_size == 0 && v.timestamp == 1234)
    video_header(p[:], 91, 1, 0, 2, .Hevc, 0, 1234)
    receive_video_chunk(v, p[:])
    p[13] = dw.VIDEO_KEY
    p[14] += 1
    receive_video_chunk(v, p[:])
    testing.expect(t, v.received == 1, "inconsistent flags or timestamp")
    p[14] -= 1
    receive_video_chunk(v, p[:])
    testing.expect(t, v.output_size == VIDEO_CHUNK_BYTES+1 && !v.need_key)
    out: [MESSAGE_MAX]byte
    header := read_video_output(v, out[:])
    testing.expect(t, header[0] == byte(Op.Info) && get_u32(header[1:]) == VIDEO_CHUNK_BYTES+1)
    for v.output_size != 0 {
        msg := read_video_output(v, out[:])
        if v.output_size == 0 { testing.expect(t, msg[len(msg)-1] == 42) }
    }
    // An incomplete frame followed by a delta must never reach the decoder.
    video_header(p[:], 91, 2, 0, 2, .Hevc, 0, 1240)
    receive_video_chunk(v, p[:])
    video_header(p[:], 91, 3, 0, 1, .Hevc, 0, 1260)
    receive_video_chunk(v, last)
    testing.expect(t, v.need_key && v.output_size == 0)
    video_header(p[:], 91, 4, 0, 1, .Hevc, dw.VIDEO_KEY, 1280)
    receive_video_chunk(v, last)
    testing.expect(t, !v.need_key && v.output_size == 1)
    video_header(p[:], 91, 6, 0, 1, .Hevc, 0, 1300)
    receive_video_chunk(v, last)
    testing.expect(t, v.need_key, "a whole frame was lost")
}

@(test)
reject_video_chunks :: proc(t: ^testing.T) {
    v := new(Video_Receiver)
    defer free(v)
    v.codec = .H264
    p: [KCP_MTU+1]byte
    for b in ([]struct{id: u32, index, count, size: int, codec: dw.Codec, flags: byte}{
        {0, 0, 1, 50, .H264, 1}, {1, 0, 0, 50, .H264, 1}, {1, 1, 1, 50, .H264, 1},
        {1, 0, 1, VIDEO_CHUNK_HEADER, .H264, 1}, {1, 0, 1, KCP_MTU+1, .H264, 1},
        {1, 0, 1, 50, .Hevc, 1}, {1, 0, 1, 50, .H264, 2}, {1, 0, 2, 50, .H264, 1},
        {1, VIDEO_CHUNK_MAX-1, VIDEO_CHUNK_MAX, KCP_MTU, .H264, 1},
        {1, 0, VIDEO_CHUNK_MAX+1, KCP_MTU, .H264, 1},
    }) {
        video_header(p[:], 5, b.id, b.index, b.count, b.codec, b.flags, 0)
        receive_video_chunk(v, p[:b.size])
        testing.expect(t, v.frame_id == 0)
    }
    video_header(p[:], 5, 1, 0, 2, .H264, 1, 0)
    receive_video_chunk(v, p[:KCP_MTU])
    v.started = time.tick_add(time.tick_now(), -VIDEO_FRAME_LIFETIME)
    put_u16(p[8:], 1)
    receive_video_chunk(v, p[:25])
    testing.expect(t, v.output_size == 0)
    response := []byte{0, 2, 1, 0, 0, 0, 1, 0x65}
    testing.expect(t, valid_video_response(.H264, response) && !valid_video_response(.Hevc, response))
    for i in 0..<len(response) { testing.expect(t, !valid_video_response(.H264, response[:i])) }
}

@(test)
video_route_limits :: proc(t: ^testing.T) {
    host, _ := net.parse_endpoint("127.0.0.1:8443")
    relay, _ := net.parse_endpoint("127.0.0.1:9443")
    link := Link{remote = host}
    stream := Stream{link = &link}
    slot := &stream
    for codec in ([]dw.Codec{.H264, .Hevc, .Mjpeg}) {
        for rate in ([]int{1, 24, 30, 31, 60}) {
            request: [4+dw.VIDEO_SIZE]byte
            d := Desktop_Call{codec = codec, request = request[:], video_slot = &slot,
                              relay = relay, requested_fps = rate, requested_kbps = 12000}
            for addr in ([]net.Endpoint{host, relay, host}) {
                link.remote = addr
                update_video_rate(&d)
                fps := min(rate, 30) if addr.port == relay.port else rate
                slack := d.interval*time.Duration(fps) - time.Second
                testing.expect(t, slack >= 0 && slack < time.Duration(fps))
                if codec == .Mjpeg {
                    testing.expect(t, request == {})
                } else {
                    testing.expect_value(t, int(request[9]), fps)
                    testing.expect_value(t, int(dw.get_u32(request[12:])), 12000*fps/rate)
                }
                begin_desktop_request(&d)
                update_video_rate(&d)
                testing.expect(t, !d.force)
            }
        }
    }
}

@(test)
authenticated_idr :: proc(t: ^testing.T) {
    owner, other: Link
    request: [4+dw.VIDEO_SIZE]byte
    d := Desktop_Call{codec = .H264, request = request[:]}
    call := Server_Call{desktop = &d}
    stream := Stream{application = &call, link = &owner, id = 23}
    slot := &stream
    d.video_slot = &slot
    id := []byte{23, 0, 0, 0}
    request_idr(slot, &other, id)
    request_idr(slot, &owner, id[:3])
    request_idr(slot, &owner, []byte{24, 0, 0, 0})
    testing.expect(t, !d.force)
    request_idr(slot, &owner, id)
    testing.expect(t, d.force)
    begin_desktop_request(&d)
    testing.expect(t, request[16] == 1 && !d.force)
    begin_desktop_request(&d)
    testing.expect(t, request[16] == 0)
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
large_idr :: proc(t: ^testing.T) {
    v := new(Video_Receiver)
    defer free(v)
    v.codec = .H264
    p: [KCP_MTU]byte
    for i := VIDEO_CHUNK_MAX-1; i >= 0; i -= 1 {
        video_header(p[:], 1, 1, i, VIDEO_CHUNK_MAX, .H264, dw.VIDEO_KEY, 42)
        n := min(VIDEO_CHUNK_BYTES, dw.VIDEO_MAX-i*VIDEO_CHUNK_BYTES)
        p[VIDEO_CHUNK_HEADER+n-1] = byte(i)
        receive_video_chunk(v, p[:VIDEO_CHUNK_HEADER+n])
    }
    testing.expect(t, v.output_size == dw.VIDEO_MAX && !v.need_key)
    testing.expect(t, v.buffers[1-v.assembling][dw.VIDEO_MAX-1] == byte((VIDEO_CHUNK_MAX-1) % 256))
}
