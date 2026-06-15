//! num.zig — integer parse/format primitives (PLAN.md §2.2 LAYER 0).
//!
//! Ports of the FASM oracle `src/core/num.inc`: `parse_u64` and `format_u64`.
//! Idiomatic Zig: slices in, a small struct / length out, where the oracle's
//! contract permits it.
//!
//! Layer-0: depends only on layout.zig (and std for testing).

const std = @import("std");
const layout = @import("../layout.zig");

/// Result of `parseU64`: the accumulated value and the number of leading bytes
/// that were decimal digits (the oracle's rax / rdx).
pub const ParseResult = struct {
    value: u64,
    consumed: usize,
};

/// parseU64 — read decimal digits from the front of `src` (num.inc:7).
///
/// Consumes bytes while the index is in range AND the byte is '0'..'9',
/// accumulating `value = value*10 + digit`. Stops at the first non-digit (or at
/// `src.len`). An empty slice or a leading non-digit yields `{ .value = 0,
/// .consumed = 0 }`. Honours `src.len` exactly (a digit past the slice end is
/// never read). No overflow check — matching the oracle, callers guarantee the
/// digit run fits in 64 bits (token counts ≪ 2^63).
pub fn parseU64(src: []const u8) ParseResult {
    var value: u64 = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c < '0' or c > '9') break;
        // value = value*10 + digit; wrapping mirrors the oracle's no-overflow
        // contract (callers ensure inputs fit).
        value = value *% 10 +% (c - '0');
    }
    return .{ .value = value, .consumed = i };
}

/// formatU64 — write `value` as decimal into `dst`, returning the byte count
/// (num.inc:29). No NUL is written. Zero formats as the single byte "0"
/// (min length 1). `dst` must hold at least the rendered length; a u64 needs at
/// most 20 bytes. Output is left-aligned at `dst[0]`.
pub fn formatU64(dst: []u8, value: u64) usize {
    // Render backward into a scratch buffer, then copy forward — mirrors the
    // oracle's div-loop filling toward _fmt_tmp_end and a final rep movsb.
    var tmp: [20]u8 = undefined;
    var n: usize = 0;
    var v = value;
    while (true) {
        tmp[tmp.len - 1 - n] = '0' + @as(u8, @intCast(v % 10));
        n += 1;
        v /= 10;
        if (v == 0) break;
    }
    std.debug.assert(dst.len >= n);
    const start = tmp.len - n;
    var i: usize = 0;
    while (i < n) : (i += 1) dst[i] = tmp[start + i];
    return n;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "num.parse_u64" {
    // Port of tests/test_parse_u64.asm, plus the digit cases JSONL parsing
    // exercises (test_parse_jsonl.asm token fields), per PLAN Gate 1.
    const expectEqual = std.testing.expectEqual;

    // "0" -> 0, consumed 1
    {
        const r = parseU64("0");
        try expectEqual(@as(u64, 0), r.value);
        try expectEqual(@as(usize, 1), r.consumed);
    }
    // "12345" -> 12345, consumed 5
    {
        const r = parseU64("12345");
        try expectEqual(@as(u64, 12345), r.value);
        try expectEqual(@as(usize, 5), r.consumed);
    }
    // "42abc" -> 42, consumed 2 (stop at first non-digit)
    {
        const r = parseU64("42abc");
        try expectEqual(@as(u64, 42), r.value);
        try expectEqual(@as(usize, 2), r.consumed);
    }
    // "" -> 0, consumed 0
    {
        const r = parseU64("");
        try expectEqual(@as(u64, 0), r.value);
        try expectEqual(@as(usize, 0), r.consumed);
    }
    // "abc" -> 0, consumed 0 (leading non-digit)
    {
        const r = parseU64("abc");
        try expectEqual(@as(u64, 0), r.value);
        try expectEqual(@as(usize, 0), r.consumed);
    }
    // large: "1234567890123" -> 1234567890123, consumed 13
    {
        const r = parseU64("1234567890123");
        try expectEqual(@as(u64, 1234567890123), r.value);
        try expectEqual(@as(usize, 13), r.consumed);
    }
    // honour len: "999" with len=2 -> 99, consumed 2
    {
        const r = parseU64("999"[0..2]);
        try expectEqual(@as(u64, 99), r.value);
        try expectEqual(@as(usize, 2), r.consumed);
    }

    // JSONL token-field digit cases (test_parse_jsonl.asm fixture values). The
    // JSONL parser hands parseU64 the slice starting right after a `:` and
    // relies on the stop-at-non-digit contract (digits run up to a ',' or '}').
    {
        const r = parseU64("1000,");
        try expectEqual(@as(u64, 1000), r.value);
        try expectEqual(@as(usize, 4), r.consumed);
    }
    {
        const r = parseU64("200,");
        try expectEqual(@as(u64, 200), r.value);
        try expectEqual(@as(usize, 3), r.consumed);
    }
    {
        const r = parseU64("300,");
        try expectEqual(@as(u64, 300), r.value);
        try expectEqual(@as(usize, 3), r.consumed);
    }
    {
        const r = parseU64("42}");
        try expectEqual(@as(u64, 42), r.value);
        try expectEqual(@as(usize, 2), r.consumed);
    }
    // leading zero is just a digit (value 0, fully consumed)
    {
        const r = parseU64("0}");
        try expectEqual(@as(u64, 0), r.value);
        try expectEqual(@as(usize, 1), r.consumed);
    }
    // multi-digit with leading zeros: "007," -> 7, consumed 3
    {
        const r = parseU64("007,");
        try expectEqual(@as(u64, 7), r.value);
        try expectEqual(@as(usize, 3), r.consumed);
    }
}

test "num.format_u64" {
    // Port of tests/test_format_u64.asm.
    const expectEqual = std.testing.expectEqual;
    var buf: [32]u8 = undefined;

    // 0 -> "0", len 1
    {
        const n = formatU64(&buf, 0);
        try expectEqual(@as(usize, 1), n);
        try expectEqual(@as(u8, '0'), buf[0]);
    }
    // 7 -> "7"
    {
        const n = formatU64(&buf, 7);
        try expectEqual(@as(usize, 1), n);
        try expectEqual(@as(u8, '7'), buf[0]);
    }
    // 12345 -> "12345", len 5
    {
        const n = formatU64(&buf, 12345);
        try expectEqual(@as(usize, 5), n);
        try std.testing.expectEqualStrings("12345", buf[0..n]);
    }
    // round-trip: format then parse reconstructs the value
    {
        const n = formatU64(&buf, 9876543210);
        const r = parseU64(buf[0..n]);
        try expectEqual(@as(u64, 9876543210), r.value);
        try expectEqual(n, r.consumed);
    }
    // u64 max round-trips (20 digits, the buffer-size boundary)
    {
        const n = formatU64(&buf, std.math.maxInt(u64));
        try expectEqual(@as(usize, 20), n);
        const r = parseU64(buf[0..n]);
        try expectEqual(@as(u64, std.math.maxInt(u64)), r.value);
        try expectEqual(n, r.consumed);
    }
}

comptime {
    // Make the layout.zig dependency real (Layer-0 contract: depend on layout
    // only).
    std.debug.assert(layout.MAX_PANES > 0);
}
