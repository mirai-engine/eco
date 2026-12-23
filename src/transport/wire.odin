package transport

import "base:intrinsics"
import "core:encoding/endian"
import "core:encoding/varint"

// Every datagram starts with its type in one byte. The handshake is in secure.odin. A Data datagram
// carries the low 16 bits of its counter and the slot of the connection at the receiver, then a
// sealed body: an acknowledgement and frames up to its end.
//
// The acknowledgement has the newest counter received, the one that arrived last and how long ago,
// and which of those before the newest arrived, back to the oldest the other end may still wait
// for. That goes as the lengths of the runs of arrived and missing ones in turn, so a long transfer
// with few losses costs a few bytes.
Packet :: enum u8 { Initiate = 1, Invited, Response, Retry, Denied, Data, Punch, Check, Unknown, Kem, Relay }

@(private)
Frame :: enum u8 {
    Ping = 1,
    Chunk, Chunk_End, // stream, offset, size, bytes; the end closes the stream after them
    Window,           // stream, the offset it may send up to
    Streams,          // how many streams the other end may have opened in all
    Reset,            // stream, code
    Message, Sequenced, // channel, size, bytes
    Extension,        // size, bytes
    Addresses,        // this end's own addresses, for a coordinator
    Introduce,        // key: asks a coordinator to introduce the peer of that key
    Introduced,       // key, its addresses, none when it is not there or not yet; the token of a relay to it and the rate
    Agree,            // key: a coordinator may tell the peer of that key where this end is
    Reconnect,        // key: as Introduce, for a connection there is with that peer and that went silent
    Challenge,        // a stamp and a cookie, for an address that may be the other end's; whether it is another host
    Echo,             // the same, from the other end; the first frame of its datagram
    Close,            // code: all that this end accepted has arrived, and it accepts no more
    Abort,            // reason, code: the connection failed or was given up
}

@(private) DATA_HEADER :: 5
@(private) SENT_WINDOW :: 4096 // datagrams in flight: 100 Mbit/s over 250 ms, a little less with losses
@(private) ACK_WINDOW :: SENT_WINDOW-1
@(private) ACK_HEADER :: 8
@(private) ACK_BYTES :: 900 // the most the runs of an acknowledgement take

@(private)
Writer :: struct {
    buffer: []u8,
    used: int,
}

@(private)
room :: #force_inline proc(w: ^Writer) -> int { return len(w.buffer)-w.used }

@(private)
put_u8 :: #force_inline proc(w: ^Writer, value: u8) { w.buffer[w.used] = value; w.used += 1 }

@(private)
put_u16 :: proc(w: ^Writer, value: u16) {
    endian.unchecked_put_u16le(w.buffer[w.used:][:2], value)
    w.used += 2
}

@(private)
put_u32 :: proc(w: ^Writer, value: u32) {
    endian.unchecked_put_u32le(w.buffer[w.used:][:4], value)
    w.used += 4
}

@(private)
put_u64 :: proc(w: ^Writer, value: u64) {
    endian.unchecked_put_u64le(w.buffer[w.used:][:8], value)
    w.used += 8
}

@(private)
put_number :: proc(w: ^Writer, value: u64) {
    size, _ := varint.encode_uleb128(w.buffer[w.used:], u128(value))
    w.used += size
}

@(private)
put_bytes :: proc(w: ^Writer, bytes: []u8) { w.used += copy(w.buffer[w.used:], bytes) }

@(private)
number_size :: #force_inline proc(value: u64) -> int {
    return (70-int(intrinsics.count_leading_zeros(value | 1)))/7
}

// Reads past the end give zeros and set failed.
@(private)
Reader :: struct {
    rest: []u8,
    failed: bool,
}

@(private)
take_bytes :: proc(r: ^Reader, count: int) -> []u8 {
    if count < 0 || count > len(r.rest) { r.failed, r.rest = true, nil; return nil }
    defer r.rest = r.rest[count:]
    return r.rest[:count]
}

@(private)
take_u8 :: proc(r: ^Reader) -> u8 {
    bytes := take_bytes(r, 1)
    return bytes[0] if bytes != nil else 0
}

@(private)
take_u16 :: proc(r: ^Reader) -> u16 {
    bytes := take_bytes(r, 2)
    return endian.unchecked_get_u16le(bytes) if bytes != nil else 0
}

@(private)
take_u32 :: proc(r: ^Reader) -> u32 {
    bytes := take_bytes(r, 4)
    return endian.unchecked_get_u32le(bytes) if bytes != nil else 0
}

@(private)
take_u64 :: proc(r: ^Reader) -> u64 {
    bytes := take_bytes(r, 8)
    return endian.unchecked_get_u64le(bytes) if bytes != nil else 0
}

@(private)
take_number :: proc(r: ^Reader) -> u64 {
    value, size, err := varint.decode_uleb128(r.rest[:min(len(r.rest), 10)])
    if err != nil || value > u128(max(u64)) { r.failed, r.rest = true, nil; return 0 }
    r.rest = r.rest[size:]
    return u64(value)
}

@(private) ADDRESS_BYTES :: 19

@(private)
put_address :: proc(w: ^Writer, address: Address) {
    ip := address_map(address)
    put_u8(w, u8(address.kind))
    put_bytes(w, ip[:])
    put_u16(w, address.port)
}

@(private)
take_address :: proc(r: ^Reader) -> Address {
    kind := take_u8(r)
    ip: [16]u8
    copy(ip[:], take_bytes(r, 16))
    port := take_u16(r)
    if kind > u8(max(Address_Kind)) { r.failed = true; return {} }
    if Address_Kind(kind) == .Relay { return {} } // it means something only where it was made
    if Address_Kind(kind) == .Memory { return address_memory(int(port)) }
    return address_normalize(address_unmap(ip, port))
}

// Bit i: the datagram i+1 before the newest one arrived.
@(private)
Arrivals :: [SENT_WINDOW/64]u64

@(private)
arrived :: #force_inline proc "contextless" (bits: ^Arrivals, behind: u64) -> bool {
    return behind >= 1 && behind <= ACK_WINDOW && bits[(behind-1)/64] & (1 << ((behind-1)%64)) != 0
}

@(private)
arrivals_mark :: #force_inline proc "contextless" (bits: ^Arrivals, behind: u64) {
    bits[(behind-1)/64] |= 1 << ((behind-1)%64)
}

// Moves the bits shift datagrams older and marks the one that was newest.
@(private)
arrivals_advance :: proc "contextless" (bits: ^Arrivals, shift: u64) {
    if shift > ACK_WINDOW { bits^ = {}; return }
    words, rest := int(shift/64), shift%64
    #reverse for &word, i in bits {
        from := i-words
        word = bits[from] << rest if from >= 0 else 0
        if rest > 0 && from >= 1 { word |= bits[from-1] >> (64-rest) }
    }
    arrivals_mark(bits, shift)
}

// How many of count datagrams from the one behind at on share its fate.
@(private)
arrivals_run :: proc "contextless" (bits: ^Arrivals, at, count: int, set: bool) -> int {
    i := at
    for i < count {
        offset := uint(i%64)
        word := bits[i/64]
        if !set { word = ~word }
        run := int(intrinsics.count_trailing_zeros(~(word >> offset)))
        i += run
        if run < 64-int(offset) { break }
    }
    return min(i, count)-at
}

// The size of what follows, whether the first run arrived, and the runs. Those that do not fit in
// budget bytes are left out: the other end takes those datagrams as lost.
@(private)
runs_write :: proc(w: ^Writer, bits: ^Arrivals, count, budget: int) -> (covered: int) {
    start := w.used
    end := start+min(budget, room(w))
    put_u16(w, 0)
    if count == 0 { return }
    set := arrived(bits, 1)
    put_u8(w, u8(set))
    for covered < count {
        run := arrivals_run(bits, covered, count, set)
        if w.used+number_size(u64(run)) > end { break }
        put_number(w, u64(run))
        covered += run
        set = !set
    }
    endian.unchecked_put_u16le(w.buffer[start:][:2], u16(w.used-start-2))
    return
}

// Not ok: a run that is empty or goes past the window.
@(private)
runs_read :: proc(r: ^Reader) -> (bits: Arrivals, count: u64, ok: bool) {
    runs := Reader{rest = take_bytes(r, int(take_u16(r)))}
    if r.failed { return }
    if len(runs.rest) == 0 { return bits, 0, true }
    set := take_u8(&runs) != 0
    for len(runs.rest) > 0 {
        run := take_number(&runs)
        if run == 0 || run > ACK_WINDOW-count { return }
        for i := count; set && i < count+run; {
            offset := i%64
            take := min(64-offset, count+run-i)
            bits[i/64] |= (max(u64) >> (64-take)) << offset
            i += take
        }
        count += run
        set = !set
    }
    return bits, count, !runs.failed
}
