//! format_tokens.zig — Context-column "Nk / Mk" formatting (PLAN.md §3.4).
//!
//! Port of the FASM oracle `src/app/format_tokens.inc:1-61` (format_tokens).
//! Renders "{used/1000}k / {window/1000}k", or when the window is at least
//! 1_000_000 tokens, "{used/1000}k / {window/1000000}M". All divisions are
//! integer (truncating), matching the oracle's `div`.
//!
//! Layer-2: depends on layout.zig + core/num.zig.

const std = @import("std");
const layout = @import("../layout.zig");
const num = @import("../core/num.zig");

/// formatTokens — write the Context cell for `used`/`window` tokens into `out`,
/// returning the byte count (format_tokens.inc:4). `out` must be large enough
/// (≤ ~24 bytes for u64 inputs).
///
/// Layout: "{used/1000}k / " then either "{window/1000000}M" (window ≥ 1e6,
/// format_tokens.inc:33-43) or "{window/1000}k" (format_tokens.inc:44-53).
pub fn formatTokens(out: []u8, used: u64, window: u64) usize {
    var i: usize = 0;

    // "{used/1000}k / "  (format_tokens.inc:15-28)
    i += num.formatU64(out[i..], used / 1000);
    std.debug.assert(out.len >= i + 4);
    out[i] = 'k';
    out[i + 1] = ' ';
    out[i + 2] = '/';
    out[i + 3] = ' ';
    i += 4;

    // window: M-suffix at/above 1e6, else k-suffix (format_tokens.inc:30-53).
    if (window >= 1_000_000) {
        i += num.formatU64(out[i..], window / 1_000_000);
        std.debug.assert(out.len >= i + 1);
        out[i] = 'M';
        i += 1;
    } else {
        i += num.formatU64(out[i..], window / 1000);
        std.debug.assert(out.len >= i + 1);
        out[i] = 'k';
        i += 1;
    }
    return i; // rbx - rbp (format_tokens.inc:55-56)
}

// ── tests ────────────────────────────────────────────────────────────────────

test "format_tokens.format" {
    const expectEqualStrings = std.testing.expectEqualStrings;
    var buf: [32]u8 = undefined;

    // small window (k / k): used=45_000, window=200_000 -> "45k / 200k".
    {
        const n = formatTokens(&buf, 45_000, 200_000);
        try expectEqualStrings("45k / 200k", buf[0..n]);
    }

    // large window (k / M): window=1_000_000 -> "/ 1M".
    {
        const n = formatTokens(&buf, 123_456, 1_000_000);
        try expectEqualStrings("123k / 1M", buf[0..n]);
    }

    // window exactly at the 1e6 boundary uses M (>= comparison, inc:33-34).
    {
        const n = formatTokens(&buf, 0, 1_000_000);
        try expectEqualStrings("0k / 1M", buf[0..n]);
    }

    // just below the boundary stays k.
    {
        const n = formatTokens(&buf, 0, 999_000);
        try expectEqualStrings("0k / 999k", buf[0..n]);
    }

    // truncating integer division: 1_999 used -> 1k; 1_500_000 window -> 1M.
    {
        const n = formatTokens(&buf, 1_999, 1_500_000);
        try expectEqualStrings("1k / 1M", buf[0..n]);
    }

    // zero used and small window.
    {
        const n = formatTokens(&buf, 0, 200_000);
        try expectEqualStrings("0k / 200k", buf[0..n]);
    }
}

comptime {
    std.debug.assert(layout.MAX_PANES > 0);
}
