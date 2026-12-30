package transport

import "base:intrinsics"
import "core:encoding/endian"
import "core:encoding/varint"

// NX-WAN, version 1, which Nexus OS speaks too: docs/nxwan-wire-spec.md in its sources is the specification, and
// golden.txt here has its vectors. Every number of a fixed size goes with the lowest byte first.
//
// Every datagram starts with sixteen bytes in clear: the ConnID, which the end that receives it chose at random
// and is all that says of which connection it is, the type in one byte, and a number in seven. Of a Data that is
// the number of the datagram, which counts from 1. After them it has frames up to its end, sealed.
Packet :: enum u8 { Hello = 1, Retry, Welcome, Data, Relay, Punch }

// All but Ack ask for an acknowledgement. Numbers are LEB128 unless something else is said.
@(private)
Frame :: enum u8 {
    Ack = 1,          // the newest datagram, microseconds it waited, how many runs, the runs
    Chunk, Last, End, // stream, where the message starts, its size, from where of it, how many bytes; the bytes.
                      // Last is the last message of that end, and End none: it has no more
    Grant,            // stream, the place up to which it may send
    Streams,          // how many streams the other end may have opened in all
    Cut,              // stream, code
    Challenge, Echo,  // eight bytes, and the same ones back
    Close,            // code
    Ping,
    Unreliable, Sequenced, // channel in a byte, size, bytes
    Addresses,        // this end's own addresses, for a coordinator
    Introduce,        // key: where is the peer that has it
    Introduced,       // key, its address, others that it told, the token of a relay in eight bytes and its rate
    Agree,            // key: a coordinator may tell the peer of that key where this end is
}

@(private) HEADER_BYTES :: 16
@(private) NUMBER_MOST :: u64(1) << 56-1
@(private) SENT_WINDOW :: 4096 // datagrams in flight: 100 Mbit/s over 250 ms, a little less with losses
@(private) ACK_WINDOW :: 8127 // how far behind the newest datagram one is still told from a repeated one
@(private) RUNS_MOST :: 127
@(private) ACK_BYTES :: 300 // the most an acknowledgement takes: two bytes for nearly all of its runs

// The number is of a Data, or what the type says.
@(private)
header_write :: proc(out: []u8, id: u64, packet: Packet, number: u64 = 0) {
    endian.unchecked_put_u64le(out, id)
    endian.unchecked_put_u64le(out[8:], u64(packet) | number << 8)
}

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
    value, size, err := varint.decode_uleb128(r.rest[:min(len(r.rest), 9)])
    if err != nil { r.failed, r.rest = true, nil; return 0 }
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
    switch kind {
    case u8(Address_Kind.IP4), u8(Address_Kind.IP6): return address_normalize(address_unmap(ip, port))
    case u8(Address_Kind.Memory): return address_memory(int(port))
    }
    return {} // one that this end does not know how to use
}

// Bit i: the datagram i+1 before the newest one arrived.
@(private)
Arrivals :: [(ACK_WINDOW+1)/64]u64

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

// How many runs there are, and the runs from the newest datagram back, of those that arrived and of those that did
// not in turn. The first and the last are of those that did. Those that do not fit in budget bytes are left out:
// the other end takes those datagrams as lost. count: how many before the newest one it is about.
@(private)
runs_write :: proc(w: ^Writer, bits: ^Arrivals, count, budget: int) {
    runs: [RUNS_MOST]int
    size, used, at := min(budget, room(w))-1, 0, 0
    for used < RUNS_MOST && (used == 0 || at < count) {
        run := arrivals_run(bits, at, count, used & 1 == 0)
        at += run
        if used == 0 { run += 1 }
        size -= number_size(u64(run))
        if size < 0 { break }
        runs[used] = run
        used += 1
    }
    if used & 1 == 0 { used -= 1 }
    put_number(w, u64(used))
    for run in runs[:used] { put_number(w, u64(run)) }
}

// Which of the count datagrams before the newest one arrived. Not ok: runs that are empty, end with one of those that
// did not arrive or go back past the first datagram.
@(private)
runs_read :: proc(r: ^Reader, newest: u64) -> (bits: Arrivals, count: u64, ok: bool) {
    runs := take_number(r)
    if r.failed || newest == 0 || runs > RUNS_MOST || runs & 1 == 0 { return }
    total: u64
    for n in 0..<runs {
        run := take_number(r)
        if run == 0 || run > newest-total { return }
        // From here the bits are those of behind, which starts at one.
        from, to := max(total, 1)-1, min(total+run-1, ACK_WINDOW)
        for i := from; n & 1 == 0 && i < to; {
            offset := i%64
            take := min(64-offset, to-i)
            bits[i/64] |= (max(u64) >> (64-take)) << offset
            i += take
        }
        total += run
    }
    return bits, min(total-1, ACK_WINDOW), !r.failed
}
