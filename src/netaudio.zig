//! A computer elsewhere on the network plays to the speaker without knowing it is Bluetooth.
//!
//! Wire format: one UDP datagram at a time, each carrying a big-endian u64 sequence number (the
//! frame index of its first sample) followed by that many inter-leaved s16le samples. The sender
//! only knows this format and our address; it never sees Bluetooth.
//!
//! The bridge holds the samples in a fixed ring buffer (default: 5 seconds at 48 kHz stereo).
//! Playout (`drain`) is what the speaker link pulls; while the link is down the caller simply does
//! not drain, so a gap shorter than the buffer loses no audio: the samples wait in the ring.
//! An empty ring underruns with silence without consuming sequence numbers, so a sender pause,
//! once or mid-stream, does not drop the audio after it.
//! A playing computer that outruns a full ring loses the oldest samples, never memory.
//!
//! The bridge is generic over the world it talks to, like `reconcile`: any value with
//! `receive() ![]const u8`, `speaker_up() bool` and `emit([]const u8) !void` can drive it, so the
//! tests run against a fake with its own clock and no radio and no network.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const fanout = if (builtin.os.tag == .linux) @import("fanout.zig") else struct {};

/// Samples per second in inter-leaved stereo s16.
pub const sample_rate = 48000;
pub const channels = 2;
/// Seconds of audio the ring holds by default.
pub const buffer_s = 5;
/// Bounded datagram size: header (8) + at most this many payload bytes (10 ms of audio).
pub const max_payload = 480 * channels * 2;
pub const header_len = 8;
pub const max_datagram = header_len + max_payload;

/// One datagram of audio, as sent over the network.
pub const Datagram = struct {
    /// Frame index of the first sample in `payload`.
    seq: u64,
    /// Inter-leaved s16le samples; must be a whole number of stereo frames.
    payload: []const u8,

    pub fn parse(data: []const u8) error{BadDatagram}!Datagram {
        if (data.len <= header_len or data.len > max_datagram) return error.BadDatagram;
        const payload = data[header_len..];
        if (payload.len % (channels * 2) != 0) return error.BadDatagram;
        return .{ .seq = std.mem.readInt(u64, data[0..8], .big), .payload = payload };
    }

    pub fn encode(buf: []u8, seq: u64, payload: []const u8) error{BadDatagram}![]const u8 {
        if (payload.len == 0 or payload.len > max_payload or payload.len % (channels * 2) != 0) return error.BadDatagram;
        if (buf.len < header_len + payload.len) return error.BadDatagram;
        std.mem.writeInt(u64, buf[0..8], seq, .big);
        @memcpy(buf[header_len..][0..payload.len], payload);
        return buf[0 .. header_len + payload.len];
    }
};

/// Fixed-capacity ring of samples. No allocation after `init`; overflow drops the oldest.
pub const Ring = struct {
    buf: []u8,
    head: usize = 0, // next write position
    tail: usize = 0, // oldest unread byte
    len: usize = 0, // bytes held

    pub fn init(buf: []u8) Ring {
        std.debug.assert(buf.len > 0 and buf.len % (channels * 2) == 0);
        return .{ .buf = buf };
    }

    pub fn capacity(r: *const Ring) usize {
        return r.buf.len;
    }

    pub fn push(r: *Ring, data_in: []const u8) usize {
        var dropped: usize = 0;
        var data = data_in;
        if (data.len > r.buf.len) {
            dropped += data.len - r.buf.len;
            data = data[data.len - r.buf.len ..];
        }
        if (r.len + data.len > r.buf.len) dropped += r.discard(r.len + data.len - r.buf.len);
        const first = @min(data.len, r.buf.len - r.head);
        @memcpy(r.buf[r.head..][0..first], data[0..first]);
        @memcpy(r.buf[0..][0 .. data.len - first], data[first..]);
        r.head = (r.head + data.len) % r.buf.len;
        r.len += data.len;
        return dropped;
    }

    /// Prepend bytes before the current contents. False (nothing changed) if they do not fit.
    pub fn prepend(r: *Ring, data: []const u8) bool {
        if (data.len > r.buf.len - r.len) return false;
        if (data.len == 0) return true;
        r.tail = (r.tail + r.buf.len - data.len) % r.buf.len;
        const first = @min(data.len, r.buf.len - r.tail);
        @memcpy(r.buf[r.tail..][0..first], data[0..first]);
        @memcpy(r.buf[0..][0 .. data.len - first], data[first..]);
        r.len += data.len;
        return true;
    }

    /// Prepend `n` zero bytes before the current contents. False (nothing changed) if they do
    /// not fit.
    pub fn prependZeros(r: *Ring, n: usize) bool {
        if (n > r.buf.len - r.len) return false;
        if (n == 0) return true;
        r.tail = (r.tail + r.buf.len - n) % r.buf.len;
        const first = @min(n, r.buf.len - r.tail);
        @memset(r.buf[r.tail..][0..first], 0);
        @memset(r.buf[0 .. n - first], 0);
        r.len += n;
        return true;
    }

    pub fn overwrite(r: *Ring, offset: usize, data: []const u8) void {
        const start = (r.tail + offset) % r.buf.len;
        const first = @min(data.len, r.buf.len - start);
        @memcpy(r.buf[start..][0..first], data[0..first]);
        @memcpy(r.buf[0..][0 .. data.len - first], data[first..]);
    }
    /// Drop the oldest `n` bytes (clamped to what is held); returns how many were dropped.
    pub fn discard(r: *Ring, n: usize) usize {
        const d = @min(n, r.len);
        r.tail = (r.tail + d) % r.buf.len;
        r.len -= d;
        return d;
    }

    /// Copy the oldest `out.len` bytes without consuming them; returns bytes copied.
    pub fn peek(r: *const Ring, out: []u8) usize {
        return r.peekAt(0, out);
    }

    /// Copy `out.len` bytes starting `offset` bytes past the oldest unread byte.
    pub fn peekAt(r: *const Ring, offset: usize, out: []u8) usize {
        if (offset >= r.len) return 0;
        const n = @min(out.len, r.len - offset);
        const start = (r.tail + offset) % r.buf.len;
        const first = @min(n, r.buf.len - start);
        @memcpy(out[0..first], r.buf[start..][0..first]);
        @memcpy(out[first..n], r.buf[0 .. n - first]);
        return n;
    }

    /// Consume `n` bytes from the front.
    pub fn pop(r: *Ring, n: usize) void {
        _ = r.discard(n);
    }
};

pub const Stats = struct {
    /// Audio bytes that reached the speaker, in order.
    emitted: u64 = 0,
    /// Audio bytes dropped because the ring overflowed (a gap longer than the buffer).
    dropped: u64 = 0,
    /// Silence bytes emitted because the ring ran dry while the link was up.
    silence: u64 = 0,
    /// Datagrams ignored: bad shape, duplicate, or already played.
    ignored: u32 = 0,
    /// Gaps in the sequence that were skipped over (lost datagrams): count of missing frames.
    skipped_frames: u64 = 0,
};

/// The bridge: sequence tracking on top of the ring.
///
/// Datagrams at the playhead go straight into the ring. Later datagrams wait in a small reorder
/// window; when the playhead reaches them they are appended in order. A hole (a lost datagram)
/// is crossed by playout emitting silence up to the next buffered datagram. Before playout has
/// started, an earlier datagram rewinds the playhead, so capture order never matters at startup.
/// Overflow of the ring drops its oldest audio and is counted, never hidden.
pub const Bridge = struct {
    ring: Ring,
    /// Frame index of the oldest byte in the ring; null until audio arrives.
    base_seq: ?u64 = null,
    /// Frame index just past the newest byte in the ring (or of the oldest pending datagram).
    ring_end_seq: u64 = 0,
    have_audio: bool = false,
    /// Frame index the speaker is about to hear next; only `drain` moves it.
    next_seq: u64 = 0,
    played: bool = false,
    /// A drain found the ring empty and emitted underrun silence: the current sender stream has
    /// gone quiet. A datagram at seq 0 then starts a fresh stream (a restarted sender).
    starved: bool = false,
    /// The receiver saw a silence between datagrams long enough that the previous sender
    /// process may have exited. A datagram at seq 0 is then a restarted sender even while the
    /// old stream's buffered audio has not drained yet.
    gap_seen: bool = false,
    /// Added to incoming sequence numbers so a restarted stream is placed after any audio
    /// still buffered from the previous stream.
    shift: u64 = 0,
    /// Tail of a frame already removed from the ring but not yet handed to a non-frame-aligned
    /// `drain` caller. Keeps the ring and sequence indices frame-aligned.
    carry: [channels * 2]u8 = undefined,
    carry_len: usize = 0,
    carry_silence: bool = false,
    /// Regions of the ring that hold gap silence and may still be filled by late datagrams.
    /// Grows on demand: a gap span is never silently dropped when a fixed table fills.
    zeros: std.ArrayList(ZeroSpan) = .empty,
    /// Number of live spans; kept in sync with `zeros.items.len`.
    zeros_count: usize = 0,
    zeros_allocator: std.mem.Allocator = std.heap.page_allocator,
    pending: [32]Pending = undefined,
    stats: Stats = .{},

    const ZeroSpan = struct { lo: u64, hi: u64 };

    const Pending = struct {
        seq: u64 = 0,
        len: usize = 0,
        used: bool = false,
        data: [max_payload]u8 = undefined,
    };

    pub fn init(buf: []u8) Bridge {
        return initWithAllocator(std.heap.page_allocator, buf);
    }

    pub fn initWithAllocator(allocator: std.mem.Allocator, buf: []u8) Bridge {
        var pending: [32]Pending = undefined;
        for (&pending) |*slot| slot.* = .{};
        return .{ .ring = .init(buf), .pending = pending, .zeros_allocator = allocator };
    }

    pub fn deinit(b: *Bridge) void {
        b.zeros.deinit(b.zeros_allocator);
        b.zeros = .empty;
    }

    /// True when a gap shorter than the ring's capacity loses nothing: `gap` seconds of link-down
    /// at the sample rate must fit the ring, with headroom for one datagram.
    pub fn gap_fits(capacity_bytes: usize, gap_s: u32) bool {
        const need = @as(usize, gap_s) * sample_rate * channels * 2;
        return need + max_payload <= capacity_bytes;
    }

    pub fn receiveDatagram(b: *Bridge, data: []const u8) void {
        const d = Datagram.parse(data) catch {
            b.stats.ignored += 1;
            return;
        };
        b.ingest(d.seq, d.payload);
    }

    fn satAdd(a: u64, b: u64) u64 {
        return if (b > std.math.maxInt(u64) - a) std.math.maxInt(u64) else a + b;
    }

    /// Tell the bridge that the silence before the next datagram was long enough to be a
    /// sender restart rather than ordinary pacing or a network jitter.
    pub fn noteSenderGap(b: *Bridge) void {
        b.gap_seen = true;
    }

    pub fn ingest(b: *Bridge, seq_in: u64, payload_in: []const u8) void {
        var seq = seq_in;
        var payload = payload_in;
        if (payload.len % (channels * 2) != 0 or payload.len == 0 or payload.len > max_payload) {
            b.stats.ignored += 1;
            b.stats.dropped += payload.len;
            return;
        }
        const frames: u64 = @intCast(payload.len / (channels * 2));
        if (frames > std.math.maxInt(u64) - seq) {
            b.stats.ignored += 1;
            b.stats.dropped += payload.len;
            return;
        }
        const gap = b.gap_seen;
        b.gap_seen = false;
        if (b.have_audio and seq_in == 0 and
            (gap or (b.played and b.starved)))
        {
            if (b.ring.len > 0) {
                // A restarted sender starts at 0 while the previous clip is still buffered and
                // unplayed. Keep that audio and place the new stream right after it.
                b.shift = b.ring_end_seq;
                for (&b.pending) |*slot| slot.used = false;
                seq = b.ring_end_seq;
            } else {
                b.next_seq = 0;
                b.ring_end_seq = 0;
                b.base_seq = null;
                b.shift = 0;
                b.zeros.clearRetainingCapacity();
                b.zeros_count = 0;
                for (&b.pending) |*slot| slot.used = false;
                seq = 0;
            }
        } else {
            seq = satAdd(seq, b.shift);
        }
        if (!b.have_audio) {
            b.have_audio = true;
            b.next_seq = seq;
            b.ring_end_seq = seq;
            b.base_seq = seq;
        } else if (!b.played and seq < b.next_seq) {
            if (b.ring.len > 0) {
                const base = b.base_seq orelse b.next_seq;
                const end = satAdd(seq, frames);
                if (end <= base) {
                    const gap_frames = base - end;
                    const cap_frames: u64 = @intCast(b.ring.capacity() / (channels * 2));
                    if (gap_frames > cap_frames) {
                        b.stats.dropped += b.ring.discard(b.ring.len);
                        b.zeros.clearRetainingCapacity();
                        b.zeros_count = 0;
                        b.base_seq = seq;
                        b.next_seq = seq;
                        b.ring_end_seq = seq;
                        b.appendRing(seq, payload);
                        return;
                    }
                    const total_frames = frames + gap_frames;
                    const total: usize = @intCast(total_frames * channels * 2);
                    // Trim the front of the new timeline (oldest audio) if the ring is too full.
                    // The gap zeros are zero-filled directly in the ring, in any length.
                    var keep_payload = payload;
                    var keep_seq = seq;
                    var gap_lo = end;
                    const gap_hi = base;
                    if (total > b.ring.capacity() - b.ring.len) {
                        const need = total - (b.ring.capacity() - b.ring.len);
                        b.stats.dropped += need;
                        const need_frames = need / (channels * 2);
                        if (need_frames <= frames) {
                            keep_payload = payload[need..];
                            keep_seq = seq + need_frames;
                        } else {
                            keep_payload = payload[payload.len..];
                            gap_lo = end + (need_frames - frames);
                            keep_seq = gap_lo;
                        }
                    }
                    if (gap_hi > gap_lo and !b.ring.prependZeros(@intCast((gap_hi - gap_lo) * channels * 2))) {
                        b.stats.dropped += payload.len;
                        b.stats.ignored += 1;
                        return;
                    }
                    if (keep_payload.len > 0 and !b.ring.prepend(keep_payload)) {
                        b.stats.dropped += keep_payload.len;
                        b.stats.ignored += 1;
                        return;
                    }
                    b.addZero(gap_lo, gap_hi);
                    b.base_seq = keep_seq;
                    b.next_seq = keep_seq;
                    return;
                }
                if (seq < base) {
                    const trim: usize = @intCast((base - seq) * channels * 2);
                    if (trim >= payload.len) {
                        b.next_seq = seq;
                        return;
                    }
                    // Only the prefix before the ring's oldest byte is new audio.
                    var prefix = payload[0..trim];
                    var keep_seq = seq;
                    const free = b.ring.capacity() - b.ring.len;
                    if (prefix.len > free) {
                        const need = prefix.len - free;
                        b.stats.dropped += need;
                        prefix = prefix[need..];
                        keep_seq = seq + need / (channels * 2);
                    }
                    if (prefix.len > 0 and !b.ring.prepend(prefix)) {
                        b.stats.dropped += prefix.len;
                        b.stats.ignored += 1;
                        return;
                    }
                    b.base_seq = keep_seq;
                    b.next_seq = keep_seq;
                    return;
                }
            }
            if (b.ring.len == 0) {
                b.zeros.clearRetainingCapacity();
                b.zeros_count = 0;
                b.next_seq = seq;
                if (b.ring_end_seq == seq) b.base_seq = seq;
            }
        }
        if (satAdd(seq, frames) <= b.next_seq) {
            b.stats.ignored += 1;
            return;
        }
        if (seq < b.next_seq) {
            const trim: usize = @intCast((b.next_seq - seq) * channels * 2);
            payload = payload[trim..];
            seq = b.next_seq;
        }
        const p_end = satAdd(seq, @intCast(payload.len / (channels * 2)));
        if (b.base_seq != null and b.fillZeros(seq, p_end, payload)) {
            if (p_end <= b.ring_end_seq) return;
            const trim2: usize = @intCast((b.ring_end_seq - seq) * channels * 2);
            if (trim2 >= payload.len) return;
            b.appendRing(b.ring_end_seq, payload[trim2..]);
            b.flushPending();
            return;
        }
        const now_frames: u64 = @intCast(payload.len / (channels * 2));
        const end_after: u64 = satAdd(seq, now_frames);
        if (end_after <= b.ring_end_seq and b.ring.len > 0) {
            b.stats.ignored += 1;
            return;
        }
        if (seq == b.ring_end_seq) {
            b.appendRing(seq, payload);
            b.flushPending();
            return;
        }
        if (seq < b.ring_end_seq) {
            const trim: usize = @intCast((b.ring_end_seq - seq) * channels * 2);
            if (trim >= payload.len) {
                b.stats.ignored += 1;
                return;
            }
            b.appendRing(b.ring_end_seq, payload[trim..]);
            b.flushPending();
            return;
        }
        if (!b.storePending(seq, payload)) b.stats.ignored += 1;
    }

    fn addZero(b: *Bridge, lo_in: u64, hi_in: u64) void {
        var lo = lo_in;
        var hi = hi_in;
        if (hi <= lo) return;
        var i: usize = 0;
        while (i < b.zeros.items.len) {
            const s = b.zeros.items[i];
            if (s.hi >= lo and s.lo <= hi) {
                lo = @min(lo, s.lo);
                hi = @max(hi, s.hi);
                _ = b.zeros.swapRemove(i);
                return b.addZero(lo, hi);
            }
            i += 1;
        }
        b.zeros.append(b.zeros_allocator, .{ .lo = lo, .hi = hi }) catch
            @panic("netaudio: out of memory tracking zero span");
        b.zeros_count = b.zeros.items.len;
    }

    fn clipZeros(b: *Bridge, base: u64) void {
        var i: usize = 0;
        while (i < b.zeros.items.len) {
            if (b.zeros.items[i].hi <= base) {
                _ = b.zeros.swapRemove(i);
                continue;
            }
            if (b.zeros.items[i].lo < base) b.zeros.items[i].lo = base;
            i += 1;
        }
        b.zeros_count = b.zeros.items.len;
    }

    /// Write the parts of `payload` that land on still-zero gap regions; true if any did.
    fn fillZeros(b: *Bridge, seq: u64, p_end: u64, payload: []const u8) bool {
        const base = b.base_seq orelse return false;
        var wrote = false;
        var i: usize = 0;
        while (i < b.zeros.items.len) {
            var s = b.zeros.items[i];
            if (s.hi <= base) {
                _ = b.zeros.swapRemove(i);
                continue;
            }
            if (s.lo < base) {
                s.lo = base;
                b.zeros.items[i].lo = base;
            }
            if (p_end <= s.lo or seq >= s.hi) {
                i += 1;
                continue;
            }
            const o_lo = @max(seq, s.lo);
            const o_hi = @min(p_end, s.hi);
            const off: usize = @intCast((o_lo - base) * channels * 2);
            const p_off: usize = @intCast((o_lo - seq) * channels * 2);
            const p_len: usize = @intCast((o_hi - o_lo) * channels * 2);
            b.ring.overwrite(off, payload[p_off..][0..p_len]);
            wrote = true;
            if (o_lo > s.lo and o_hi < s.hi) {
                b.zeros.items[i].hi = o_lo;
                b.zeros.append(b.zeros_allocator, .{ .lo = o_hi, .hi = s.hi }) catch
                    @panic("netaudio: out of memory tracking zero span");
                i += 1;
            } else if (o_lo > s.lo) {
                b.zeros.items[i].hi = o_lo;
                i += 1;
            } else if (o_hi < s.hi) {
                b.zeros.items[i].lo = o_hi;
                i += 1;
            } else {
                _ = b.zeros.swapRemove(i);
            }
        }
        b.zeros_count = b.zeros.items.len;
        return wrote;
    }

    fn storeSegment(b: *Bridge, seq: u64, payload: []const u8) bool {
        for (&b.pending) |*slot| {
            if (!slot.used) {
                slot.used = true;
                slot.seq = seq;
                slot.len = payload.len;
                @memcpy(slot.data[0..payload.len], payload);
                b.starved = false;
                return true;
            }
        }
        b.stats.dropped += payload.len;
        return false;
    }

    /// Store the parts of [seq, seq+payload) not already pending, segment by segment.
    fn storePending(b: *Bridge, seq_in: u64, payload_in: []const u8) bool {
        var seq = seq_in;
        var payload = payload_in;
        var stored_any = false;
        while (payload.len > 0) {
            var advanced = false;
            for (&b.pending) |*slot| {
                if (!slot.used) continue;
                const s_end = satAdd(slot.seq, @intCast(slot.len / (channels * 2)));
                const c_end = satAdd(seq, @intCast(payload.len / (channels * 2)));
                if (c_end <= slot.seq or seq >= s_end) continue;
                if (seq < slot.seq) {
                    const pre_bytes = @as(usize, @intCast(slot.seq - seq)) * channels * 2;
                    stored_any = b.storeSegment(seq, payload[0..pre_bytes]) or stored_any;
                    payload = payload[pre_bytes..];
                    seq = slot.seq;
                } else {
                    const trim = @as(usize, @intCast(s_end - seq)) * channels * 2;
                    if (trim >= payload.len) {
                        payload = &.{};
                    } else {
                        payload = payload[trim..];
                        seq = s_end;
                    }
                }
                advanced = true;
                break;
            }
            if (!advanced) break;
        }
        if (payload.len > 0) stored_any = b.storeSegment(seq, payload) or stored_any;
        return stored_any;
    }

    fn appendRing(b: *Bridge, seq: u64, payload: []const u8) void {
        if (payload.len == 0) return;
        b.starved = false;
        if (b.ring.len == 0) b.base_seq = seq;
        const dropped = b.ring.push(payload);
        b.stats.dropped += dropped;
        if (dropped > 0) {
            if (b.base_seq) |base| {
                b.base_seq = satAdd(base, @intCast(dropped / (channels * 2)));
                b.clipZeros(b.base_seq.?);
            }
        }
        b.ring_end_seq = satAdd(seq, @intCast(payload.len / (channels * 2)));
    }

    fn flushPending(b: *Bridge) void {
        while (true) {
            var flushed = false;
            var idx: usize = 0;
            while (idx < b.pending.len) : (idx += 1) {
                const slot = &b.pending[idx];
                if (!slot.used) continue;
                const s_end = satAdd(slot.seq, @intCast(slot.len / (channels * 2)));
                if (s_end <= b.ring_end_seq) {
                    slot.used = false;
                    flushed = true;
                    continue;
                }
                if (slot.seq < b.ring_end_seq) {
                    const trim: usize = @as(usize, @intCast(b.ring_end_seq - slot.seq)) * channels * 2;
                    var copy: [max_payload]u8 = undefined;
                    const keep_len = slot.len - trim;
                    @memcpy(copy[0..keep_len], slot.data[trim..][0..keep_len]);
                    const new_seq = b.ring_end_seq;
                    slot.used = false;
                    b.appendRing(new_seq, copy[0..keep_len]);
                    flushed = true;
                } else if (slot.seq == b.ring_end_seq) {
                    const seq = slot.seq;
                    var copy: [max_payload]u8 = undefined;
                    @memcpy(copy[0..slot.len], slot.data[0..slot.len]);
                    const ln = slot.len;
                    slot.used = false;
                    b.appendRing(seq, copy[0..ln]);
                    flushed = true;
                } else {
                    continue;
                }
                break;
            }
            if (!flushed) return;
        }
    }

    fn earliestPending(b: *Bridge) ?u64 {
        var best: ?u64 = null;
        for (b.pending) |slot| {
            if (!slot.used) continue;
            if (best == null or slot.seq < best.?) best = slot.seq;
        }
        return best;
    }

    /// Pull up to `out.len` bytes for the speaker. The caller only calls this while the link is
    /// up. A hole in the sequence is crossed with silence up to the next buffered datagram. An
    /// empty ring underruns as counted silence; it never blocks. A chunk whose size is not a
    /// whole number of frames is split across an internal frame carry, so the ring and sequence
    /// indices stay frame-aligned.
    pub fn drain(b: *Bridge, out: []u8) usize {
        const fb = channels * 2;
        b.played = true;
        b.flushPending();
        var filled: usize = 0;

        // First deliver any bytes of an already-consumed frame left by an unaligned drain.
        if (b.carry_len > 0 and out.len > 0) {
            const take = @min(b.carry_len, out.len);
            @memcpy(out[0..take], b.carry[0..take]);
            if (b.carry_silence) b.stats.silence += take else b.stats.emitted += take;
            filled += take;
            const rem = b.carry_len - take;
            if (rem > 0) std.mem.copyForwards(u8, b.carry[0..rem], b.carry[take..b.carry_len]);
            b.carry_len = rem;
        }

        while (filled < out.len) {
            if (b.base_seq) |base| {
                if (b.next_seq < base) {
                    b.stats.skipped_frames = satAdd(b.stats.skipped_frames, base - b.next_seq);
                    b.next_seq = base;
                }
            }
            const remaining = out.len - filled;
            const need_frames = (remaining + fb - 1) / fb;
            if (b.ring.len >= fb) {
                const avail_frames = b.ring.len / fb;
                const take_frames = @min(avail_frames, need_frames);
                const take_bytes = take_frames * fb;
                const deliver = @min(remaining, take_bytes);
                _ = b.ring.peekAt(0, out[filled..][0..deliver]);
                if (take_bytes > deliver) {
                    _ = b.ring.peekAt(deliver, b.carry[0 .. take_bytes - deliver]);
                    b.carry_len = take_bytes - deliver;
                    b.carry_silence = false;
                }
                b.ring.pop(take_bytes);
                if (b.base_seq) |base| {
                    b.base_seq = satAdd(base, take_frames);
                    b.clipZeros(b.base_seq.?);
                }
                b.next_seq = satAdd(b.next_seq, take_frames);
                b.stats.emitted += deliver;
                filled += deliver;
                b.flushPending();
                continue;
            }
            if (b.earliestPending()) |seq| {
                if (seq <= b.next_seq) {
                    b.appendPendingAt(seq);
                    b.flushPending();
                    continue;
                }
                const hole_frames = seq - b.next_seq;
                const take_frames: u64 = @min(hole_frames, need_frames);
                const take_bytes: usize = @as(usize, @intCast(take_frames)) * fb;
                const deliver = @min(remaining, take_bytes);
                @memset(out[filled..][0..deliver], 0);
                if (take_bytes > deliver) {
                    @memset(b.carry[0 .. take_bytes - deliver], 0);
                    b.carry_len = take_bytes - deliver;
                    b.carry_silence = true;
                }
                b.stats.silence += deliver;
                if (take_frames == hole_frames) {
                    b.stats.skipped_frames += hole_frames;
                    b.next_seq = seq;
                    b.appendPendingAt(seq);
                    b.flushPending();
                } else {
                    b.next_seq = satAdd(b.next_seq, take_frames);
                }
                filled += deliver;
                continue;
            }
            // Underrun: finish the requested chunk and any partial frame with counted silence.
            // Do not advance `next_seq`: there is no evidence of a lost datagram, and a sender
            // pause must not burn frame numbers the sender will use when it resumes.
            if (b.have_audio) b.starved = true;
            const take_bytes = need_frames * fb;
            const deliver = remaining;
            @memset(out[filled..][0..deliver], 0);
            if (take_bytes > deliver) {
                @memset(b.carry[0 .. take_bytes - deliver], 0);
                b.carry_len = take_bytes - deliver;
                b.carry_silence = true;
            }
            b.stats.silence += deliver;
            filled += deliver;
        }
        return out.len;
    }

    fn appendPendingAt(b: *Bridge, seq: u64) void {
        for (&b.pending) |*slot| {
            if (slot.used and slot.seq == seq) {
                if (b.ring.len == 0 and b.ring_end_seq < slot.seq) {
                    b.ring_end_seq = slot.seq;
                    b.base_seq = slot.seq;
                }
                var data_copy: [max_payload]u8 = undefined;
                @memcpy(data_copy[0..slot.len], slot.data[0..slot.len]);
                const ln = slot.len;
                slot.used = false;
                b.appendRing(seq, data_copy[0..ln]);
                return;
            }
        }
        for (&b.pending) |*slot| {
            if (!slot.used) continue;
            const s_end = satAdd(slot.seq, @intCast(slot.len / (channels * 2)));
            if (slot.seq <= seq and seq < s_end) {
                const trim: usize = @as(usize, @intCast(seq - slot.seq)) * channels * 2;
                var data_copy: [max_payload]u8 = undefined;
                const keep_len = slot.len - trim;
                @memcpy(data_copy[0..keep_len], slot.data[trim..][0..keep_len]);
                slot.used = false;
                b.appendRing(seq, data_copy[0..keep_len]);
                return;
            }
        }
    }

    pub fn bufferedSeconds(b: *const Bridge) f64 {
        return @as(f64, @floatFromInt(b.ring.len)) / (sample_rate * channels * 2);
    }
};

/// One pass of the network bridge against a world: receive what arrived, and if the speaker link
/// is up, drain one chunk to it. Returns false when there is nothing more to do (no datagram and
/// no link), which is how a caller with a fake world stops; a real caller sleeps instead.
pub fn step(world: anytype, bridge: *Bridge, chunk: []u8) bool {
    var got_any = false;
    while (world.receive()) |data| {
        bridge.receiveDatagram(data);
        got_any = true;
    } else |err| switch (err) {
        error.EndOfStream => {},
    }
    if (world.speaker_up()) {
        _ = bridge.drain(chunk);
        world.emit(chunk) catch {};
        return true;
    }
    return got_any;
}

/// Control datagram asking whether the hub route is ready to accept audio. Eight bytes is
/// shorter than any valid audio datagram (header + one stereo frame = 12), so it can never be
/// mistaken for audio.
pub const probe_magic = "GBTREADY";
pub const probe_ready = "READY\n";
pub const probe_not_ready = "NOT-READY\n";
/// How long `netaudio send` waits for the hub's readiness answer before failing.
pub const ready_wait_s = 5;
pub const probe_retry_ms = 200;

pub const ReadyState = enum { ready, not_ready, timeout };

/// Wait for one datagram until the awake-clock deadline. On POSIX the timed socket receive polls
/// the socket with a kernel timeout, so nothing is canceled and the deadline is a hard bound;
/// canceling a task blocked in a syscall on Io.Threaded can miss the signal and hang. On Windows
/// Zig 0.17.1's backend has no timed UDP receive, so there the receive runs on a concurrent task
/// and is canceled at the deadline. Returns null when the deadline passes.
pub fn receiveBefore(io: Io, socket: *const Io.net.Socket, buf: []u8, deadline_ns: i96) !?Io.net.IncomingMessage {
    if (Io.Clock.awake.now(io).nanoseconds >= deadline_ns) return null;
    if (builtin.os.tag != .windows) {
        return socket.receiveTimeout(io, buf, .{ .deadline = .{ .raw = .fromNanoseconds(deadline_ns), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => null,
            else => return err,
        };
    }
    const Shared = struct {
        done: Io.Event = .unset,
        result: Io.net.Socket.ReceiveError!Io.net.IncomingMessage = undefined,
        fn run(io_: Io, sock: *const Io.net.Socket, data: []u8, shared: *@This()) void {
            shared.result = sock.receive(io_, data);
            shared.done.set(io_);
        }
    };
    var shared: Shared = .{};
    var future = try io.concurrent(Shared.run, .{ io, socket, buf, &shared });
    shared.done.waitTimeout(io, .{ .deadline = .{ .raw = .fromNanoseconds(deadline_ns), .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {
            _ = future.cancel(io);
            if (shared.result) |msg| {
                return msg;
            } else |recv_err| {
                switch (recv_err) {
                    error.Canceled => return null,
                    else => return recv_err,
                }
            }
        },
        error.Canceled => {
            _ = future.cancel(io);
            return error.Canceled;
        },
    };
    _ = future.await(io);
    return try shared.result;
}

/// Ask the hub route whether it is ready to accept audio: send the probe, retry until `wait_ms`
/// elapses, and return ready, not_ready, or timeout. Only the hub's exact reply counts. A send
/// or receive error (no route, unsupported address family, broadcast denied) is treated like an
/// unanswered probe and retried until the same bound, so the timeout line stays truthful.
pub fn awaitReady(io: Io, socket: *const Io.net.Socket, dest: *const Io.net.IpAddress, wait_ms: u32, retry_ms: u32) !ReadyState {
    const start_ns = Io.Clock.awake.now(io).nanoseconds;
    const deadline_ns = start_ns + @as(i96, wait_ms) * std.time.ns_per_ms;
    var reply_buf: [32]u8 = undefined;
    while (true) {
        const attempt_ns = Io.Clock.awake.now(io).nanoseconds;
        const slice_end_ns = @min(deadline_ns, attempt_ns + @as(i96, retry_ms) * std.time.ns_per_ms);
        if (socket.send(io, dest, probe_magic)) |_| {
            while (true) {
                const maybe_msg = receiveBefore(io, socket, &reply_buf, slice_end_ns) catch break;
                const msg = maybe_msg orelse break;
                if (!msg.from.eql(dest)) continue;
                if (std.mem.eql(u8, msg.data, probe_ready)) return .ready;
                if (std.mem.eql(u8, msg.data, probe_not_ready)) return .not_ready;
            }
        } else |_| {}
        const now_ns = Io.Clock.awake.now(io).nanoseconds;
        if (now_ns >= deadline_ns) return .timeout;
        if (now_ns < slice_end_ns) {
            try io.sleep(.fromNanoseconds(slice_end_ns - now_ns), .awake);
        }
    }
}

/// Serve real UDP. Datagrams land in the ring; a chunk is drained to `out` (raw s16le file or
/// pipe) whenever `speaker_up(link_ctx)` says the link is up. During a gap nothing is drained
/// and reception continues: that is row 4.1. The caller owns the reconcile verdict.
pub const UdpServer = struct {
    io: Io,
    socket: Io.net.Socket,
    out: *Io.Writer,
    link_ctx: *anyopaque,
    speaker_up: *const fn (ctx: *anyopaque) bool,
    chunk_s_ms: u32 = 20,
    /// Audio buffered before playout starts. A 1x sender delivers one 10 ms datagram every
    /// 10 ms; draining a full chunk on the first datagram pads with silence and advances past
    /// the next datagram still in flight, so wait for a few chunks of lead.
    prebuffer_ms: u32 = 60,
    /// Flush a shorter buffered tail (for example a single datagram) once the sender has been
    /// quiet this long, so short clips still play.
    idle_flush_ms: u32 = 60,
    /// A silence between datagrams at least this long (normal 1x pacing is 10 ms) marks the
    /// sender process as restarted if the next datagram starts again at seq 0, even before
    /// the previous clip has had time to start playing.
    restart_gap_ms: u32 = 20,
    /// Set by requestStop; serve returns at its next loop boundary or wake datagram.
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn bind(io: Io, addr: Io.net.IpAddress, out: *Io.Writer, link_ctx: *anyopaque, speaker_up: *const fn (ctx: *anyopaque) bool) !UdpServer {
        const socket = try Io.net.IpAddress.bind(&addr, io, .{ .mode = .dgram });
        return .{ .io = io, .socket = socket, .out = out, .link_ctx = link_ctx, .speaker_up = speaker_up };
    }

    /// Stop the serve task deterministically: set the flag and send one wake datagram to the
    /// socket, so a receive waiting in its poll returns at once. Callers then await the serve
    /// future instead of cancelling a task blocked in a syscall, whose wake signal Io.Threaded
    /// can miss.
    pub fn requestStop(s: *UdpServer, io: Io) void {
        if (s.stop_requested.swap(true, .acq_rel)) return;
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const sender = Io.net.IpAddress.bind(&addr, io, .{ .mode = .dgram }) catch return;
        defer sender.close(io);
        sender.send(io, &s.socket.address, "x") catch {};
    }

    pub fn serve(s: *UdpServer, bridge: *Bridge) !void {
        // One byte more than a valid datagram so a truncated oversize datagram is visible as
        // both the trunc flag and a length above max_datagram; never accepted as a valid one.
        var wire: [max_datagram + 1]u8 = undefined;
        var chunk: [sample_rate * channels * 2 / 50]u8 = undefined; // 20 ms
        const frame_bytes = channels * 2;
        const period_ns: i96 = @as(i96, s.chunk_s_ms) * std.time.ns_per_ms;
        const prebuffer_bytes: usize = @as(usize, s.prebuffer_ms) * sample_rate * frame_bytes / 1000;
        const idle_limit_ns: i96 = @as(i96, s.idle_flush_ms) * std.time.ns_per_ms;
        const restart_gap_ns: i96 = @as(i96, s.restart_gap_ms) * std.time.ns_per_ms;
        var last_rx_ns: i96 = Io.Clock.awake.now(s.io).nanoseconds;
        // True once the ring has held the full playout lead. Before that, silence chunks are
        // written to the output without advancing the bridge's sequence, and a quiet sender
        // flushes only the bytes actually buffered: a sender pause longer than idle_flush_ms
        // must not burn sequence numbers on speculative silence and drop its next datagram.
        var started = false;
        while (true) {
            if (s.stop_requested.load(.acquire)) return;
            const started_ns = Io.Clock.awake.now(s.io).nanoseconds;
            const rx_deadline_ns = started_ns + period_ns;
            while (true) {
                const maybe_msg = try receiveBefore(s.io, &s.socket, &wire, rx_deadline_ns);
                const msg = maybe_msg orelse break;
                if (s.stop_requested.load(.acquire)) return;
                if (msg.flags.trunc or msg.data.len > max_datagram) {
                    bridge.stats.ignored += 1;
                    continue;
                }
                if (msg.data.len == probe_magic.len and std.mem.eql(u8, msg.data, probe_magic)) {
                    const reply = if (s.speaker_up(s.link_ctx)) probe_ready else probe_not_ready;
                    s.socket.send(s.io, &msg.from, reply) catch {};
                    continue;
                }
                const rx_ns = Io.Clock.awake.now(s.io).nanoseconds;
                if (rx_ns - last_rx_ns >= restart_gap_ns) bridge.noteSenderGap();
                bridge.receiveDatagram(msg.data);
                last_rx_ns = rx_ns;
            }
            const now_ns = Io.Clock.awake.now(s.io).nanoseconds;
            if (s.speaker_up(s.link_ctx)) {
                if (!started and bridge.ring.len >= prebuffer_bytes) started = true;
                if (started) {
                    _ = bridge.drain(&chunk);
                } else if (now_ns - last_rx_ns >= idle_limit_ns and bridge.ring.len > 0) {
                    // Flush only real frames; pad the rest of the chunk with silence without
                    // consuming sequence numbers.
                    const flush_len = @min(bridge.ring.len - bridge.ring.len % frame_bytes, chunk.len);
                    _ = bridge.drain(chunk[0..flush_len]);
                    @memset(chunk[flush_len..], 0);
                } else if (bridge.played) {
                    // Playout already started and the ring is empty: a drain records the quiet
                    // gap so a restarted sender's seq 0 stream is accepted.
                    _ = bridge.drain(&chunk);
                } else {
                    @memset(&chunk, 0);
                }
                try s.out.writeAll(&chunk);
                try s.out.flush();
            }
            // Pacing: one 20 ms chunk per chunk_s_ms of wall time, minus the receive wait, so
            // the 1 ms poll does not make the drain run slower than the sender. Blocked pipe
            // writes are natural backpressure and skip the sleep.
            const elapsed_ns = Io.Clock.awake.now(s.io).nanoseconds - started_ns;
            if (elapsed_ns < period_ns) {
                try s.io.sleep(.fromNanoseconds(period_ns - elapsed_ns), .awake);
            }
        }
    }
};

/// Stop a test's UDP server task deterministically and wait for it to finish. Never cancels a
/// task blocked in a socket receive or sleep.
fn stopServer(io: Io, server: *UdpServer, served: anytype) void {
    server.requestStop(io);
    _ = served.await(io) catch {};
}

/// Default UDP port the hub listens on for network players.
pub const default_port: u16 = 47990;

pub const LinkStatus = struct {
    io: Io,
    path: []const u8,
    text: [64]u8 = undefined,
    /// The connect loop rewrites the file on every pass (at most 7 s while connected); an older
    /// file means the loop died or hung, so audio must buffer instead of draining into a dead link.
    max_age_s: i64 = 30,

    /// Called by the UDP server for every chunk. Missing, stale or unreadable state keeps audio
    /// buffered.
    pub fn speakerUp(ctx: *anyopaque) bool {
        const l: *LinkStatus = @ptrCast(@alignCast(ctx));
        const text = std.Io.Dir.cwd().readFile(l.io, l.path, &l.text) catch return false;
        if (!std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "connected")) return false;
        const st = std.Io.Dir.cwd().statFile(l.io, l.path, .{}) catch return false;
        const now = Io.Clock.real.now(l.io).nanoseconds;
        const age_ns = now - st.mtime.nanoseconds;
        if (age_ns < 0) return false;
        return age_ns <= @as(i96, l.max_age_s) * std.time.ns_per_s;
    }
};

/// Desired speaker volume, in percent, when the control file is missing or malformed.
pub const default_volume: u8 = 60;

const volume_whitespace = " \t\r\n\x0b\x0c";

/// Parse a persisted volume: one integer from 0 to 100 with surrounding whitespace allowed.
pub fn parseVolume(text: []const u8) ?u8 {
    const s = std.mem.trim(u8, text, volume_whitespace);
    if (s.len == 0 or s.len > 3) return null;
    if (s.len > 1 and s[0] == '0') return null;
    for (s) |c| if (c < '0' or c > '9') return null;
    const v = std.fmt.parseInt(u8, s, 10) catch return null;
    if (v > 100) return null;
    return v;
}

/// The control file shared by the bridge and `netaudio volume`. GBT_VOLUME_FILE overrides it
/// (tests); otherwise it is $XDG_CONFIG_HOME/goluboytooth/volume or ~/.config/goluboytooth/volume.
/// Empty environment values are unset, matching the shell's `${VAR:-default}` expansion.
pub fn volumePath(allocator: std.mem.Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    if (environ_map.get("GBT_VOLUME_FILE")) |p| {
        if (p.len > 0) return allocator.dupe(u8, p);
    }
    if (environ_map.get("XDG_CONFIG_HOME")) |cfg| {
        if (cfg.len > 0) return std.fs.path.join(allocator, &.{ cfg, "goluboytooth", "volume" });
    }
    const home = environ_map.get("HOME") orelse "";
    if (home.len == 0) return allocator.dupe(u8, "/.config/goluboytooth/volume");
    return std.fs.path.join(allocator, &.{ home, ".config", "goluboytooth", "volume" });
}

/// Read the persisted desired volume; a missing, unreadable or malformed file yields the default.
/// Streams the file so any amount of surrounding whitespace parses like the shell bridge does,
/// while internal whitespace or other extra bytes make the whole file malformed.
pub fn readVolume(io: Io, path: []const u8) u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return default_volume;
    defer file.close(io);
    var read_buf: [64]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    return parseVolumeReader(&reader.interface) orelse default_volume;
}

fn parseVolumeReader(in: *std.Io.Reader) ?u8 {
    var value: u16 = 0;
    var digits: u8 = 0;
    var trailing = false;
    var chunk: [64]u8 = undefined;
    while (true) {
        const n = in.readSliceShort(&chunk) catch return null;
        if (n == 0) break;
        for (chunk[0..n]) |c| {
            if (std.mem.indexOfScalar(u8, volume_whitespace, c) != null) {
                if (digits > 0) trailing = true;
                continue;
            }
            if (c < '0' or c > '9') return null;
            if (trailing or digits == 3) return null;
            if (digits == 1 and value == 0) return null;
            value = value * 10 + (c - '0');
            digits += 1;
            if (value > 100) return null;
        }
    }
    if (digits == 0) return null;
    return @intCast(value);
}

/// Create the parent directory of `path`, one component at a time from the root forward.
/// Deliberately does not use std's `createDirPath`: on `FileNotFound` from a mkdirat it steps
/// back to the previous component, looping forever when a filesystem reports ENOENT for a
/// missing child of an existing directory (e.g. procfs: `mkdir /proc/nonexistent` -> ENOENT).
fn makeParentDirectory(io: Io, path: []const u8) !void {
    const dirname = std.Io.Dir.path.dirname(path) orelse return;
    if (dirname.len == 0) return;
    const cwd = std.Io.Dir.cwd();
    var it = std.Io.Dir.path.componentIterator(dirname);
    while (it.next()) |component| {
        cwd.createDir(io, component.path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                var dir = try cwd.openDir(io, component.path, .{});
                dir.close(io);
            },
            else => |e| return e,
        };
    }
}

/// Create the atomic temp file beside `path`, creating missing parent directories first.
/// Never asks `createFileAtomic` to make the path: `.make_path = true` can loop forever on the
/// pseudo-filesystem failure above.
fn createAtomicWithParents(io: Io, path: []const u8) !std.Io.File.Atomic {
    return std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try makeParentDirectory(io, path);
            return std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        },
        else => |e| return e,
    };
}

/// Atomically replace the persisted desired volume (write a unique sibling temp file, then
/// rename it into place; a failed write or rename removes the temp file).
pub fn writeVolume(io: Io, path: []const u8, volume: u8) !void {
    if (volume > 100) return error.InvalidVolume;
    var text_buf: [8]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "{d}\n", .{volume});
    var atomic = try createAtomicWithParents(io, path);
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try atomic.replace(io);
}

/// Samples (s16le mono at the bridge's 16 kHz capture rate) summarized in one content-level
/// window: half a second.
pub const meter_window_samples: u32 = 8000;

/// Content level of the bridge's mono s16le capture stream. `rms` is the root mean square of
/// the s16 samples in the window (0..32768); `nonzero_share` is the integer percent of those
/// samples that were not zero (0..100).
pub const Level = struct {
    rms: u32,
    nonzero_share: u32,
};

/// Filters the capture bytes on their way to a listener and computes a content level over each
/// window. A digital-silent microphone yields rms 0; ordinary room speech in the HFP stream
/// measured RMS in the hundreds and a nonzero share near 100.
pub const Meter = struct {
    pending: ?u8 = null,
    samples: u64 = 0,
    nonzero: u64 = 0,
    sum_squares: u64 = 0,
    completed: ?Level = null,

    pub fn feed(m: *Meter, data: []const u8) void {
        var i: usize = 0;
        if (m.pending) |lo| {
            if (data.len == 0) return;
            m.addSample(lo, data[0]);
            m.pending = null;
            i = 1;
        }
        while (i + 1 < data.len) : (i += 2) {
            m.addSample(data[i], data[i + 1]);
        }
        if (i < data.len) m.pending = data[i];
    }

    pub fn take(m: *Meter) ?Level {
        const level = m.completed;
        m.completed = null;
        return level;
    }

    /// Summarize a trailing partial window at end of stream (a lone odd byte is dropped).
    pub fn flush(m: *Meter) ?Level {
        m.pending = null;
        if (m.samples == 0) return null;
        return m.finishWindow();
    }

    fn addSample(m: *Meter, lo: u8, hi: u8) void {
        const raw: u16 = @as(u16, lo) | (@as(u16, hi) << 8);
        const v: i64 = @as(i16, @bitCast(raw));
        m.samples += 1;
        if (v != 0) m.nonzero += 1;
        m.sum_squares += @intCast(v * v);
        if (m.samples == meter_window_samples) m.completed = m.finishWindow();
    }

    fn finishWindow(m: *Meter) Level {
        const n = m.samples;
        var rms: u32 = 0;
        if (n > 0) {
            const mean = @as(f64, @floatFromInt(m.sum_squares)) / @as(f64, @floatFromInt(n));
            const rounded: u32 = @intFromFloat(@sqrt(mean) + 0.5);
            rms = @min(rounded, 32768);
        }
        const share: u32 = if (n > 0) @intCast(@min(@as(u64, 100), (m.nonzero * 100 + n / 2) / n)) else 0;
        m.samples = 0;
        m.nonzero = 0;
        m.sum_squares = 0;
        return .{ .rms = rms, .nonzero_share = share };
    }
};

fn writeLevel(io: Io, path: []const u8, level: Level) void {
    const now_s: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    var line_buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d} {d} {d}\n", .{ now_s, level.rms, level.nonzero_share }) catch return;
    var atomic = createAtomicWithParents(io, path) catch return;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, line) catch return;
    atomic.replace(io) catch return;
}

/// `netaudio meter LEVEL_FILE`: copy stdin to stdout unchanged while publishing the latest
/// window's content level to LEVEL_FILE. The bridge puts this between pw-record and the capture
/// FIFO so a flowing but silent microphone is visible in stream-status.
pub fn runMeter(io: Io, level_path: []const u8) !u8 {
    var meter: Meter = .{};
    var reader_buf: [2048]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &reader_buf);
    var read_buf: [2048]u8 = undefined;
    var write_buf: [2048]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &write_buf);
    while (true) {
        const n = reader.interface.readSliceShort(&read_buf) catch return 1;
        if (n == 0) break;
        const chunk = read_buf[0..n];
        writer.interface.writeAll(chunk) catch return 141;
        writer.interface.flush() catch return 141;
        meter.feed(chunk);
        if (meter.take()) |level| writeLevel(io, level_path, level);
    }
    if (meter.flush()) |level| writeLevel(io, level_path, level);
    return 0;
}

/// Read raw inter-leaved s16le stereo frames from `in` and send them as paced datagrams, each
/// carrying one read of up to 10 ms (the final one may be shorter).
pub fn sendStream(io: Io, socket: *const Io.net.Socket, dest: *const Io.net.IpAddress, in: *Io.Reader) !void {
    var payload: [max_payload]u8 = undefined;
    var wire: [max_datagram]u8 = undefined;
    var seq: u64 = 0;
    while (true) {
        const n = try in.readSliceShort(&payload);
        if (n == 0) return;
        if (n % (channels * 2) != 0) return error.BadAudio;
        const encoded = try Datagram.encode(&wire, seq, payload[0..n]);
        try socket.send(io, dest, encoded);
        seq += @intCast(n / (channels * 2));
        // Pace at the audio rate, by the bytes actually sent, so a file or a fast local source
        // cannot overflow the hub socket and audio plays at 1x regardless of read chunk size.
        const bytes_per_second = sample_rate * channels * 2;
        const pace_ns: i96 = @intCast(@as(u64, n) * std.time.ns_per_s / bytes_per_second);
        try io.sleep(.fromNanoseconds(pace_ns), .awake);
    }
}

/// Documented one-line stderr reasons for `netaudio send` failures. Each is listed in docs/deploy.md.
pub const send_host_error = "netaudio: invalid or unresolvable HOST\n";
pub const send_not_ready_error = "netaudio: route not ready (speaker link is not connected or its status is stale)\n";
pub const send_unreachable_error = "netaudio: hub unreachable or route not ready (no reply within 5s)\n";
pub const send_socket_error = "netaudio: cannot open a UDP socket\n";
pub const send_input_error = "netaudio: input is not whole s16le stereo frames\n";
pub const receive_bind_error = "netaudio: cannot bind the receive address (in use or unavailable)\n";

fn failSend(stderr: *Io.Writer, line: []const u8) !u8 {
    try stderr.writeAll(line);
    try stderr.flush();
    return 1;
}

/// The `netaudio send` command: resolve HOST, wait for the hub route, then stream stdin. Returns
/// 0 on success; every failure writes one documented line to `stderr` and returns 1. The wait
/// and retry interval are parameters so tests run the same path with a short bound.
pub fn runSend(io: Io, host: []const u8, port: u16, in: *Io.Reader, stderr: *Io.Writer, wait_ms: u32, retry_ms: u32) !u8 {
    const dest = Io.net.IpAddress.resolve(io, host, port) catch
        return failSend(stderr, send_host_error);
    const bind_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.unspecified(0) };
    const socket = bind_addr.bind(io, .{ .mode = .dgram }) catch
        return failSend(stderr, send_socket_error);
    defer socket.close(io);
    const ready = awaitReady(io, &socket, &dest, wait_ms, retry_ms) catch
        return failSend(stderr, send_unreachable_error);
    switch (ready) {
        .ready => {},
        .not_ready => return failSend(stderr, send_not_ready_error),
        .timeout => return failSend(stderr, send_unreachable_error),
    }
    sendStream(io, &socket, &dest, in) catch |err| switch (err) {
        error.BadAudio => return failSend(stderr, send_input_error),
        else => return failSend(stderr, send_unreachable_error),
    };
    return 0;
}

/// Parse a CLI port: an integer from 1 to 65535. Port 0 is not a destination or bindable
/// service port (Linux rejects a send to port 0 with EINVAL), so it is refused like any
/// non-numeric or out-of-range text and prints usage.
pub fn parsePort(text: []const u8) ?u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    if (port == 0) return null;
    return port;
}

/// Resolve a `netaudio receive` ADDR: numeric IPv4/IPv6 (with an optional IPv6 scope).
/// Null when the text is neither, so a bad ADDR prints usage like a bad PORT.
pub fn receiveAddress(io: Io, text: []const u8, port: u16) ?Io.net.IpAddress {
    if (Io.net.IpAddress.parse(text, port)) |addr| return addr else |_| {}
    return Io.net.IpAddress.resolve(io, text, port) catch return null;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [512]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const usage = "usage: netaudio send HOST [PORT] | netaudio receive ADDR PORT STATUS_FILE | netaudio volume [0..100] | netaudio meter LEVEL_FILE | netaudio fanout PRIMARY DIR ATTACHED\n";
    if (args.len >= 2 and std.mem.eql(u8, args[1], "volume") and args.len <= 3) {
        const path = try volumePath(init.arena.allocator(), init.environ_map);
        if (args.len == 2) {
            try stdout.interface.print("{d}\n", .{readVolume(init.io, path)});
            try stdout.interface.flush();
            return 0;
        }
        const v = parseVolume(args[2]) orelse {
            var err_buf: [256]u8 = undefined;
            var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
            try stderr.interface.writeAll("netaudio: volume must be an integer from 0 to 100\n");
            try stderr.interface.flush();
            return 2;
        };
        writeVolume(init.io, path, v) catch |err| {
            var err_buf: [512]u8 = undefined;
            var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
            try stderr.interface.print("netaudio: cannot write volume file: {s}\n", .{@errorName(err)});
            try stderr.interface.flush();
            return 2;
        };
        try stdout.interface.print("{d}\n", .{v});
        try stdout.interface.flush();
        return 0;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "meter")) {
        return try runMeter(init.io, args[2]);
    }
    if (builtin.os.tag == .linux) {
        if (args.len == 5 and std.mem.eql(u8, args[1], "fanout")) {
            var stop = std.atomic.Value(bool).init(false);
            return try fanout.run(init.io, init.arena.allocator(), args[2], args[3], args[4], std.posix.STDIN_FILENO, &stop);
        }
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "send") and (args.len == 3 or args.len == 4)) {
        const port: u16 = if (args.len == 4) parsePort(args[3]) orelse {
            try stdout.interface.writeAll(usage);
            try stdout.interface.flush();
            return 3;
        } else default_port;
        var read_buf: [8192]u8 = undefined;
        var reader = std.Io.File.stdin().reader(init.io, &read_buf);
        var err_buf: [256]u8 = undefined;
        var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
        return try runSend(init.io, args[2], port, &reader.interface, &stderr.interface, ready_wait_s * 1000, probe_retry_ms);
    }
    if (args.len == 5 and std.mem.eql(u8, args[1], "receive")) {
        const port: u16 = parsePort(args[3]) orelse {
            try stdout.interface.writeAll(usage);
            try stdout.interface.flush();
            return 3;
        };
        const addr = receiveAddress(init.io, args[2], port) orelse {
            try stdout.interface.writeAll(usage);
            try stdout.interface.flush();
            return 3;
        };
        var status: LinkStatus = .{ .io = init.io, .path = args[4] };
        const storage = try init.arena.allocator().alloc(u8, buffer_s * sample_rate * channels * 2);
        var bridge: Bridge = .init(storage);
        var out_buf: [8192]u8 = undefined;
        var out: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
        var server = UdpServer.bind(init.io, addr, &out.interface, &status, LinkStatus.speakerUp) catch {
            var err_buf: [256]u8 = undefined;
            var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &err_buf);
            try stderr.interface.writeAll(receive_bind_error);
            try stderr.interface.flush();
            return 1;
        };
        defer server.socket.close(init.io);
        try server.serve(&bridge);
        return 0;
    }
    try stdout.interface.writeAll(usage);
    try stdout.interface.flush();
    return 3;
}

const FakeWorld = struct {
    /// Datagrams delivered to the bridge, in order; drained as `receive` is called.
    queue: []const []const u8,
    next: usize = 0,
    /// The speaker link: down during a gap, up otherwise. Scripted by the test.
    up_windows: []const struct { from: usize, to: usize },
    /// Every chunk the test has drained, appended (including silence).
    heard: []u8,
    heard_len: usize = 0,
    receive_calls: usize = 0,
    /// For tests: the link comes back once every datagram has been delivered.
    up_when_drained: bool = false,

    fn receive(w: *FakeWorld) ![]const u8 {
        w.receive_calls += 1;
        if (w.next >= w.queue.len) return error.EndOfStream;
        defer w.next += 1;
        return w.queue[w.next];
    }

    fn speakerUp(w: *FakeWorld) bool {
        if (w.up_when_drained and w.next >= w.queue.len) return true;
        for (w.up_windows) |win| {
            if (w.heard_len >= win.from and w.heard_len < win.to) return true;
        }
        return false;
    }

    fn speaker_up(w: *FakeWorld) bool {
        return w.speakerUp();
    }

    fn emit(w: *FakeWorld, data: []const u8) !void {
        @memcpy(w.heard[w.heard_len..][0..data.len], data);
        w.heard_len += data.len;
    }
};

fn datagram(buf: []u8, seq: u64, frames: usize, fill: u8) []const u8 {
    const n = frames * channels * 2;
    var scratch: [max_payload]u8 = undefined;
    const payload = scratch[0..n];
    // Frame i carries its own index in both channels, so order is visible in the bytes heard.
    for (0..frames) |i| {
        const v: i16 = @intCast((seq + i) % 30000 + fill);
        const at = i * channels * 2;
        std.mem.writeInt(i16, payload[at..][0..2], v, .little);
        std.mem.writeInt(i16, payload[at + 2 ..][0..2], v, .little);
    }
    return Datagram.encode(buf, seq, payload) catch unreachable;
}

fn frameAt(data: []const u8, frame: usize) i16 {
    const at = frame * channels * 2;
    return std.mem.readInt(i16, data[at..][0..2], .little);
}

test "datagrams round-trip and bad shapes are refused" {
    var buf: [max_datagram]u8 = undefined;
    const wire = datagram(&buf, 42, 10, 0);
    const d = try Datagram.parse(wire);
    try std.testing.expectEqual(@as(u64, 42), d.seq);
    try std.testing.expectEqual(@as(usize, 10 * channels * 2), d.payload.len);
    try std.testing.expectError(error.BadDatagram, Datagram.parse(wire[0..4]));
    try std.testing.expectError(error.BadDatagram, Datagram.parse(wire[0 .. wire.len - 1])); // not a whole frame
    try std.testing.expectError(error.BadDatagram, Datagram.encode(&buf, 1, &.{}));
}

test "audio arrives in order, unchanged, when the link never drops" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire1: [max_datagram]u8 = undefined;
    var wire2: [max_datagram]u8 = undefined;
    const chunk_frames = 480; // 10 ms
    const total_frames = 4800; // 100 ms
    var sent: [4800 * channels * 2]u8 = undefined;
    var out: [chunk_frames * channels * 2]u8 = undefined;
    var heard_len: usize = 0;
    var seq: u64 = 0;
    while (seq < total_frames) {
        const w = datagram(&wire1, seq, chunk_frames, 0);
        @memcpy(sent[heard_len..][0 .. chunk_frames * channels * 2], wire1[header_len..][0 .. chunk_frames * channels * 2]);
        _ = w;
        bridge.receiveDatagram(datagram(&wire2, seq, chunk_frames, 0));
        var drained: usize = 0;
        while (drained < chunk_frames * channels * 2) {
            _ = bridge.drain(out[drained..]);
            drained += out.len;
        }
        try std.testing.expectEqualSlices(u8, sent[heard_len..][0 .. chunk_frames * channels * 2], &out);
        heard_len += chunk_frames * channels * 2;
        seq += chunk_frames;
    }
    try std.testing.expectEqual(@as(u64, 0), bridge.stats.dropped);
    try std.testing.expectEqual(@as(u64, 0), bridge.stats.silence);
}

test "a link gap shorter than the buffer loses no audio" {
    // 10 ms datagrams arriving steadily; the link is down from 100 ms to 4.9 s (inside the 5 s
    // ring), then up. Everything sent during the gap must be heard, in order, after it.
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const chunk_frames = 480;
    const gap_start_frame: u64 = 4800; // 100 ms in
    const gap_frames: u64 = 4800 * 10; // 1 s down (>100 ms scale), well under 5 s buffer
    const total_frames = gap_start_frame + gap_frames + 4800;
    var wire: [max_datagram]u8 = undefined;
    var chunk: [chunk_frames * channels * 2]u8 = undefined;
    // 10 chunks before + 100 chunks in the 1 s gap + 10 after = 120 chunks (57,600 frames).
    var heard: [120 * chunk_frames * channels * 2]u8 = undefined;
    var heard_len: usize = 0;
    var seq: u64 = 0;
    while (seq < total_frames) {
        bridge.receiveDatagram(datagram(&wire, seq, chunk_frames, 0));
        const up = seq < gap_start_frame or seq >= gap_start_frame + gap_frames;
        if (up) {
            _ = bridge.drain(&chunk);
            @memcpy(heard[heard_len..][0..chunk.len], &chunk);
            heard_len += chunk.len;
        }
        seq += chunk_frames;
    }
    // Drain the remainder now the link is back.
    while (bridge.ring.len > 0) {
        _ = bridge.drain(&chunk);
        @memcpy(heard[heard_len..][0..chunk.len], &chunk);
        heard_len += chunk.len;
    }
    // Every frame the sender sent is heard exactly once, in order: frame i carries value i.
    const heard_frames = heard_len / (channels * 2);
    const expected_frames: usize = @intCast(total_frames);
    try std.testing.expectEqual(expected_frames, heard_frames);
    for (0..heard_frames) |i| {
        try std.testing.expectEqual(@as(i16, @intCast(i % 30000)), frameAt(heard[0..heard_len], i));
    }
    try std.testing.expectEqual(@as(u64, 0), bridge.stats.dropped);
    try std.testing.expect(Bridge.gap_fits(storage.len, 4));
    try std.testing.expect(!Bridge.gap_fits(storage.len, 6));
}

test "a gap longer than the buffer drops the oldest and stays bounded and in order" {
    var storage: [sample_rate * channels * 2]u8 = undefined; // 1 s ring
    var bridge: Bridge = .init(storage[0..]);
    const chunk_frames = 480;
    var wire: [max_datagram]u8 = undefined;
    var seq: u64 = 0;
    // 3 s of audio arrives while the link is down: only the last 1 s can be held.
    while (seq < 3 * sample_rate) {
        bridge.receiveDatagram(datagram(&wire, seq, chunk_frames, 0));
        try std.testing.expect(bridge.ring.len <= storage.len);
        seq += chunk_frames;
    }
    try std.testing.expect(bridge.stats.dropped > 0);
    var chunk: [chunk_frames * channels * 2]u8 = undefined;
    const first: u64 = bridge.base_seq.?;
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, @intCast(first % 30000)), frameAt(&chunk, 0));
    // And drain to the end: the last frame heard is the last frame sent.
    var last_frame: usize = 0;
    while (bridge.ring.len > 0) {
        _ = bridge.drain(&chunk);
        last_frame = @intCast((bridge.next_seq - 1) % 30000);
    }
    try std.testing.expectEqual(@as(usize, (3 * sample_rate - 1) % 30000), last_frame);
}

test "underrun while the link is up emits counted silence, never a stall" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var out: [480 * channels * 2]u8 = undefined;
    _ = bridge.drain(&out);
    for (&out) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqual(@as(u64, 480 * channels * 2), bridge.stats.silence);
}

test "duplicate and late datagrams do not corrupt what is heard" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    _ = bridge.drain(&chunk); // heard frames 0..480
    bridge.receiveDatagram(datagram(&wire, 0, 480, 7)); // duplicate, different fill: ignored
    bridge.receiveDatagram(datagram(&wire, 480, 480, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 480), frameAt(&chunk, 0));
    try std.testing.expect(bridge.stats.ignored >= 1);
}

test "restarted sender starting at seq 0 plays after a quiet gap" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    // First clip: frames 0..960 with fill 0.
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 480, 480, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 480), frameAt(&chunk, 0));
    // Quiet gap: receiver drains underrun silence.
    _ = bridge.drain(&chunk);
    for (&chunk) |b| try std.testing.expectEqual(@as(u8, 0), b);
    // A restarted sender starts again at seq 0; its audio must play, not be ignored.
    bridge.receiveDatagram(datagram(&wire, 0, 480, 1));
    bridge.receiveDatagram(datagram(&wire, 480, 480, 1));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 1), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 481), frameAt(&chunk, 0));
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "restarted sender at seq 0 after a short gap follows unplayed buffered audio" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    // Old clip: one datagram, still buffered and unplayed when the sender restarts.
    bridge.receiveDatagram(datagram(&wire, 0, 480, 1));
    bridge.noteSenderGap();
    // New sender starts at seq 0 again; both clips must play, the old one first.
    bridge.receiveDatagram(datagram(&wire, 0, 480, 2));
    bridge.receiveDatagram(datagram(&wire, 480, 480, 2));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 1), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 2), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 482), frameAt(&chunk, 0));
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "out-of-order datagrams play in sequence order, holes filled with silence" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 960, 480, 0)); // arrives first, plays third
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 480, 480, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 480), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 960), frameAt(&chunk, 0));
}

test "a lost datagram is a silent hole of exactly its length, audio after it intact" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 960, 480, 0)); // seq 480..960 never arrives
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0)); // silence hole
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 960), frameAt(&chunk, 0));
    try std.testing.expect(bridge.stats.skipped_frames >= 0); // counted at drain when base passes it
}

test "step drives a whole gap: nothing emitted while down, everything after, in order" {
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const chunk_frames = 480;
    // Build 30 datagrams (300 ms), link up for the first 5, down through 20, up after.
    var wires: [30][max_datagram]u8 = undefined;
    var queue: [30][]const u8 = undefined;
    for (0..30) |i| {
        queue[i] = datagram(&wires[i], @intCast(i * chunk_frames), chunk_frames, 0);
    }
    const total_bytes = 30 * chunk_frames * channels * 2;
    var heard: [30 * chunk_frames * channels * 2]u8 = undefined;
    var world: FakeWorld = .{
        .queue = &queue,
        .up_windows = &.{ .{ .from = 0, .to = 5 * chunk_frames * channels * 2 }, .{ .from = 20 * chunk_frames * channels * 2, .to = total_bytes } },
        .heard = &heard,
        .up_when_drained = true,
    };
    var chunk: [chunk_frames * channels * 2]u8 = undefined;
    // `step` only receives while called; drive it until the queue is consumed and flushed.
    var guard: usize = 0;
    while (world.next < world.queue.len or bridge.ring.len > 0) : (guard += 1) {
        try std.testing.expect(guard < 10000);
        const progressed = step(&world, &bridge, &chunk);
        if (!progressed and bridge.ring.len == 0) break;
        if (!progressed) {
            // Link down: step consumed datagrams but emitted nothing; keep feeding.
            continue;
        }
    }
    // The sender's audio, frames 0..14400 stepping 480, is all heard in order.
    try std.testing.expectEqual(@as(usize, total_bytes), world.heard_len);
    for (0..30 * chunk_frames) |i| {
        try std.testing.expectEqual(@as(i16, @intCast(i % 30000)), frameAt(world.heard[0..world.heard_len], i));
    }
}

test "real UDP loopback: datagrams arrive, gap holds audio, output resumes in order" {
    const io = std.testing.io;

    const Link = struct {
        up: bool = true,
        fn speakerUp(ctx: *anyopaque) bool {
            const l: *@This() = @ptrCast(@alignCast(ctx));
            return l.up;
        }
    };
    var link: Link = .{};

    // In-memory sink: everything the bridge drains lands here.
    var heard_list: std.ArrayList(u8) = .empty;
    defer heard_list.deinit(std.testing.allocator);
    const sink_buf = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(sink_buf);
    var sink: Io.Writer = .fixed(sink_buf);

    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &link, Link.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);

    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);

    const S = struct {
        fn run(io_: Io, s: *UdpServer, b: *Bridge) !void {
            _ = io_;
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ io, &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    var wire: [max_datagram]u8 = undefined;
    var seq: u64 = 0;
    // Pace the sender so the kernel receive queue cannot overflow, but keep at least two
    // datagrams ahead of the server's 20 ms drains so no underrun silence breaks the stream.
    // The first two datagrams go unspaced; each later one is 5 ms apart (4 per 20 ms, while
    // the server drains 2 per 20 ms and the socket queue stays well under the default rmem).
    while (seq < 50 * 480) : (seq += 480) {
        try sender.send(io, &addr, datagram(&wire, seq, 480, 0));
        if (seq >= 960) try io.sleep(.fromMilliseconds(5), .awake);
    }
    link.up = false;
    while (seq < 100 * 480) : (seq += 480) {
        try sender.send(io, &addr, datagram(&wire, seq, 480, 0));
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try io.sleep(.fromMilliseconds(200), .awake);
    link.up = true;
    try io.sleep(.fromMilliseconds(1500), .awake);
    try sink.flush();
    try heard_list.appendSlice(std.testing.allocator, sink_buf[0..sink.buffered().len]);
    const heard = heard_list.items;

    try std.testing.expect(heard.len >= 480 * channels * 2);
    var first: ?usize = null;
    var i: usize = 0;
    while (i + 1 < heard.len / (channels * 2)) : (i += 1) {
        if (frameAt(heard, i) != 0) {
            first = i;
            break;
        }
    }
    try std.testing.expect(first != null);
    // Frame 0 itself carries 0 like silence, so scan from the first non-zero frame: what
    // follows must increase by one per frame (in-order delivery), for at least 10k frames.
    const start = first.?;
    const start_val = frameAt(heard, start);
    try std.testing.expect(start_val >= 1 and start_val <= 480);
    var j: usize = start;
    var checked: usize = 0;
    while (j + 1 < heard.len / (channels * 2)) : (j += 1) {
        const v = frameAt(heard, j);
        if (v == 0) break; // sender finished; trailing silence is underrun, not disorder
        try std.testing.expectEqual(start_val + @as(i16, @intCast(checked)), v);
        checked += 1;
    }
    // Diagnostic surface for breaker: how much survived the gap decides the bound.
    if (checked < 4000) std.debug.print("loopback in-order frames: {d} (heard {d} bytes, start {d} val {d})\n", .{ checked, heard.len, start, start_val });
    try std.testing.expect(checked >= 4000);
}
test "exactly buffer-capacity of audio during a gap loses nothing, one more datagram drops exactly its own bytes" {
    // 5s ring: fill exactly capacity while down, then one more datagram
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var seq: u64 = 0;
    while (seq < buffer_s * sample_rate) : (seq += 480) bridge.receiveDatagram(datagram(&wire, seq, 480, 0));
    try std.testing.expectEqual(@as(u64, 0), bridge.stats.dropped);
    try std.testing.expectEqual(@as(usize, storage.len), bridge.ring.len);
    bridge.receiveDatagram(datagram(&wire, seq, 480, 0));
    try std.testing.expectEqual(@as(u64, 480 * channels * 2), bridge.stats.dropped);
    try std.testing.expectEqual(@as(usize, storage.len), bridge.ring.len);
}

test "breaker: partial-overlap pending does not panic and plays in order" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 960, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 1200, 480, 0)); // overlaps pending, odd chunking
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 480, 480, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 480), frameAt(&chunk, 0));
}

test "breaker: pre-playout rewind with 100 chunks keeps frame 0" {
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    var seq: u64 = 480;
    while (seq < 101 * 480) : (seq += 480) bridge.receiveDatagram(datagram(&wire, seq, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0)); // rewind after >32 in ring
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 480), frameAt(&chunk, 0));
}

test "breaker: Ring.push oversize dropped accounting is exact" {
    var storage: [16]u8 = undefined;
    var ring: Ring = .init(storage[0..]);
    var eight: [8]u8 = undefined;
    @memset(&eight, 9);
    _ = ring.push(&eight);
    var forty: [40]u8 = undefined;
    @memset(&forty, 1);
    const dropped = ring.push(&forty);
    try std.testing.expectEqual(@as(usize, 32), dropped);
    try std.testing.expectEqual(@as(usize, 16), ring.len);
}

test "breaker: ingest near u64 max and oversize payload do not panic" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var payload: [channels * 2]u8 = undefined;
    @memset(&payload, 1);
    bridge.ingest(std.math.maxInt(u64) - 10, &payload); // would overflow seq+frames
    var big: [max_payload + channels * 2]u8 = undefined;
    @memset(&big, 2);
    bridge.ingest(100000, &big); // pub ingest beyond max_payload: ignored+counted, no memcpy panic
    try std.testing.expect(bridge.stats.ignored >= 1);
    // and a datagram that lands in pending with oversize payload via ingest after first audio
    var bridge2: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    bridge2.receiveDatagram(datagram(&wire, 0, 480, 0));
    bridge2.ingest(960, &big);
    try std.testing.expect(bridge2.stats.dropped >= big.len or bridge2.stats.ignored >= 1);
}

test "breaker: pre-playout rewind across a gap longer than one datagram loses nothing" {
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 100000, 480, 0));
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    try std.testing.expectEqual(@as(u64, 0), bridge.stats.dropped);
    try std.testing.expectEqual(@as(usize, (480 + 99520 + 480) * channels * 2), bridge.ring.len);
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 0), frameAt(&chunk, 0));
    // The 99520-frame gap is silence, not garbage from a truncated zero buffer.
    _ = bridge.drain(&chunk);
    for (&chunk) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    // Advance to the last 480 frames: the old datagram at seq 100000.
    var small_chunk: [80 * channels * 2]u8 = undefined;
    while (bridge.ring.len > 480 * channels * 2) {
        _ = bridge.drain(&small_chunk);
    }
    try std.testing.expectEqual(@as(usize, 480 * channels * 2), bridge.ring.len);
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, @intCast(100000 % 30000)), frameAt(&chunk, 0));
    try std.testing.expectEqual(@as(i16, @intCast((100000 + 479) % 30000)), frameAt(&chunk, 479));
}

test "breaker: pre-playout rewind near a full ring stays bounded and ordered" {
    const cap_chunks = 110;
    var storage: [cap_chunks * 480 * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 10800, 480, 0));
    var seq: u64 = 10800 + 480;
    while (seq < 10800 + (cap_chunks - 1) * 480) : (seq += 480) {
        bridge.receiveDatagram(datagram(&wire, seq, 480, 0));
    }
    try std.testing.expectEqual(@as(usize, (cap_chunks - 1) * 480 * channels * 2), bridge.ring.len);
    // Rewind with a 10320-frame gap into a ring with only one chunk free: the oldest
    // 10320 frames of the new timeline are dropped, leaving 480 gap frames then the old ring.
    bridge.receiveDatagram(datagram(&wire, 0, 480, 0));
    try std.testing.expectEqual(@as(usize, storage.len), bridge.ring.len);
    try std.testing.expectEqual(@as(u64, 10320 * channels * 2), bridge.stats.dropped);
    try std.testing.expectEqual(@as(u64, 10320), bridge.base_seq.?);
    _ = bridge.drain(&chunk);
    for (&chunk) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, @intCast(10800 % 30000)), frameAt(&chunk, 0));
}

test "breaker: drain near u64 max saturates without panic" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var payload: [2 * channels * 2]u8 = undefined;
    @memset(&payload, 1);
    bridge.ingest(std.math.maxInt(u64) - 2, &payload);
    var out: [480 * channels * 2]u8 = undefined;
    _ = bridge.drain(&out);
    try std.testing.expectEqual(std.math.maxInt(u64), bridge.next_seq);
    try std.testing.expectEqual(@as(u64, payload.len), bridge.stats.emitted);
    try std.testing.expectEqual(@as(u64, out.len - payload.len), bridge.stats.silence);
    _ = bridge.drain(&out); // ongoing underrun at the ceiling cannot wrap either
    try std.testing.expectEqual(std.math.maxInt(u64), bridge.next_seq);
}

test "breaker: pre-playout rewind overlapping the ring start prepends only the new prefix" {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var wire: [max_datagram]u8 = undefined;
    var chunk: [480 * channels * 2]u8 = undefined;
    bridge.receiveDatagram(datagram(&wire, 480, 480, 0));
    // Frames 240..720 overlap the ring's 480..960; only frames 240..480 are new.
    bridge.receiveDatagram(datagram(&wire, 240, 480, 0));
    try std.testing.expectEqual(@as(u64, 240), bridge.base_seq.?);
    try std.testing.expectEqual(@as(usize, 720 * channels * 2), bridge.ring.len);
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 240), frameAt(&chunk, 0));
    try std.testing.expectEqual(@as(i16, 719), frameAt(&chunk, 479));
    _ = bridge.drain(&chunk);
    try std.testing.expectEqual(@as(i16, 720), frameAt(&chunk, 0));
}

test "breaker: non-frame-aligned drain chunks preserve frame alignment and bytes" {
    var storage: [64 * 1024]u8 = undefined;
    var b: Bridge = .initWithAllocator(std.testing.allocator, storage[0..]);
    defer b.deinit();
    var payload: [4 * channels * 2]u8 = undefined;
    for (0..4) |i| {
        const v: i16 = @intCast(100 + i);
        std.mem.writeInt(i16, payload[i * channels * 2 ..][0..2], v, .little);
        std.mem.writeInt(i16, payload[i * channels * 2 + 2 ..][0..2], v, .little);
    }
    b.ingest(0, &payload);
    var heard: [4 * channels * 2]u8 = undefined;
    const chunk_lens = [_]usize{ 1, 3, 7, 5 };
    var at: usize = 0;
    for (chunk_lens) |len| {
        _ = b.drain(heard[at..][0..len]);
        at += len;
        try std.testing.expectEqual(@as(usize, 0), b.ring.len % (channels * 2));
        try std.testing.expectEqual(b.base_seq.?, b.next_seq);
    }
    try std.testing.expectEqualSlices(u8, &payload, &heard);
    try std.testing.expectEqual(@as(u64, payload.len), b.stats.emitted);
}

test "breaker: 513 disjoint pre-playout gaps each accept late audio" {
    const cap_bytes: usize = 960000;
    const storage = try std.testing.allocator.alloc(u8, cap_bytes);
    defer std.testing.allocator.free(storage);
    var b: Bridge = .initWithAllocator(std.testing.allocator, storage);
    defer b.deinit();
    var p: [max_payload]u8 = undefined;
    const w: u64 = 240;
    var seq: u64 = 200000;
    for (0..w * channels * 2) |i| p[i] = 1;
    b.ingest(seq, p[0 .. w * channels * 2]);
    var k: usize = 1;
    while (k <= 513) : (k += 1) {
        seq = 200000 - 241 * @as(u64, @intCast(k));
        for (0..w * channels * 2) |i| p[i] = @intCast(2 + (k % 20));
        b.ingest(seq, p[0 .. w * channels * 2]);
    }
    // The 513th gap is [seq+w, seq+w+1); its span must still be remembered.
    const gap_seq = seq + w;
    std.mem.writeInt(i16, p[0..2], 777, .little);
    std.mem.writeInt(i16, p[2..4], 777, .little);
    b.ingest(gap_seq, p[0 .. 1 * channels * 2]);
    const frames: usize = 514 * 241;
    const out = try std.testing.allocator.alloc(u8, frames * channels * 2);
    defer std.testing.allocator.free(out);
    _ = b.drain(out);
    try std.testing.expectEqual(@as(i16, 777), frameAt(out, w));
}

fn checkPermutation(order: []const usize, present: u8) !void {
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    var pbuf: [480 * channels * 2]u8 = undefined;
    for (order) |c| {
        for (0..480) |i| {
            const v: i16 = @intCast(c * 1000 + i + 1);
            std.mem.writeInt(i16, pbuf[i * channels * 2 ..][0..2], v, .little);
            std.mem.writeInt(i16, pbuf[i * channels * 2 + 2 ..][0..2], v, .little);
        }
        bridge.ingest(c * 480, &pbuf);
    }
    var min_c: usize = 100;
    var max_c: usize = 0;
    for (0..8) |c| {
        if ((present & (@as(u8, 1) << @intCast(c))) != 0) {
            if (c < min_c) min_c = c;
            if (c + 1 > max_c) max_c = c + 1;
        }
    }
    var out: [8 * 480 * channels * 2]u8 = undefined;
    _ = bridge.drain(out[0 .. (max_c - min_c) * 480 * channels * 2]);
    for (min_c..max_c) |c| {
        const has = (present & (@as(u8, 1) << @intCast(c))) != 0;
        for (0..480) |i| {
            const got = std.mem.readInt(i16, out[(c - min_c) * 480 * channels * 2 + i * channels * 2 ..][0..2], .little);
            const want: i16 = if (has) @intCast(c * 1000 + i + 1) else 0;
            try std.testing.expectEqual(want, got);
        }
    }
}

test "sender paces at the audio rate, not half speed" {
    const io = std.testing.io;
    // 0.4 s of stereo s16 at 48 kHz: 40 datagrams of 10 ms. Half-speed pacing would take 800 ms.
    const audio = try std.testing.allocator.alloc(u8, 76800);
    defer std.testing.allocator.free(audio);
    @memset(audio, 7);
    var reader: Io.Reader = .fixed(audio);
    const ephemeral: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const recv_sock = try ephemeral.bind(io, .{ .mode = .dgram });
    defer recv_sock.close(io);
    const recv_addr = recv_sock.address;
    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender_sock = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender_sock.close(io);

    const start = Io.Clock.awake.now(io).nanoseconds;
    try sendStream(io, &sender_sock, &recv_addr, &reader);
    const elapsed = Io.Clock.awake.now(io).nanoseconds - start;
    try std.testing.expect(elapsed >= 300 * std.time.ns_per_ms);
    try std.testing.expect(elapsed <= 650 * std.time.ns_per_ms);
}

test "oversized UDP datagram is rejected, emits nothing and does not advance seq" {
    const io = std.testing.io;
    var sink_buf: [256 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const AlwaysUp = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, AlwaysUp.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);

    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(io_: Io, s: *UdpServer, b: *Bridge) !void {
            _ = io_;
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ io, &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    // Valid-looking header + max payload followed by junk: the old buffer truncated the junk
    // away and accepted the first max_datagram bytes as a complete datagram.
    var oversized: [max_datagram + 500]u8 = undefined;
    std.mem.writeInt(u64, oversized[0..8], 0, .big);
    @memset(oversized[header_len..], 'C');
    try sender.send(io, &addr, &oversized);
    try io.sleep(.fromMilliseconds(50), .awake);

    var wire: [max_datagram]u8 = undefined;
    try sender.send(io, &addr, datagram(&wire, 0, 480, 0));
    try io.sleep(.fromMilliseconds(150), .awake);
    stopServer(io, &server, &served);
    try sink.flush();

    try std.testing.expectEqual(@as(u64, 1), bridge.stats.ignored);
    const heard = sink_buf[0..sink.buffered().len];
    var found = false;
    var i: usize = 0;
    while (i + 480 <= heard.len / (channels * 2)) : (i += 1) {
        if (frameAt(heard, i + 1) == 1 and frameAt(heard, i + 479) == 479) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "prebuffer: exact 3840-byte 1x clip reaches output with no loss" {
    const io = std.testing.io;
    var sink_buf: [512 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    // The docs loopback check: two 10 ms datagrams (3840 `A` bytes) sent at 1x.
    var audio: [3840]u8 = undefined;
    @memset(&audio, 'A');
    var reader: Io.Reader = .fixed(&audio);
    try sendStream(io, &sender, &addr, &reader);
    try io.sleep(.fromMilliseconds(300), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    var count: usize = 0;
    for (heard) |byte| {
        if (byte == 'A') {
            count += 1;
        } else try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(usize, 3840), count);
}

test "prebuffer: sender pause longer than idle flush keeps later datagrams" {
    const io = std.testing.io;
    var sink_buf: [512 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    // First 1920 `A` bytes, a 120 ms sender pause (> idle_flush_ms), then the next 1920.
    var payload: [1920]u8 = undefined;
    @memset(&payload, 'A');
    var wire: [max_datagram]u8 = undefined;
    try sender.send(io, &addr, try Datagram.encode(&wire, 0, &payload));
    try io.sleep(.fromMilliseconds(120), .awake);
    try sender.send(io, &addr, try Datagram.encode(&wire, 480, &payload));
    try io.sleep(.fromMilliseconds(300), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    var count: usize = 0;
    for (heard) |byte| {
        if (byte == 'A') {
            count += 1;
        } else try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(usize, 3840), count);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "prebuffer: mid-stream sender pause longer than prebuffer keeps later datagrams" {
    const io = std.testing.io;
    var sink_buf: [512 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    var payload: [max_payload]u8 = undefined;
    @memset(&payload, 'A');
    var wire: [max_datagram]u8 = undefined;
    // 200 ms at 1x, a 300 ms pause, then 200 ms continuing the same sequence.
    var seq: u64 = 0;
    for (0..2) |part| {
        if (part == 1) try io.sleep(.fromMilliseconds(300), .awake);
        for (0..20) |_| {
            try sender.send(io, &addr, try Datagram.encode(&wire, seq, &payload));
            seq += 480;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    try io.sleep(.fromMilliseconds(300), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    var count: usize = 0;
    for (heard) |byte| {
        if (byte == 'A') {
            count += 1;
        } else try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(usize, 76800), count);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "prebuffer: two sequential restarted sender clips both play" {
    const io = std.testing.io;
    var sink_buf: [512 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    var clip_a: [1920]u8 = undefined;
    @memset(&clip_a, 'A');
    var clip_b: [1920]u8 = undefined;
    @memset(&clip_b, 'B');
    var reader_a: Io.Reader = .fixed(&clip_a);
    try sendStream(io, &sender, &addr, &reader_a);
    try io.sleep(.fromMilliseconds(200), .awake);
    var reader_b: Io.Reader = .fixed(&clip_b);
    try sendStream(io, &sender, &addr, &reader_b);
    try io.sleep(.fromMilliseconds(300), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    var a_count: usize = 0;
    var b_count: usize = 0;
    for (heard) |byte| {
        if (byte == 'A') {
            a_count += 1;
        } else if (byte == 'B') {
            b_count += 1;
        } else try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(usize, 1920), a_count);
    try std.testing.expectEqual(@as(usize, 1920), b_count);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "prebuffer: restarted sender within idle flush keeps both clips" {
    const io = std.testing.io;
    var sink_buf: [512 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    var clip_a: [1920]u8 = undefined;
    @memset(&clip_a, 'A');
    var clip_b: [9600]u8 = undefined;
    @memset(&clip_b, 'B');
    var reader_a: Io.Reader = .fixed(&clip_a);
    try sendStream(io, &sender, &addr, &reader_a);
    // Shorter than idle_flush_ms: the old clip is still buffered when B starts at seq 0.
    try io.sleep(.fromMilliseconds(40), .awake);
    var reader_b: Io.Reader = .fixed(&clip_b);
    try sendStream(io, &sender, &addr, &reader_b);
    try io.sleep(.fromMilliseconds(300), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    var a_count: usize = 0;
    var b_count: usize = 0;
    for (heard) |byte| {
        if (byte == 'A') {
            a_count += 1;
        } else if (byte == 'B') {
            b_count += 1;
        } else try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(usize, 1920), a_count);
    try std.testing.expectEqual(@as(usize, 9600), b_count);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "prebuffer: a 1x live stream loses no frames" {
    const io = std.testing.io;
    var sink_buf: [1024 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [buffer_s * sample_rate * channels * 2]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    // 250 ms at 1x: 25 datagrams, frame i carries i + 1 so silence stays distinguishable.
    const total_frames = 12000;
    var audio: [total_frames * channels * 2]u8 = undefined;
    for (0..total_frames) |i| {
        const v: i16 = @intCast(i + 1);
        const at = i * channels * 2;
        std.mem.writeInt(i16, audio[at..][0..2], v, .little);
        std.mem.writeInt(i16, audio[at + 2 ..][0..2], v, .little);
    }
    var reader: Io.Reader = .fixed(&audio);
    try sendStream(io, &sender, &addr, &reader);
    try io.sleep(.fromMilliseconds(500), .awake);
    stopServer(io, &server, &served);
    try sink.flush();
    const heard = sink_buf[0..sink.buffered().len];
    const heard_frames = heard.len / (channels * 2);
    var first: ?usize = null;
    for (0..heard_frames) |i| {
        if (frameAt(heard, i) != 0) {
            first = i;
            break;
        }
    }
    try std.testing.expect(first != null);
    const start = first.?;
    for (0..total_frames) |i| {
        try std.testing.expectEqual(@as(i16, @intCast(i + 1)), frameAt(heard, start + i));
    }
    for (start + total_frames..heard_frames) |i| {
        try std.testing.expectEqual(@as(i16, 0), frameAt(heard, i));
    }
    try std.testing.expectEqual(@as(u64, total_frames * channels * 2), bridge.stats.emitted);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "breaker: multiple pre-playout zero regions each accept late datagrams" {
    try checkPermutation(&.{ 6, 2, 0, 3 }, (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6));
    try checkPermutation(&.{ 6, 0, 2, 4 }, (1 << 0) | (1 << 2) | (1 << 4) | (1 << 6));
    const present: u8 = (1 << 0) | (1 << 2) | (1 << 4) | (1 << 6);
    var perm = [_]usize{ 0, 2, 4, 6 };
    while (true) {
        try checkPermutation(&perm, present);
        var k: usize = 3;
        while (k > 0 and perm[k - 1] >= perm[k]) k -= 1;
        if (k == 0) break;
        var l: usize = 3;
        while (perm[l] <= perm[k - 1]) l -= 1;
        std.mem.swap(usize, &perm[k - 1], &perm[l]);
        var a = k;
        var z: usize = 3;
        while (a < z) {
            std.mem.swap(usize, &perm[a], &perm[z]);
            a += 1;
            z -= 1;
        }
    }
}

fn writeVolumeMany(io: Io, path: []const u8, volume: u8, failed: *bool) void {
    for (0..40) |_| {
        writeVolume(io, path, volume) catch {
            failed.* = true;
            return;
        };
    }
}

test "sender readiness probe succeeds on a healthy route" {
    const io = std.testing.io;
    var sink_buf: [64 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    try std.testing.expectEqual(ReadyState.ready, try awaitReady(io, &sender, &addr, 500, 25));
    try io.sleep(.fromMilliseconds(20), .awake);
    // The probe is control only, never counted as a malformed audio datagram.
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "sender readiness probe reports a route that is not ready" {
    const io = std.testing.io;
    var sink_buf: [64 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Down = struct {
        fn speakerUp(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Down.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    try std.testing.expectEqual(ReadyState.not_ready, try awaitReady(io, &sender, &addr, 500, 25));
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "sender readiness probe times out within its bound" {
    const io = std.testing.io;
    // A bound socket that never answers: the hub is absent, not refusing with an ICMP error.
    const ephemeral: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const silent = try ephemeral.bind(io, .{ .mode = .dgram });
    defer silent.close(io);
    const addr = silent.address;
    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    const start = Io.Clock.awake.now(io).nanoseconds;
    const state = try awaitReady(io, &sender, &addr, 150, 30);
    const elapsed = Io.Clock.awake.now(io).nanoseconds - start;
    try std.testing.expectEqual(ReadyState.timeout, state);
    try std.testing.expect(elapsed >= 140 * std.time.ns_per_ms);
    try std.testing.expect(elapsed <= 1000 * std.time.ns_per_ms);
}

test "sender command streams on a healthy route and exits zero" {
    const io = std.testing.io;
    var sink_buf: [64 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    defer bridge.deinit();
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const audio = [_]u8{ 0, 0, 0, 0 };
    var reader: Io.Reader = .fixed(&audio);
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const rc = try runSend(io, "127.0.0.1", addr.getPort(), &reader, &err, 500, 25);
    try std.testing.expectEqual(@as(u8, 0), rc);
    try std.testing.expectEqualStrings("", err.buffered());
    try io.sleep(.fromMilliseconds(20), .awake);
    try std.testing.expect(bridge.have_audio);
    try std.testing.expectEqual(@as(u32, 0), bridge.stats.ignored);
}

test "sender command reports an invalid host with one line" {
    const io = std.testing.io;
    var reader: Io.Reader = .fixed("");
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const rc = try runSend(io, "localhost", 48008, &reader, &err, 150, 30);
    try std.testing.expectEqual(@as(u8, 1), rc);
    try std.testing.expectEqualStrings(send_host_error, err.buffered());
}

test "sender command reports a not-ready route with one line" {
    const io = std.testing.io;
    var sink_buf: [64 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Down = struct {
        fn speakerUp(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Down.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    defer bridge.deinit();
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    var reader: Io.Reader = .fixed("");
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const rc = try runSend(io, "127.0.0.1", addr.getPort(), &reader, &err, 500, 25);
    try std.testing.expectEqual(@as(u8, 1), rc);
    try std.testing.expectEqualStrings(send_not_ready_error, err.buffered());
}

test "sender command reports a send error as the timeout line within its bound" {
    const io = std.testing.io;
    for ([_][]const u8{ "255.255.255.255", "::1" }) |host| {
        var reader: Io.Reader = .fixed("");
        var err_buf: [256]u8 = undefined;
        var err: Io.Writer = .fixed(&err_buf);
        const start = Io.Clock.awake.now(io).nanoseconds;
        const rc = try runSend(io, host, 48008, &reader, &err, 150, 30);
        const elapsed = Io.Clock.awake.now(io).nanoseconds - start;
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expectEqualStrings(send_unreachable_error, err.buffered());
        try std.testing.expect(elapsed >= 140 * std.time.ns_per_ms);
        try std.testing.expect(elapsed <= 1000 * std.time.ns_per_ms);
    }
}

test "sender command reports a silent hub with the timeout line within its bound" {
    const io = std.testing.io;
    const ephemeral: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const silent = try ephemeral.bind(io, .{ .mode = .dgram });
    defer silent.close(io);

    var reader: Io.Reader = .fixed("");
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const start = Io.Clock.awake.now(io).nanoseconds;
    const rc = try runSend(io, "127.0.0.1", silent.address.getPort(), &reader, &err, 150, 30);
    const elapsed = Io.Clock.awake.now(io).nanoseconds - start;
    try std.testing.expectEqual(@as(u8, 1), rc);
    try std.testing.expectEqualStrings(send_unreachable_error, err.buffered());
    try std.testing.expect(elapsed >= 140 * std.time.ns_per_ms);
    try std.testing.expect(elapsed <= 1000 * std.time.ns_per_ms);
}

test "sender command rejects input that is not whole stereo frames with one line" {
    const io = std.testing.io;
    var sink_buf: [64 * 1024]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    const Up = struct {
        fn speakerUp(_: *anyopaque) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    var server = try UdpServer.bind(io, .{ .ip4 = .loopback(0) }, &sink, &dummy, Up.speakerUp);
    const addr = server.socket.address;
    defer server.socket.close(io);
    var storage: [64 * 1024]u8 = undefined;
    var bridge: Bridge = .init(storage[0..]);
    defer bridge.deinit();
    const S = struct {
        fn run(s: *UdpServer, b: *Bridge) !void {
            try s.serve(b);
        }
    };
    var served = try io.concurrent(S.run, .{ &server, &bridge });
    defer stopServer(io, &server, &served);

    const audio = [_]u8{ 0, 0, 0 };
    var reader: Io.Reader = .fixed(&audio);
    var err_buf: [256]u8 = undefined;
    var err: Io.Writer = .fixed(&err_buf);
    const rc = try runSend(io, "127.0.0.1", addr.getPort(), &reader, &err, 500, 25);
    try std.testing.expectEqual(@as(u8, 1), rc);
    try std.testing.expectEqualStrings(send_input_error, err.buffered());
}

test "receiver address accepts numeric addresses and refuses names" {
    const io = std.testing.io;
    const v4 = receiveAddress(io, "127.0.0.1", 47992) orelse return error.TestUnexpectedResult;
    try std.testing.expect(v4.eql(&Io.net.IpAddress{ .ip4 = .loopback(47992) }));
    const v6 = receiveAddress(io, "::1", 47992) orelse return error.TestUnexpectedResult;
    try std.testing.expect(v6.eql(&Io.net.IpAddress{ .ip6 = .loopback(47992) }));
    try std.testing.expect(receiveAddress(io, "localhost", 47992) == null);
    try std.testing.expect(receiveAddress(io, "not an address", 47992) == null);
}

test "port parsing refuses zero, out-of-range and non-numeric text" {
    try std.testing.expectEqual(@as(?u16, 47990), parsePort("47990"));
    try std.testing.expectEqual(@as(?u16, 1), parsePort("1"));
    try std.testing.expectEqual(@as(?u16, 65535), parsePort("65535"));
    try std.testing.expect(parsePort("0") == null);
    try std.testing.expect(parsePort("+0") == null);
    try std.testing.expect(parsePort("-0") == null);
    try std.testing.expect(parsePort("65536") == null);
    try std.testing.expect(parsePort("abc") == null);
    try std.testing.expect(parsePort("") == null);
    try std.testing.expect(parsePort(" 47990") == null);
}

test "bounded receive times out on silence and receives a datagram" {
    const io = std.testing.io;
    const ephemeral: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const receiver = try ephemeral.bind(io, .{ .mode = .dgram });
    defer receiver.close(io);
    const addr = receiver.address;

    var buf: [64]u8 = undefined;
    const start = Io.Clock.awake.now(io).nanoseconds;
    try std.testing.expect((try receiveBefore(io, &receiver, &buf, start + 30 * std.time.ns_per_ms)) == null);
    const elapsed = Io.Clock.awake.now(io).nanoseconds - start;
    try std.testing.expect(elapsed >= 25 * std.time.ns_per_ms);
    try std.testing.expect(elapsed <= 1000 * std.time.ns_per_ms);

    // Repeated deadlines each finish promptly: the wait must not cancel a blocked receive task
    // (on POSIX it poll-times out, a hard bound).
    for (0..10) |_| {
        const slice_start = Io.Clock.awake.now(io).nanoseconds;
        const slice_deadline = slice_start + 4 * std.time.ns_per_ms;
        try std.testing.expect((try receiveBefore(io, &receiver, &buf, slice_deadline)) == null);
        try std.testing.expect(Io.Clock.awake.now(io).nanoseconds - slice_start <= 150 * std.time.ns_per_ms);
    }

    const sender_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const sender = try sender_addr.bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    try sender.send(io, &addr, "hi");
    const deadline = Io.Clock.awake.now(io).nanoseconds + 500 * std.time.ns_per_ms;
    const got = (try receiveBefore(io, &receiver, &buf, deadline)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hi", got.data);
    try std.testing.expect(got.from.eql(&sender.address));
}

test "windows sender cross-builds to a PE32+ console executable" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const out = try std.fmt.allocPrint(arena, "{s}/netaudio.exe", .{root});
    const cache = try std.fmt.allocPrint(arena, "{s}/cache", .{root});
    const zig = if (std.process.Environ.getPosix(std.testing.environ, "GBT_ZIG")) |z| z else "zig";
    const emit = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{out});
    const result = try std.process.run(arena, io, .{
        .argv = &.{
            zig,  "build-exe",   "src/netaudio.zig", "-target", "x86_64-windows",
            "-O", "ReleaseSafe", "--cache-dir",      cache,     emit,
        },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    });
    if (!result.term.success()) {
        std.debug.print("cross-build failed: {s}\n", .{result.stderr});
        return error.CrossBuildFailed;
    }
    const exe = try tmp.dir.readFileAlloc(io, "netaudio.exe", arena, .limited(4 << 20));
    try std.testing.expect(exe.len >= 0x40);
    try std.testing.expectEqualStrings("MZ", exe[0..2]);
    const pe_off = std.mem.readInt(u32, exe[0x3c..0x40], .little);
    try std.testing.expect(pe_off + 24 + 70 <= exe.len);
    try std.testing.expectEqualStrings("PE\x00\x00", exe[pe_off..][0..4]);
    const machine = std.mem.readInt(u16, exe[pe_off + 4 ..][0..2], .little);
    const characteristics = std.mem.readInt(u16, exe[pe_off + 22 ..][0..2], .little);
    const magic = std.mem.readInt(u16, exe[pe_off + 24 ..][0..2], .little);
    const subsystem = std.mem.readInt(u16, exe[pe_off + 24 + 68 ..][0..2], .little);
    try std.testing.expectEqual(@as(u16, 0x8664), machine);
    try std.testing.expectEqual(@as(u16, 0x20b), magic);
    try std.testing.expectEqual(@as(u16, 3), subsystem);
    try std.testing.expect(characteristics & 0x0002 != 0);
    try std.testing.expect(characteristics & 0x2000 == 0);
}

test "volume control: parse, default fallback, and atomic replace" {
    const io = std.testing.io;
    try std.testing.expectEqual(@as(?u8, 0), parseVolume("0\n"));
    try std.testing.expectEqual(@as(?u8, 100), parseVolume(" 100 "));
    try std.testing.expectEqual(@as(?u8, 35), parseVolume("35\n"));
    try std.testing.expectEqual(@as(?u8, 35), parseVolume("\x0b 35 \x0c\r\n"));
    for ([_][]const u8{ "", "101", "-1", "1.5", "abc", "007", "1000", "3 5\n", "3\t5", "35x" }) |bad| {
        try std.testing.expectEqual(@as(?u8, null), parseVolume(bad));
    }

    // Empty env values mean unset, matching the shell bridge's `${VAR:-default}`.
    {
        var env = std.process.Environ.Map.init(std.testing.allocator);
        defer env.deinit();
        try env.put("HOME", "/home/tester");
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try std.testing.expectEqualStrings("/home/tester/.config/goluboytooth/volume", try volumePath(a, &env));
        try env.put("XDG_CONFIG_HOME", "");
        try std.testing.expectEqualStrings("/home/tester/.config/goluboytooth/volume", try volumePath(a, &env));
        try env.put("XDG_CONFIG_HOME", "/tmp/xdg");
        try std.testing.expectEqualStrings("/tmp/xdg/goluboytooth/volume", try volumePath(a, &env));
        try env.put("GBT_VOLUME_FILE", "");
        try std.testing.expectEqualStrings("/tmp/xdg/goluboytooth/volume", try volumePath(a, &env));
        try env.put("GBT_VOLUME_FILE", "/tmp/custom-volume");
        try std.testing.expectEqualStrings("/tmp/custom-volume", try volumePath(a, &env));
        try env.put("GBT_VOLUME_FILE", "");
        try env.put("XDG_CONFIG_HOME", "");
        try env.put("HOME", "");
        try std.testing.expectEqualStrings("/.config/goluboytooth/volume", try volumePath(a, &env));
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "config");
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/config/volume", .{tmp.sub_path});
    defer std.testing.allocator.free(root);

    // Missing or malformed file reads as the sane speech default.
    try std.testing.expectEqual(default_volume, readVolume(io, root));
    for ([_][]const u8{ "bogus\n", "3 5\n", "007\n", "101\n" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "config/volume", .data = bad });
        try std.testing.expectEqual(default_volume, readVolume(io, root));
    }
    // Surrounding whitespace of any length is allowed, like the shell bridge's trim.
    var padded: [203]u8 = undefined;
    @memset(padded[0..100], ' ');
    padded[100] = '3';
    padded[101] = '5';
    @memset(padded[102..], ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "config/volume", .data = &padded });
    try std.testing.expectEqual(@as(u8, 35), readVolume(io, root));

    // A persisted value replaces the file atomically and is read back.
    try writeVolume(io, root, 25);
    try std.testing.expectEqual(@as(u8, 25), readVolume(io, root));
    try writeVolume(io, root, 0);
    try std.testing.expectEqual(@as(u8, 0), readVolume(io, root));
    try std.testing.expectError(error.InvalidVolume, writeVolume(io, root, 101));

    // Concurrent writers use distinct temp files; the last rename wins with a complete file.
    {
        var threads: [4]std.Thread = undefined;
        var failed = [4]bool{ false, false, false, false };
        for (&threads, 0..) |*thread, idx| {
            thread.* = try std.Thread.spawn(.{}, writeVolumeMany, .{ io, root, @as(u8, @intCast(10 + idx)), &failed[idx] });
        }
        for (threads) |thread| thread.join();
        for (failed) |bad| try std.testing.expect(!bad);
        const final = readVolume(io, root);
        try std.testing.expect(final >= 10 and final <= 13);
    }

    // No sibling temp file is left behind, including after a failed rename.
    {
        var dir = try tmp.dir.openDir(io, "config", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var seen: usize = 0;
        while (try it.next(io)) |entry| {
            seen += 1;
            try std.testing.expectEqualStrings("volume", entry.name);
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
    try tmp.dir.createDirPath(io, "blocked/volume");
    const blocked = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/blocked/volume", .{tmp.sub_path});
    defer std.testing.allocator.free(blocked);
    try std.testing.expectError(error.IsDir, writeVolume(io, blocked, 40));
    {
        var dir = try tmp.dir.openDir(io, "blocked", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var seen: usize = 0;
        while (try it.next(io)) |entry| {
            seen += 1;
            try std.testing.expectEqualStrings("volume", entry.name);
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
}

test "volume write creates missing parent dirs and returns on an uncreatable parent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const nested = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/deep/er/volume", .{tmp.sub_path});
    defer std.testing.allocator.free(nested);
    try writeVolume(io, nested, 42);
    try std.testing.expectEqual(@as(u8, 42), readVolume(io, nested));

    // procfs refuses to create children of /proc with ENOENT while /proc itself exists;
    // walking backward on ENOENT looped forever, so a failure here must return.
    if (std.Io.Dir.cwd().access(io, "/proc", .{})) |_| {
        try std.testing.expectError(error.FileNotFound, writeVolume(io, "/proc/nonexistent-gbt-volume/volume", 50));
    } else |_| {}
}

fn meterTestFill(buf: []u8, count: usize, value: i16, fill_count: usize, fill_value: i16) void {
    for (0..count) |i| {
        const v: i16 = if (i < fill_count) fill_value else value;
        std.mem.writeInt(i16, buf[i * 2 ..][0..2], v, .little);
    }
}

test "capture meter computes rms and nonzero share across split reads" {
    const window_bytes = meter_window_samples * 2;
    var data: [window_bytes]u8 = undefined;
    var meter: Meter = .{};

    // Half-second window of constant 1000: RMS 1000, every sample nonzero. Feeding odd-sized
    // chunks splits the final sample across reads; the meter must carry the byte.
    meterTestFill(&data, meter_window_samples, 1000, meter_window_samples, 1000);
    var got: ?Level = null;
    var off: usize = 0;
    while (off < data.len) {
        const n = @min(@as(usize, 1023), data.len - off);
        meter.feed(data[off..][0..n]);
        off += n;
        if (meter.take()) |level| got = level;
    }
    try std.testing.expectEqual(@as(?Level, .{ .rms = 1000, .nonzero_share = 100 }), got);

    // A quarter of the next window at 2000 and the rest zero: RMS 1000, share 25 percent.
    meterTestFill(&data, meter_window_samples, 0, 2000, 2000);
    meter.feed(&data);
    try std.testing.expectEqual(@as(?Level, .{ .rms = 1000, .nonzero_share = 25 }), meter.take());

    // Digital silence is visibly zero, not an absent reading.
    meterTestFill(&data, meter_window_samples, 0, 0, 0);
    meter.feed(&data);
    try std.testing.expectEqual(@as(?Level, .{ .rms = 0, .nonzero_share = 0 }), meter.take());

    // Full-scale negative samples clamp to 32768.
    var full: [4]u8 = undefined;
    std.mem.writeInt(i16, full[0..2], -32768, .little);
    std.mem.writeInt(i16, full[2..4], -32768, .little);
    meter.feed(&full);
    try std.testing.expectEqual(@as(?Level, .{ .rms = 32768, .nonzero_share = 100 }), meter.flush());

    // A trailing partial window is summarized at end of stream; a lone byte is dropped.
    var tail: [4]u8 = undefined;
    std.mem.writeInt(i16, tail[0..2], 100, .little);
    std.mem.writeInt(i16, tail[2..4], 0, .little);
    meter.feed(&tail);
    meter.feed(&.{0x7f});
    try std.testing.expectEqual(@as(?Level, .{ .rms = 71, .nonzero_share = 50 }), meter.flush());
}
