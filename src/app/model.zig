//! model.zig — model id → display name + context window (PLAN.md §3.5).
//!
//! Port of the FASM oracle: the static `_model_table` (src/_data.inc:90-139)
//! and the lookup/format procs `_model_lookup`, `model_display_name`,
//! `model_context_window` (src/app/model.inc:7-102).
//!
//! Lookup is an EXACT, full-length match of the model id against the table
//! (model.inc:18-30: same id_len AND memcmp==0). An unknown id maps to the id
//! itself (verbatim, truncated to the caller's buffer) with the default
//! 1000000-token window (DEFAULT_WINDOW; raised from the legacy 200000).
//!
//! Layer-2: depends on layout.zig + core/str.zig.

const std = @import("std");
const layout = @import("../layout.zig");
const str = @import("../core/str.zig");

/// One model-table row (the in-memory view of a _MODEL_REC_BYTES=40 record).
pub const Model = struct {
    id: []const u8, // _m_*    (the JSONL model string, exact match)
    display: []const u8, // _d_*    (PLAN.md §3.5 friendly name)
    window: u64, // context window in tokens
};

/// The frozen model table, transcribed verbatim from `_model_table`
/// (_data.inc:131-138). Order is preserved (lookup is exact-match so order is
/// not load-bearing, but parity is kept anyway).
pub const TABLE = [_]Model{
    .{ .id = "claude-opus-4-7", .display = "Opus 4.7", .window = 1000000 },
    .{ .id = "claude-opus-4-6", .display = "Opus 4.6", .window = 1000000 },
    .{ .id = "claude-sonnet-4-6", .display = "Sonnet 4.6", .window = 200000 },
    .{ .id = "claude-haiku-4-5-20251001", .display = "Haiku 4.5", .window = 200000 },
    .{ .id = "claude-sonnet-4-5-20250514", .display = "Sonnet 4.5", .window = 200000 },
    .{ .id = "claude-opus-4-20250514", .display = "Opus 4", .window = 200000 },
    .{ .id = "claude-sonnet-4-20250514", .display = "Sonnet 4", .window = 200000 },
};

/// Default context window for an unknown id (model.inc:99). Raised from the
/// legacy 200000 to 1000000: the current Opus line (4.6+) ships a 1M window and
/// new model ids land here before a table row is added, so 1M is the better
/// default. Mirrored in the FASM oracle (model.inc + fast_recon.asm).
pub const DEFAULT_WINDOW: u64 = 1000000;

/// _model_lookup — the table row whose id exactly equals `id`, or null
/// (model.inc:7-42). Exact length + byte match.
fn lookup(id: []const u8) ?*const Model {
    for (&TABLE) |*m| {
        if (std.mem.eql(u8, m.id, id)) return m;
    }
    return null;
}

/// modelDisplayName — write the friendly display name for `id` into `out`,
/// returning the number of bytes written (model.inc:46-71). For a known id the
/// display string is copied (truncated to `out.len`). For an unknown id the raw
/// `id` is echoed verbatim (also truncated to `out.len`, model.inc:73-88).
pub fn modelDisplayName(id: []const u8, out: []u8) usize {
    const src: []const u8 = if (lookup(id)) |m| m.display else id;
    const n = @min(src.len, out.len); // cap clamp (model.inc:60-62 / :77-79).
    _ = str.memcpy(out[0..n], src[0..n]);
    return n;
}

/// modelContextWindow — context window in tokens for `id`, or DEFAULT_WINDOW
/// (1000000) if unknown (model.inc:91-102).
pub fn modelContextWindow(id: []const u8) u64 {
    if (lookup(id)) |m| return m.window;
    return DEFAULT_WINDOW;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "model.map" {
    // Port of tests/test_model.asm.
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;

    var obuf: [64]u8 = undefined;

    // opus 4.7 -> "Opus 4.7"
    {
        const n = modelDisplayName("claude-opus-4-7", &obuf);
        try expectEqual(@as(usize, 8), n);
        try expectEqualStrings("Opus 4.7", obuf[0..n]);
    }

    // sonnet-4-6 -> "Sonnet 4.6"
    {
        const n = modelDisplayName("claude-sonnet-4-6", &obuf);
        try expectEqual(@as(usize, 10), n);
        try expectEqualStrings("Sonnet 4.6", obuf[0..n]);
    }

    // unknown -> echo input verbatim
    {
        const unk = "claude-something-else";
        const n = modelDisplayName(unk, &obuf);
        try expectEqual(@as(usize, unk.len), n);
        try expectEqualStrings(unk, obuf[0..n]);
    }

    // context window: opus-4-7 = 1_000_000
    try expectEqual(@as(u64, 1000000), modelContextWindow("claude-opus-4-7"));
    // sonnet-4-6 = 200000
    try expectEqual(@as(u64, 200000), modelContextWindow("claude-sonnet-4-6"));
    // unknown = 1000000 (default raised from legacy 200000)
    try expectEqual(@as(u64, 1000000), modelContextWindow("claude-something-else"));

    // verbatim truncation to the buffer cap (model.inc:77-79). An unknown id
    // longer than the buffer is clamped.
    {
        var tiny: [4]u8 = undefined;
        const n = modelDisplayName("claude-something-else", &tiny);
        try expectEqual(@as(usize, 4), n);
        try expectEqualStrings("clau", tiny[0..n]);
    }

    // a prefix of a known id is NOT a match (exact length required).
    {
        try expectEqual(@as(u64, 1000000), modelContextWindow("claude-opus-4"));
        const n = modelDisplayName("claude-opus-4", &obuf);
        try expectEqualStrings("claude-opus-4", obuf[0..n]);
    }
}

comptime {
    // Layer dependency: the table mirrors the FASM record stride.
    std.debug.assert(layout.MAX_PANES > 0);
}
