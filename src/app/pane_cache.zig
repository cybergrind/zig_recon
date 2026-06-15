//! pane_cache.zig — per-pid cache of the stable parts of a row
//! (PLAN.md §2.2 LAYER 3).
//!
//! Port of the FASM oracle `src/app/pane_cache.inc` + `cache_layout.inc`. The
//! cache is PCACHE_ENTRIES (64) fixed slots, each PCACHE_BYTES (1632). A slot's
//! `pid == 0` marks it free. Cached: cwd, git_info, JSONL session uuid, JSONL
//! absolute path — the bits that don't change tick-to-tick. Volatile state
//! (status / tokens / timestamps) is NOT cached.
//!
//! The FASM version keeps the slot array in the mmap'd arena (ARENA_OFF_PCACHE)
//! so it isn't materialized in the binary; here the slot array is an inline
//! field of the Cache struct, with the same byte layout enforced by `Slot`'s
//! offsets (asserted against layout.zig below).
//!
//! Layer-3: depends on layout.zig.

const std = @import("std");
const layout = @import("../layout.zig");

/// PCACHE_ENTRIES (pane_cache.inc:11) — number of slots / linear-probe span.
pub const ENTRIES: usize = 64;

/// One cache slot — a PCACHE_BYTES record. Fields land at the cache_layout.inc
/// offsets (verified by the comptime block below). `pid == 0` ⇒ free slot.
pub const Slot = extern struct {
    pid: u64, // PCACHE_OFF_PID       (0 ⇒ free)
    cwd_len: u64, // PCACHE_OFF_CWD_LEN
    cwd: [256]u8, // PCACHE_OFF_CWD       (NUL-terminated within)
    git: [256]u8, // PCACHE_OFF_GIT       (mirrors ROW_OFF_GIT)
    uuid_len: u64, // PCACHE_OFF_UUID_LEN
    uuid: [64]u8, // PCACHE_OFF_UUID
    jpath_len: u64, // PCACHE_OFF_JPATH_LEN
    jpath: [1024]u8, // PCACHE_OFF_JPATH
};

/// The cache: a fixed array of ENTRIES slots (pane_cache.inc:3-5).
pub const Cache = struct {
    slots: [ENTRIES]Slot,

    /// pcache_reset — wipe all slots to zero (pane_cache.inc:14-24).
    pub fn reset(self: *Cache) void {
        @memset(std.mem.asBytes(self), 0);
    }

    /// pcacheLookup — the slot owning `pid`, or null (pane_cache.inc:26-52).
    /// pid 0 always misses (`test rdi,rdi / jz .miss`, :30-31).
    pub fn lookup(self: *Cache, pid: u64) ?*Slot {
        if (pid == 0) return null;
        for (&self.slots) |*s| {
            if (s.pid == pid) return s;
        }
        return null;
    }

    /// pcacheAlloc — return the slot for `pid` (pane_cache.inc:54-93):
    ///   - if `pid` already cached, the existing slot (idempotent),
    ///   - else the first free slot (pid==0), zeroed with pid set,
    ///   - else (table full) evict slot index 0, zero it, set pid.
    pub fn alloc(self: *Cache, pid: u64) *Slot {
        if (self.lookup(pid)) |s| return s; // existing (:64-67)

        var target: *Slot = &self.slots[0]; // default = evict slot 0 (:80-81)
        for (&self.slots) |*s| { // scan for free (:69-79)
            if (s.pid == 0) {
                target = s;
                break;
            }
        }
        @memset(std.mem.asBytes(target), 0); // zero the slot (:82-86)
        target.pid = pid; // set owner (:87)
        return target;
    }

    /// pcacheEvictMissing — clear any cached slot whose pid is NOT in
    /// `alive_pids` (pane_cache.inc:95-138). `alive_pids` mirrors the FASM i32
    /// alive set. Free slots (pid==0) are skipped.
    pub fn evictMissing(self: *Cache, alive_pids: []const i32) void {
        for (&self.slots) |*s| {
            if (s.pid == 0) continue; // already free (:113-114)
            var found = false;
            for (alive_pids) |p| {
                if (@as(u64, @intCast(@as(i64, p))) == s.pid) {
                    found = true;
                    break;
                }
            }
            if (!found) s.pid = 0; // not alive -> wipe owner (:125-126)
        }
    }
};

// ── tests ────────────────────────────────────────────────────────────────────

test "pane_cache.lookup" {
    // Port of tests/test_pane_cache.asm.
    const expectEqual = std.testing.expectEqual;

    // The cache is large; heap-allocate it for the test (the live flow keeps it
    // in the arena).
    const cache = try std.testing.allocator.create(Cache);
    defer std.testing.allocator.destroy(cache);
    cache.reset();

    // 1. lookup miss before any alloc.
    try expectEqual(@as(?*Slot, null), cache.lookup(1234));

    // 2. alloc returns a slot, and lookup hits it.
    const s1 = cache.alloc(1234);
    try expectEqual(@as(u64, 1234), s1.pid);
    try expectEqual(s1, cache.lookup(1234).?);

    // 3. allocating the same pid returns the same slot (idempotent).
    try expectEqual(s1, cache.alloc(1234));

    // 4. allocating a different pid returns a different slot.
    const s2 = cache.alloc(5678);
    try std.testing.expect(s2 != s1);
    try expectEqual(@as(u64, 5678), s2.pid);

    // 5. evict_missing(alive=[5678]) drops the 1234 slot.
    {
        const alive = [_]i32{5678};
        cache.evictMissing(&alive);
        try expectEqual(@as(?*Slot, null), cache.lookup(1234));
        try expectEqual(s2, cache.lookup(5678).?);
    }

    // 6. payload survives across lookups.
    cache.reset();
    {
        const a = cache.alloc(9999);
        a.cwd_len = 5;
        @memcpy(a.cwd[0..5], "abcde");

        const b = cache.lookup(9999).?;
        try expectEqual(@as(u64, 5), b.cwd_len);
        try expectEqual(@as(u8, 'a'), b.cwd[0]);
        try expectEqual(@as(u8, 'e'), b.cwd[4]);
    }

    // pid 0 always misses (the FASM `jz .miss` guard).
    try expectEqual(@as(?*Slot, null), cache.lookup(0));

    // full table: alloc beyond ENTRIES evicts slot 0.
    {
        cache.reset();
        var i: u64 = 0;
        while (i < ENTRIES) : (i += 1) _ = cache.alloc(1000 + i);
        // table is full; pid 1000 lives in slot 0.
        try expectEqual(@as(u64, 1000), cache.slots[0].pid);
        const evicted = cache.alloc(7777); // forces eviction of slot 0
        try expectEqual(&cache.slots[0], evicted);
        try expectEqual(@as(u64, 7777), evicted.pid);
        try expectEqual(@as(?*Slot, null), cache.lookup(1000));
    }
}

comptime {
    // Byte-layout parity with cache_layout.inc / layout.zig.
    std.debug.assert(@sizeOf(Slot) == layout.PCACHE_BYTES);
    std.debug.assert(@offsetOf(Slot, "pid") == layout.PCACHE_OFF_PID);
    std.debug.assert(@offsetOf(Slot, "cwd_len") == layout.PCACHE_OFF_CWD_LEN);
    std.debug.assert(@offsetOf(Slot, "cwd") == layout.PCACHE_OFF_CWD);
    std.debug.assert(@offsetOf(Slot, "git") == layout.PCACHE_OFF_GIT);
    std.debug.assert(@offsetOf(Slot, "uuid_len") == layout.PCACHE_OFF_UUID_LEN);
    std.debug.assert(@offsetOf(Slot, "uuid") == layout.PCACHE_OFF_UUID);
    std.debug.assert(@offsetOf(Slot, "jpath_len") == layout.PCACHE_OFF_JPATH_LEN);
    std.debug.assert(@offsetOf(Slot, "jpath") == layout.PCACHE_OFF_JPATH);
    std.debug.assert(ENTRIES == 64);
}
