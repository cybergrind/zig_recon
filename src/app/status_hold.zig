//! status_hold.zig — debounce Working→Idle transitions (PLAN.md §3.6).
//!
//! Port of the FASM oracle `src/app/status_hold.inc`. The raw classifier
//! flickers between Working and Idle as the spinner line scrolls during a
//! single assistant turn. We persist the last "we saw it Working" timestamp
//! per pid and report Working for HOLD_SECS after that, even when the latest
//! classification says Idle.
//!
//! State is a small linear-probe table (HOLD_ENTRIES slots); pid 0 marks an
//! empty slot. When the table fills, `statusWithHold` evicts the slot with the
//! oldest stamp. The table lives in the runtime arena (arena.zig:
//! `holdSlot` / `HOLD_REC_BYTES` / `HOLD_OFF_PID` / `HOLD_OFF_EPOCH`), so the
//! byte geometry stays under the single ownership root, exactly as the FASM
//! version keeps it at ARENA_OFF_HOLD_*.
//!
//! Layer-3: depends on layout.zig (status codes / HOLD_SECS / HOLD_ENTRIES) and
//! os/arena.zig (the table region).

const std = @import("std");
const layout = @import("../layout.zig");
const arena = @import("../os/arena.zig");

/// Read the pid stored in hold slot `i` (HOLD_OFF_PID, status_hold.inc:78).
inline fn slotPid(i: usize) u64 {
    const rec = arena.g.holdSlot(i);
    return std.mem.readInt(u64, rec[arena.HOLD_OFF_PID..][0..8], .little);
}

/// Read the last-Working epoch in hold slot `i` (HOLD_OFF_EPOCH).
inline fn slotEpoch(i: usize) u64 {
    const rec = arena.g.holdSlot(i);
    return std.mem.readInt(u64, rec[arena.HOLD_OFF_EPOCH..][0..8], .little);
}

/// Store `pid` into hold slot `i`.
inline fn setSlotPid(i: usize, pid: u64) void {
    const rec = arena.g.holdSlot(i);
    std.mem.writeInt(u64, rec[arena.HOLD_OFF_PID..][0..8], pid, .little);
}

/// Store the last-Working `epoch` into hold slot `i`.
inline fn setSlotEpoch(i: usize, epoch: u64) void {
    const rec = arena.g.holdSlot(i);
    std.mem.writeInt(u64, rec[arena.HOLD_OFF_EPOCH..][0..8], epoch, .little);
}

/// _find_slot (status_hold.inc:95) — index of the slot holding `pid`, or null.
fn findSlot(pid: u64) ?usize {
    var i: usize = 0;
    while (i < layout.HOLD_ENTRIES) : (i += 1) {
        if (slotPid(i) == pid) return i;
    }
    return null;
}

/// _find_free_or_oldest (status_hold.inc:114) — first slot with pid==0, else
/// the slot with the smallest stamp. Always returns a valid index. The oracle
/// seeds oldest from slot 0 and keeps a strict `<` comparison, so ties resolve
/// to the lowest index.
fn findFreeOrOldest() usize {
    var oldest_idx: usize = 0;
    var oldest_ts: u64 = slotEpoch(0);
    var i: usize = 0;
    while (i < layout.HOLD_ENTRIES) : (i += 1) {
        if (slotPid(i) == 0) return i;
        const ts = slotEpoch(i);
        if (ts < oldest_ts) {
            oldest_ts = ts;
            oldest_idx = i;
        }
    }
    return oldest_idx;
}

/// statusHoldReset (status_hold.inc:16) — wipe the table (tests / TUI startup).
pub fn statusHoldReset() void {
    @memset(arena.g.status_hold[0..], 0);
}

/// statusWithHold (status_hold.inc:33) — apply the per-pid debounce.
///   - raw == WORKING: stamp (pid, now); insert / update / evict-oldest, and
///                     return WORKING.
///   - raw == IDLE:    if pid is tracked within HOLD_SECS of now, upgrade to
///                     WORKING; else pass IDLE through.
///   - any other raw:  returned unchanged (INPUT / NEW pass through).
pub fn statusWithHold(pid: u64, raw: u64, now: u64) u64 {
    if (raw == layout.STATUS_WORKING) {
        // .stamp — insert/update/evict, then report Working.
        const idx = findSlot(pid) orelse blk: {
            const free = findFreeOrOldest();
            setSlotPid(free, pid);
            break :blk free;
        };
        setSlotEpoch(idx, now);
        return layout.STATUS_WORKING;
    }

    if (raw == layout.STATUS_IDLE) {
        // .check_hold — held only if tracked AND within HOLD_SECS.
        if (findSlot(pid)) |idx| {
            const elapsed = now -% slotEpoch(idx);
            if (elapsed <= layout.HOLD_SECS) return layout.STATUS_WORKING;
        }
        return layout.STATUS_IDLE;
    }

    // INPUT / NEW / anything else passes through.
    return raw;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "status_hold.hold" {
    // Port of tests/test_status_hold.asm.
    const expectEqual = std.testing.expectEqual;
    const W = layout.STATUS_WORKING;
    const I = layout.STATUS_IDLE;

    statusHoldReset();

    // 1. raw=Idle with no history → Idle.
    try expectEqual(I, statusWithHold(4321, I, 100));

    // 2. raw=Working stamps the pid; subsequent Idle within HOLD → Working.
    try expectEqual(W, statusWithHold(4321, W, 100));
    try expectEqual(W, statusWithHold(4321, I, 110));
    try expectEqual(W, statusWithHold(4321, I, 130)); // exactly at boundary still held

    // 3. once HOLD elapsed, Idle returns Idle.
    try expectEqual(I, statusWithHold(4321, I, 131));

    // 4. a fresh Working refreshes the stamp.
    try expectEqual(W, statusWithHold(4321, W, 200));
    try expectEqual(W, statusWithHold(4321, I, 220));

    // 5. different pids do not bleed into each other.
    statusHoldReset();
    try expectEqual(W, statusWithHold(1111, W, 100));
    try expectEqual(I, statusWithHold(2222, I, 110)); // 2222 has no history
    try expectEqual(W, statusWithHold(1111, I, 110)); // 1111 still held

    // 6. INPUT and NEW pass through verbatim.
    statusHoldReset();
    try expectEqual(layout.STATUS_INPUT, statusWithHold(4321, layout.STATUS_INPUT, 100));
    try expectEqual(layout.STATUS_NEW, statusWithHold(4321, layout.STATUS_NEW, 100));
}

comptime {
    // Layer contract: the table geometry comes from layout.zig / arena.zig.
    std.debug.assert(layout.HOLD_ENTRIES > 0);
    std.debug.assert(arena.HOLD_REC_BYTES == 16);
    std.debug.assert(arena.HOLD_OFF_PID == 0);
    std.debug.assert(arena.HOLD_OFF_EPOCH == 8);
}
