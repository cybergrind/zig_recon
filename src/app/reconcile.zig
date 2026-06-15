//! reconcile.zig — reconcile pane status/last-activity vs JSONL mtime
//! (PLAN.md §2.2 LAYER 3).
//!
//! Port of the FASM oracle `src/app/reconcile.inc:29-56`
//! (reconcile_status_last). Three mtime-age bands (reconcile.inc:9-21):
//!
//!   age ≤ FRESH_SECS (30)         -> force WORKING, bump ts_epoch up to mtime.
//!   FRESH_SECS < age ≤ STALE_SECS -> trust the spinner classifier (no change).
//!   age > STALE_SECS (1800)       -> only flip WORKING -> IDLE (ts unchanged).
//!
//! A negative mtime means "no JSONL" and the row is left untouched
//! (reconcile.inc:30-31).
//!
//! Layer-3: depends on layout.zig (status codes + band constants).

const std = @import("std");
const layout = @import("../layout.zig");

/// The fields of a row record that reconcile reads/writes, accessed by the FASM
/// code through ROW_OFF_STATUS / ROW_OFF_TS_EPOCH. `status` holds a STATUS_*
/// code (layout.zig); `ts_epoch` is the descending sort key.
pub const Row = struct {
    status: u64, // ROW_OFF_STATUS
    ts_epoch: u64, // ROW_OFF_TS_EPOCH
};

/// reconcileStatusLast — apply the mtime-age reconciliation rule to `row` in
/// place (reconcile.inc:29-56). `mtime` is the JSONL file's mtime in epoch
/// seconds, or any negative value when no JSONL is available. `now` is the
/// current epoch seconds.
pub fn reconcileStatusLast(row: *Row, mtime: i64, now: i64) void {
    if (mtime < 0) return; // no mtime -> no change (reconcile.inc:30-31).

    const age = now - mtime; // age = now - mtime (reconcile.inc:33-34).

    if (age <= layout.FRESH_SECS) {
        // fresh: force WORKING, bump ts up to mtime if mtime is newer
        // (reconcile.inc:38-44; `ja .not_fresh` so age==FRESH is still fresh).
        row.status = layout.STATUS_WORKING;
        const m: u64 = @intCast(mtime);
        if (m > row.ts_epoch) row.ts_epoch = m; // `jbe .ret` keeps the larger.
        return;
    }

    if (age <= layout.STALE_SECS) return; // middle band: trust spinner (:47-48).

    // very stale: only override WORKING -> IDLE (reconcile.inc:50-54).
    if (row.status == layout.STATUS_WORKING) {
        row.status = layout.STATUS_IDLE;
    }
}

// ── tests ────────────────────────────────────────────────────────────────────

test "reconcile.status_last" {
    // Port of tests/test_reconcile.asm.
    const expectEqual = std.testing.expectEqual;
    const NOW: i64 = 1000000;

    // case A: mtime fresh, already WORKING, ts old -> WORKING + ts bumped.
    {
        var row = Row{ .status = layout.STATUS_WORKING, .ts_epoch = NOW - 3600 };
        reconcileStatusLast(&row, NOW - 5, NOW);
        try expectEqual(layout.STATUS_WORKING, row.status);
        try expectEqual(@as(u64, NOW - 5), row.ts_epoch); // bumped to mtime
    }

    // case B: mtime fresh, status IDLE, ts old -> WORKING + bump.
    {
        var row = Row{ .status = layout.STATUS_IDLE, .ts_epoch = NOW - 3600 };
        reconcileStatusLast(&row, NOW - 10, NOW);
        try expectEqual(layout.STATUS_WORKING, row.status);
        try expectEqual(@as(u64, NOW - 10), row.ts_epoch);
    }

    // case C: middle band (300 s stale) + WORKING -> unchanged.
    {
        var row = Row{ .status = layout.STATUS_WORKING, .ts_epoch = NOW - 300 };
        reconcileStatusLast(&row, NOW - 300, NOW);
        try expectEqual(layout.STATUS_WORKING, row.status); // spinner trusted
        try expectEqual(@as(u64, NOW - 300), row.ts_epoch);
    }

    // case C2: very stale (>STALE_SECS) + WORKING -> flip to IDLE; ts unchanged.
    {
        var row = Row{ .status = layout.STATUS_WORKING, .ts_epoch = NOW - 3600 };
        reconcileStatusLast(&row, NOW - 2880, NOW);
        try expectEqual(layout.STATUS_IDLE, row.status);
        try expectEqual(@as(u64, NOW - 3600), row.ts_epoch); // unchanged
    }

    // case D: very stale + IDLE -> unchanged.
    {
        var row = Row{ .status = layout.STATUS_IDLE, .ts_epoch = NOW - 3600 };
        reconcileStatusLast(&row, NOW - 2880, NOW);
        try expectEqual(layout.STATUS_IDLE, row.status);
        try expectEqual(@as(u64, NOW - 3600), row.ts_epoch);
    }

    // case E: no mtime (-1) + WORKING -> unchanged (no signal).
    {
        var row = Row{ .status = layout.STATUS_WORKING, .ts_epoch = NOW - 60 };
        reconcileStatusLast(&row, -1, NOW);
        try expectEqual(layout.STATUS_WORKING, row.status);
        try expectEqual(@as(u64, NOW - 60), row.ts_epoch);
    }

    // case F: status NEW (0) preserved (no-mtime path leaves it alone).
    {
        var row = Row{ .status = layout.STATUS_NEW, .ts_epoch = 0 };
        reconcileStatusLast(&row, -1, NOW);
        try expectEqual(layout.STATUS_NEW, row.status);
    }

    // boundary: age exactly FRESH_SECS is still "fresh" (`ja` not `jae`).
    {
        var row = Row{ .status = layout.STATUS_IDLE, .ts_epoch = 0 };
        reconcileStatusLast(&row, NOW - @as(i64, @intCast(layout.FRESH_SECS)), NOW);
        try expectEqual(layout.STATUS_WORKING, row.status);
    }

    // fresh but mtime NOT newer than existing ts -> ts kept (`jbe .ret`).
    {
        var row = Row{ .status = layout.STATUS_IDLE, .ts_epoch = NOW };
        reconcileStatusLast(&row, NOW - 5, NOW);
        try expectEqual(layout.STATUS_WORKING, row.status);
        try expectEqual(@as(u64, NOW), row.ts_epoch); // not lowered
    }
}

comptime {
    std.debug.assert(layout.FRESH_SECS == 30 and layout.STALE_SECS == 1800);
}
