//! timefmt.zig — ISO-8601 → epoch + relative-time formatting (PLAN.md §2.2 L2).
//!
//! Port of the FASM oracle `src/app/timefmt.inc`:
//!   - iso8601ToEpoch  (timefmt.inc:50-171, helpers :7-48)
//!   - formatRelative  (timefmt.inc:173-252)
//!   - nowEpochSecs    (timefmt.inc:254-262)
//!
//! Accepted ISO input: "YYYY-MM-DDTHH:MM:SS[.fff][Z]" — at least 19 bytes
//! parsed positionally, no validation; extra bytes (sub-seconds, timezone) are
//! ignored. All times are treated as UTC.
//!
//! Layer-2: depends on layout.zig + core/num.zig + os/sys.zig.

const std = @import("std");
const layout = @import("../layout.zig");
const num = @import("../core/num.zig");
const sys = @import("../os/sys.zig");

/// Cumulative days before each month, non-leap (_data.inc:174).
const MONTH_OFF_NORMAL = [12]u64{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
/// Cumulative days before each month, leap year (_data.inc:176).
const MONTH_OFF_LEAP = [12]u64{ 0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335 };

/// _read_uint — value of exactly `ndigits` decimal digits at `s[off..]`
/// (timefmt.inc:7-23). No validation; mirrors the oracle's `val*10 + digit`.
fn readUint(s: []const u8, off: usize, ndigits: usize) u64 {
    var val: u64 = 0;
    var i: usize = 0;
    while (i < ndigits) : (i += 1) {
        val = val *% 10 +% (s[off + i] - '0');
    }
    return val;
}

/// _is_leap — Gregorian leap-year test (timefmt.inc:25-48).
fn isLeap(year: u64) bool {
    if (year % 4 != 0) return false;
    if (year % 100 != 0) return true; // div by 4 not 100 -> leap
    return year % 400 == 0; // div by 100 -> needs div by 400
}

/// iso8601ToEpoch — UTC epoch seconds for an ISO-8601 timestamp
/// (timefmt.inc:50-171). Parses Y[0..4) M[5..7) D[8..10) H[11..13) Mi[14..16)
/// S[17..19) positionally. `s` must be at least 19 bytes; extra bytes ignored.
pub fn iso8601ToEpoch(s: []const u8) u64 {
    const year = readUint(s, 0, 4); // [0..4)   (timefmt.inc:61-64)
    const month = readUint(s, 5, 2); // [5..7)   (timefmt.inc:65-69)
    const day = readUint(s, 8, 2); // [8..10)  (timefmt.inc:70-74)
    const hour = readUint(s, 11, 2); // [11..13) (timefmt.inc:75-79)
    const minute = readUint(s, 14, 2); // [14..16) (timefmt.inc:80-84)
    const second = readUint(s, 17, 2); // [17..19) (timefmt.inc:85-89)

    // days = (year-1970)*365 (timefmt.inc:93-97)
    var days: u64 = (year - 1970) * 365;

    // extra leap days since the epoch (timefmt.inc:99-119):
    //   floor((y-1)/4) - floor((y-1)/100) + floor((y-1)/400) - 477
    const ym1 = year - 1;
    const extra_leap = ym1 / 4 - ym1 / 100 + ym1 / 400 - 477;
    days += extra_leap;

    // month offset, using the leap table when this year is leap (:121-145).
    const off = if (isLeap(year)) MONTH_OFF_LEAP else MONTH_OFF_NORMAL;
    days += off[month - 1]; // dec r14 -> 0-indexed

    // + (day - 1) (timefmt.inc:147-149)
    days += day - 1;

    // epoch = days*86400 + H*3600 + Mi*60 + S (timefmt.inc:151-163)
    return days * 86400 + hour * 3600 + minute * 60 + second;
}

/// formatRelative — write a human relative-time string into `out`, returning
/// the byte count (timefmt.inc:173-252). `out` must hold the result (≤ ~10
/// bytes). Bands:
///   - now < then (future) OR diff < 60s  -> "< 1m"   (timefmt.inc:180-182,244)
///   - diff < 3600s                       -> "{m}m ago"
///   - diff < 86400s                      -> "{h}h ago"
///   - else                               -> "{d}d ago"
pub fn formatRelative(out: []u8, now: i64, then: i64) usize {
    // diff = now - then; future (js) is treated as < 1m (timefmt.inc:179-180).
    const diff = now - then;
    if (diff < 60) { // covers future (<0) and < 1m (timefmt.inc:244-249).
        const lt1m = "< 1m";
        std.debug.assert(out.len >= lt1m.len);
        @memcpy(out[0..lt1m.len], lt1m);
        return lt1m.len;
    }
    const d: u64 = @intCast(diff);

    // Pick unit/value/suffix-letter per band (timefmt.inc:181-242).
    var value: u64 = undefined;
    var letter: u8 = undefined;
    if (d < 3600) {
        value = d / 60;
        letter = 'm';
    } else if (d < 86400) {
        value = d / 3600;
        letter = 'h';
    } else {
        value = d / 86400;
        letter = 'd';
    }

    // "{value}{letter} ago" (e.g. format_u64 then ", ago" tail).
    const n = num.formatU64(out, value);
    std.debug.assert(out.len >= n + 5);
    out[n] = letter;
    out[n + 1] = ' ';
    out[n + 2] = 'a';
    out[n + 3] = 'g';
    out[n + 4] = 'o';
    return n + 5;
}

/// nowEpochSecs — current CLOCK_REALTIME seconds (timefmt.inc:254-262).
pub fn nowEpochSecs() i64 {
    var ts: sys.timespec = undefined;
    _ = sys.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "timefmt.relative" {
    // Port of tests/test_timefmt.asm (iso8601_to_epoch + format_relative).
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;

    // iso8601_to_epoch
    try expectEqual(@as(u64, 0), iso8601ToEpoch("1970-01-01T00:00:00.000Z"));
    try expectEqual(@as(u64, 1735689600), iso8601ToEpoch("2025-01-01T00:00:00.000Z"));
    // leap day
    try expectEqual(@as(u64, 1709210096), iso8601ToEpoch("2024-02-29T12:34:56.000Z"));

    var outbuf: [32]u8 = undefined;

    // diff = 0 -> "< 1m"
    {
        const n = formatRelative(&outbuf, 1000, 1000);
        try expectEqual(@as(usize, 4), n);
        try expectEqualStrings("< 1m", outbuf[0..n]);
    }

    // diff = 120 -> "2m ago"
    {
        const n = formatRelative(&outbuf, 5000, 4880);
        try expectEqual(@as(usize, 6), n);
        try expectEqualStrings("2m ago", outbuf[0..n]);
    }

    // diff = 10800 = 3h -> "3h ago"
    {
        const n = formatRelative(&outbuf, 100000, 89200);
        try expectEqual(@as(usize, 6), n);
        try expectEqualStrings("3h ago", outbuf[0..n]);
    }

    // future (now < then) -> "< 1m" (timefmt.inc:180 `js .lt1m`).
    {
        const n = formatRelative(&outbuf, 1000, 5000);
        try expectEqualStrings("< 1m", outbuf[0..n]);
    }

    // just under a minute -> "< 1m"; exactly 60 -> "1m ago".
    {
        var n = formatRelative(&outbuf, 1059, 1000); // diff 59
        try expectEqualStrings("< 1m", outbuf[0..n]);
        n = formatRelative(&outbuf, 1060, 1000); // diff 60
        try expectEqualStrings("1m ago", outbuf[0..n]);
    }

    // days band: diff = 2*86400 -> "2d ago".
    {
        const n = formatRelative(&outbuf, 2 * 86400, 0);
        try expectEqualStrings("2d ago", outbuf[0..n]);
    }

    // nowEpochSecs is monotonic-ish and positive in this era.
    try std.testing.expect(nowEpochSecs() > 1700000000);
}

comptime {
    std.debug.assert(layout.MAX_PANES > 0);
}
