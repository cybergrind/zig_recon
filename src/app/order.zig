//! order.zig — compute pane display order from per-row activity epochs
//! (PLAN.md §3.2 step 9).
//!
//! Port of the FASM oracle `src/app/order.inc` (compute_pane_order) layered on
//! `src/core/sort.inc:8-53` (sort_idx_by_u64_desc). It copies each row's
//! ts_epoch into `keys_scratch[i]` (in ROW order, not sorted — that's an
//! explicit contract, test_compute_order.asm:40), then runs the descending
//! index sort to populate `order_out`.
//!
//! The sort's tie-break is STRICT `>` (sort.inc:35-37, `jbe .next`), so EQUAL
//! ts_epoch keys preserve their input order in the output permutation
//! (PLAN.md §3.2 step 9). n==0 is a no-op (order.inc:19-20).
//!
//! Layer-3: depends on layout.zig + core/sort.zig.

const std = @import("std");
const layout = @import("../layout.zig");
const sort = @import("../core/sort.zig");

/// The single row field this module reads: the descending sort key, accessed by
/// the FASM code at ROW_OFF_TS_EPOCH (order.inc:34).
pub const Row = struct {
    ts_epoch: u64,
};

/// computePaneOrder — fill `order_out[0..rows.len)` with a permutation that
/// places the largest ts_epoch first (order.inc:8-50). `keys_scratch` receives
/// each row's ts_epoch IN ROW ORDER (the contract the bridge test pins). Both
/// `order_out` and `keys_scratch` must have at least `rows.len` elements.
///
/// rows.len==0 is a no-op (order.inc:19-20): neither buffer is touched.
pub fn computePaneOrder(rows: []const Row, order_out: []u32, keys_scratch: []u64) void {
    const n = rows.len;
    if (n == 0) return; // order.inc:19-20

    std.debug.assert(keys_scratch.len >= n);
    std.debug.assert(order_out.len >= n);

    // keys_scratch[i] <- rows[i].ts_epoch, in row order (order.inc:27-37).
    var i: usize = 0;
    while (i < n) : (i += 1) keys_scratch[i] = rows[i].ts_epoch;

    // descending index sort; strict-`>` tie-break keeps equal keys stable
    // (order.inc:39-42 -> sort.inc).
    sort.sortIdxByU64Desc(keys_scratch[0..n], order_out);
}

// ── tests ────────────────────────────────────────────────────────────────────

test "order.compute" {
    // Port of tests/test_compute_order.asm.
    const expectEqual = std.testing.expectEqual;

    var order: [8]u32 = undefined;
    var keys: [8]u64 = undefined;

    // epochs = [100, 300, 200]
    const rows = [_]Row{ .{ .ts_epoch = 100 }, .{ .ts_epoch = 300 }, .{ .ts_epoch = 200 } };
    computePaneOrder(&rows, &order, &keys);

    // expected order: 1 (300), 2 (200), 0 (100)
    try expectEqual(@as(u32, 1), order[0]);
    try expectEqual(@as(u32, 2), order[1]);
    try expectEqual(@as(u32, 0), order[2]);

    // keys must mirror ts_epoch in ROW order (not sorted) — the contract.
    try expectEqual(@as(u64, 100), keys[0]);
    try expectEqual(@as(u64, 300), keys[1]);
    try expectEqual(@as(u64, 200), keys[2]);

    // n=0 is a no-op (must not touch the buffers).
    {
        order[0] = 0xDEAD;
        computePaneOrder(rows[0..0], &order, &keys);
        try expectEqual(@as(u32, 0xDEAD), order[0]);
    }

    // n=1 must yield order=[0].
    {
        order[0] = 0xFFFFFFFF;
        const one = [_]Row{.{ .ts_epoch = 42 }};
        computePaneOrder(&one, &order, &keys);
        try expectEqual(@as(u32, 0), order[0]);
    }
}

test "order.equal_key_stable" {
    // Focused ≥2-equal-key test: rows with IDENTICAL ts_epoch MUST keep their
    // input (row) order in the output permutation (PLAN.md §3.2 step 9, the
    // strict-`>` tie-break of sort.inc:35-37).
    const expectEqual = std.testing.expectEqual;

    var order: [8]u32 = undefined;
    var keys: [8]u64 = undefined;

    // All four keys equal -> permutation is the identity (no later equal key
    // ever displaces an earlier one).
    {
        const rows = [_]Row{
            .{ .ts_epoch = 500 },
            .{ .ts_epoch = 500 },
            .{ .ts_epoch = 500 },
            .{ .ts_epoch = 500 },
        };
        computePaneOrder(&rows, &order, &keys);
        for (0..rows.len) |k| try expectEqual(@as(u32, @intCast(k)), order[k]);
    }

    // A leading tie-group keeps input order ahead of a smaller key. Two equal
    // 900's (rows 0 and 2) must appear first, in that order, then the 100.
    {
        const rows = [_]Row{
            .{ .ts_epoch = 900 },
            .{ .ts_epoch = 100 },
            .{ .ts_epoch = 900 },
        };
        computePaneOrder(&rows, &order, &keys);
        try expectEqual(@as(u32, 0), order[0]); // first 900 (input order)
        try expectEqual(@as(u32, 2), order[1]); // second 900 (input order)
        try expectEqual(@as(u32, 1), order[2]); // the 100 last
    }
}

comptime {
    std.debug.assert(layout.ROW_OFF_TS_EPOCH > 0);
}
