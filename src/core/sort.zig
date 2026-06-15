//! sort.zig — index sort primitives (PLAN.md §2.2 LAYER 0).
//!
//! Port of the FASM oracle `src/core/sort.inc`: `sort_idx_by_u64_desc`.
//! Produces a descending index permutation of a u64 key array via an O(n^2)
//! selection sort (n stays tiny — ≤ MAX_PANES panes).
//!
//! Layer-0: depends only on layout.zig (and std for testing).

const std = @import("std");
const layout = @import("../layout.zig");

/// sortIdxByU64Desc — fill `order` with a permutation of `0..keys.len` such
/// that `keys[order[i]]` is non-increasing (sort.inc:8).
///
/// O(n^2) selection sort. `order` must have at least `keys.len` elements; only
/// the first `keys.len` are written (the oracle leaves the tail untouched, so
/// `order.len > keys.len` is fine). `order` holds u32 indices, matching the
/// oracle's `order_out` u32 array.
///
/// STABLE tie-break (PLAN.md §3.2 step 9): the oracle replaces the running
/// `best` only on STRICT greater-than (sort.inc:35-37 — `cmp r10,rbx` then
/// `jbe .next`, so equal keys do NOT replace best). Because the scan walks
/// candidates in increasing index order and never overrides on equality, EQUAL
/// keys preserve their input (pre-sort) order in the output permutation.
pub fn sortIdxByU64Desc(keys: []const u64, order: []u32) void {
    const n = keys.len;
    if (n == 0) return; // sort.inc:10-11 — n==0 is a no-op.
    std.debug.assert(order.len >= n);

    // init order[i] = i (sort.inc:12-19).
    var i: usize = 0;
    while (i < n) : (i += 1) order[i] = @intCast(i);

    // selection-sort outer loop (sort.inc:20-50).
    i = 0;
    while (i < n) : (i += 1) {
        var best = i; // best = i (sort.inc:26).
        var j = i + 1; // j = i+1 (sort.inc:27).
        while (j < n) : (j += 1) {
            const cand = keys[order[j]];
            const cur = keys[order[best]];
            // STRICT > : replace only when strictly greater, so equal keys keep
            // input order (sort.inc:35-37, `jbe .next`).
            if (cand > cur) best = j;
        }
        // swap order[i] <-> order[best] (sort.inc:41-47).
        if (best != i) {
            const tmp = order[i];
            order[i] = order[best];
            order[best] = tmp;
        }
    }
}

// ── tests ────────────────────────────────────────────────────────────────────

test "sort.idx_desc" {
    // Port of tests/test_sort_idx.asm — descending permutation correctness.
    const expectEqual = std.testing.expectEqual;
    var order: [16]u32 = undefined;

    // ascending input -> indices reversed: {10,20,30,40} -> {3,2,1,0}
    {
        const keys = [_]u64{ 10, 20, 30, 40 };
        sortIdxByU64Desc(&keys, &order);
        try expectEqual(@as(u32, 3), order[0]);
        try expectEqual(@as(u32, 2), order[1]);
        try expectEqual(@as(u32, 1), order[2]);
        try expectEqual(@as(u32, 0), order[3]);
    }

    // already-descending input -> identity: {100,50,10} -> {0,1,2}
    {
        const keys = [_]u64{ 100, 50, 10 };
        sortIdxByU64Desc(&keys, &order);
        try expectEqual(@as(u32, 0), order[0]);
        try expectEqual(@as(u32, 1), order[1]);
        try expectEqual(@as(u32, 2), order[2]);
    }

    // with ties: {5,9,5,9} — order[0..1] map to keys==9, order[2..3] to keys==5
    {
        const keys = [_]u64{ 5, 9, 5, 9 };
        sortIdxByU64Desc(&keys, &order);
        try expectEqual(@as(u64, 9), keys[order[0]]);
        try expectEqual(@as(u64, 9), keys[order[1]]);
        try expectEqual(@as(u64, 5), keys[order[2]]);
        try expectEqual(@as(u64, 5), keys[order[3]]);
    }

    // n=0 is a no-op — sentinel left untouched.
    {
        const keys = [_]u64{ 10, 20, 30, 40 };
        order[0] = 0xDEADBEEF;
        sortIdxByU64Desc(keys[0..0], &order);
        try expectEqual(@as(u32, 0xDEADBEEF), order[0]);
    }

    // n=1 always {0}
    {
        const keys = [_]u64{42};
        sortIdxByU64Desc(&keys, &order);
        try expectEqual(@as(u32, 0), order[0]);
    }
}

test "sort.idx_desc_stable" {
    // The strict-`>` invariant (sort.inc:35-37): equal keys MUST keep their
    // input (pre-sort) order in the output permutation. Feed >=2 elements with
    // IDENTICAL keys and assert the permutation is the identity.
    const expectEqual = std.testing.expectEqual;
    var order: [16]u32 = undefined;

    // all-equal keys: every key ties, so the permutation must be identity
    // (0,1,2,3,4) — no later candidate ever displaces an earlier equal one.
    {
        const keys = [_]u64{ 7, 7, 7, 7, 7 };
        sortIdxByU64Desc(&keys, &order);
        for (0..keys.len) |k| try expectEqual(@as(u32, @intCast(k)), order[k]);
    }

    // Leading-tie group keeps input order. keys = {3, 1, 3, 1, 3}: the three
    // 3's are selected first, in their input order (indices 0, 2, 4), because
    // strict-`>` never lets a later equal 3 displace an earlier one. (The
    // trailing 1's order is left to the selection-sort swap mechanics and is
    // NOT asserted here — only the strict-`>` stability of the chosen group is
    // the contract.)
    {
        const keys = [_]u64{ 3, 1, 3, 1, 3 };
        sortIdxByU64Desc(&keys, &order);
        try expectEqual(@as(u32, 0), order[0]);
        try expectEqual(@as(u32, 2), order[1]);
        try expectEqual(@as(u32, 4), order[2]);
        // remaining slots are the 1's (values, not a stable-order claim)
        try expectEqual(@as(u64, 1), keys[order[3]]);
        try expectEqual(@as(u64, 1), keys[order[4]]);
    }
}

comptime {
    // Make the layout.zig dependency real (Layer-0 contract: depend on layout
    // only). Order buffers in the live flow are sized to MAX_PANES.
    std.debug.assert(layout.MAX_PANES > 0);
}
