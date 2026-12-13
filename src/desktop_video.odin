package eco

import "core:time"
import dw "desktop_wire"

// stream, sequence, chunk index/count, codec, flags, monotonic capture time in ms
VIDEO_CHUNK_HEADER :: 18
VIDEO_CHUNK_BYTES :: KCP_MTU-VIDEO_CHUNK_HEADER
VIDEO_CHUNK_MAX :: (dw.VIDEO_MAX+VIDEO_CHUNK_BYTES-1)/VIDEO_CHUNK_BYTES
VIDEO_FRAME_LIFETIME :: time.Second
VIDEO_BURST :: 24

Video_Receiver :: struct {
    buffers: [2][dw.VIDEO_MAX]byte,
    assembling: int,
    codec: dw.Codec,
    flags: byte,
    frame_id, timestamp: u32,
    seen: [VIDEO_CHUNK_MAX]bool,
    count, received, size: int,
    started, last_request: time.Tick,
    need_key, output_header: bool,
    output_size, output_offset: int,
}

valid_video_response :: proc(codec: dw.Codec, response: []byte) -> bool {
    if len(response) < 7 || response[1] != byte(codec) || response[2] > dw.VIDEO_KEY { return false }
    b := response[3:]
    return b[0] == 0 && b[1] == 0 && (b[2] == 1 || (b[2] == 0 && b[3] == 1 && len(b) > 4))
}

video_header :: proc(out: []byte, stream_id, frame_id: u32, index, count: int,
                     codec: dw.Codec, flags: byte, timestamp: u32) {
    put_u32(out, stream_id)
    put_u32(out[4:], frame_id)
    put_u16(out[8:], u16(index))
    put_u16(out[10:], u16(count))
    out[12], out[13] = byte(codec), flags
    put_u32(out[14:], timestamp)
}

request_idr :: proc(stream: ^Stream, link: ^Link, body: []byte) {
    if stream == nil || stream.link != link || len(body) != 4 || get_u32(body) != stream.id { return }
    call := cast(^Server_Call)stream.application
    if call != nil && call.desktop != nil { call.desktop.force = true }
}

pump_video_frame :: proc(stream: ^Stream, desktop: ^Desktop_Call) {
    if time.tick_since(desktop.deadline) >= 0 {
        desktop.phase, desktop.force = .Waiting, true
        return
    }
    image := desktop.response[desktop.start:desktop.response_len]
    count := (len(image)+VIDEO_CHUNK_BYTES-1)/VIDEO_CHUNK_BYTES
    packet: [KCP_MTU]byte
    for _ in 0..<VIDEO_BURST {
        start := desktop.offset
        end := min(start+VIDEO_CHUNK_BYTES, len(image))
        video_header(packet[:], stream.id, desktop.frame_id, start/VIDEO_CHUNK_BYTES, count,
                     desktop.codec, desktop.flags, desktop.timestamp)
        n := copy(packet[VIDEO_CHUNK_HEADER:], image[start:end])
        if !send_record(stream.link, .Desktop_Frame, packet[:VIDEO_CHUNK_HEADER+n], stream.link.remote) {
            desktop.force, desktop.phase = true, .Waiting
            break
        }
        desktop.offset = end
        if end == len(image) { desktop.phase = .Waiting; break }
    }
}

receive_video_chunk :: proc(video: ^Video_Receiver, packet: []byte) {
    if len(packet) <= VIDEO_CHUNK_HEADER || len(packet) > KCP_MTU { return }
    frame_id := get_u32(packet[4:])
    index := int(get_u16(packet[8:]))
    count := int(get_u16(packet[10:]))
    flags, timestamp := packet[13], get_u32(packet[14:])
    body := packet[VIDEO_CHUNK_HEADER:]
    start := index*VIDEO_CHUNK_BYTES
    end := start+len(body)
    if frame_id == 0 || frame_id < video.frame_id || count <= 0 || count > VIDEO_CHUNK_MAX ||
       packet[12] != byte(video.codec) || flags > dw.VIDEO_KEY ||
       (video.codec == .Mjpeg && flags == 0) || index >= count || end > dw.VIDEO_MAX ||
       (index+1 < count && len(body) != VIDEO_CHUNK_BYTES) { return }

    if frame_id > video.frame_id {
        if video.codec != .Mjpeg && (video.frame_id == 0 || frame_id != video.frame_id+1 ||
                                    video.received != video.count) { video.need_key = true }
        video.frame_id, video.timestamp, video.flags = frame_id, timestamp, flags
        video.count, video.received, video.size = count, 0, 0
        video.seen = {}
        video.started = time.tick_now()
    }
    if video.count != count || video.timestamp != timestamp || video.flags != flags ||
       video.seen[index] || time.tick_since(video.started) >= VIDEO_FRAME_LIFETIME { return }

    copy(video.buffers[video.assembling][start:end], body)
    video.seen[index] = true
    video.received += 1
    if index+1 == count { video.size = end }
    if video.received != count || (video.need_key && flags == 0) { return }
    if video.output_size != 0 && (video.output_offset != 0 || !video.output_header ||
                                  video.codec != .Mjpeg) {
        if video.codec != .Mjpeg { video.need_key = true }
        return
    }
    video.need_key = false
    video.output_size, video.output_header = video.size, true
    video.assembling = 1-video.assembling
}

receive_desktop_frame :: proc(bridge: ^Bridge, link: ^Link, packet: []byte) {
    if len(packet) <= VIDEO_CHUNK_HEADER { return }
    stream := get_u32(packet)
    for call in bridge.calls {
        if call != nil && call.video != nil && call.stream != nil && call.stream.id == stream &&
           call.stream.link == link && !call.complete && !call.disconnecting {
            video := call.video
            receive_video_chunk(video, packet)
            if video.need_key && video.flags == 0 &&
               (video.last_request == {} || time.tick_since(video.last_request) >= 80*time.Millisecond) {
                _ = send_record(link, .Desktop_IDR, packet[:4], link.remote)
                video.last_request = time.tick_now()
            }
            return
        }
    }
}

read_video_output :: proc(video: ^Video_Receiver, packet: []byte) -> []byte {
    if video.output_size == 0 { return nil }
    if video.output_header {
        video.output_header = false
        packet[0] = byte(Op.Info)
        put_u32(packet[1:], u32(video.output_size))
        return packet[:5]
    }
    start := video.output_offset
    end := min(start+len(packet)-1, video.output_size)
    packet[0] = byte(Op.Stdout)
    copy(packet[1:], video.buffers[1-video.assembling][start:end])
    video.output_offset = end
    if end == video.output_size { video.output_size, video.output_offset = 0, 0 }
    return packet[:1+end-start]
}
