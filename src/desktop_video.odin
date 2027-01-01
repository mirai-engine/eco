package eco

import "core:time"
import tp "transport"
import dw "desktop_wire"

// Video is one stream, and each frame its size and its bytes. Only the newest picture counts, so none is
// taken while those before it are still on their way: at most as many as a round trip holds, and one more.
video_has_room :: proc(stream: ^Stream, desktop: ^Desktop_Call) -> bool {
    if desktop.video_slot == nil || desktop.interval == 0 { return true }
    stats, _ := tp.connection_stats(&stream.link.net.endpoint, stream.link.id)
    return desktop.sent-desktop.shown < 2+int(stats.rtt/time.duration_seconds(desktop.interval))
}

valid_video_response :: proc(video: dw.Video, response: []byte) -> bool {
    if len(response) < 7 || response[1] < byte(min(dw.Codec)) || response[1] > byte(max(dw.Codec)) ||
       response[1] != byte(video.codec) && !video.adapt || response[2] > dw.VIDEO_KEY { return false }
    b := response[3:]
    #partial switch dw.Codec(response[1]) {
    case .Mjpeg: return b[0] == 0xff && b[1] == 0xd8
    case .Av1: return b[0] == 0x12 && b[1] == 0 // a temporal delimiter
    case .Tiles: return response[2] == b[0] & dw.TILES_KEY && dw.valid_tiles(b)
    }
    return b[0] == 0 && b[1] == 0 && (b[2] == 1 || (b[2] == 0 && b[3] == 1 && len(b) > 4))
}
