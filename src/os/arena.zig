//! arena.zig — the working-buffer arena (PLAN.md §2.2 LAYER 1, see §2.1).
//!
//! Port target: the FASM oracle `src/os/arena.inc`. This module owns every
//! large fixed-size working buffer (the ~450 KB of row records, the per-pid
//! stable-fields cache, the tmux/JSONL capture buffers, the header scratch and
//! the status-hold debounce table). It is the single ownership root, mirroring
//! the FASM invariant that `refresh_panes` is the one state-mutation point
//! (HANDOFF.md:179-191).
//!
//! ── .bss vs. mmap: DECIDED, with measured evidence (PLAN.md §2.1) ──
//!
//! The FASM arena exists for a FASM-specific reason only: `format ELF64
//! executable 3` materializes `rb N` BSS reservations into the FILE as zeroes,
//! so static buffers inflated `fast_recon` to ~120 KB (HANDOFF.md:119-122).
//! Zig/ELF does NOT have this problem — uninitialized statics land in `.bss`
//! and cost ZERO file bytes (confirmed: the 1792 B baseline has a `.bss`
//! section yet stays 1792 B). Per the §2.1 worker decision rule we therefore
//! implement the arena as a plain `.bss` global struct of fixed-size arrays
//! accessed by reference, and we do NOT add the mmap(MAP_ANONYMOUS)
//! indirection: it would change neither the binary size (it lands in `.bss`
//! either way) nor the ownership-root property, so it is pure accidental
//! complexity here. (Were a later phase to MEASURE that `.bss` changed binary
//! size — it will not — the rule says to revisit; that anchor lives in the
//! ungated `arena.__local__` test below.)
//!
//! NO malloc / brk / general allocator: every size is fixed at comptime from
//! the LAYER-0 `layout.zig` contract (`MAX_PANES = 64`).
//!
//! Layer-1: depends only on LAYER-0 `layout.zig` (and std for testing).

const std = @import("std");
const layout = @import("../layout.zig");

// Dependency anchor: pin the LAYER-0 layout contract this module builds on.
comptime {
    std.debug.assert(layout.MAX_PANES > 0);
}

/// The working-buffer arena. One `.bss` global (`g`, below) holds the single
/// live instance; later tracks reach the regions through the typed accessors
/// rather than touching the fields directly, so the byte geometry stays put.
///
/// Each region is a flat byte array sized by a `layout.zig` constant. The
/// records inside (ROW_BYTES rows, PCACHE_BYTES cache slots, …) are addressed
/// through the LAYER-0 offsets exactly as the FASM refresh/render code does, so
/// the arena need not (and must not) re-encode that geometry as Zig fields.
pub const Arena = struct {
    /// MAX_PANES enriched per-row records (row_data slots), ROW_BYTES each.
    /// Populated by refresh, read by render through the ROW_* offsets.
    rows: [layout.MAX_PANES * layout.ROW_BYTES]u8 = undefined,

    /// MAX_PANES per-pid stable-fields cache slots, PCACHE_BYTES each. Indexed
    /// by linear probe on PCACHE_OFF_PID (0 = free slot).
    pane_cache: [layout.MAX_PANES * layout.PCACHE_BYTES]u8 = undefined,

    /// HOLD_ENTRIES status-hold debounce slots (pid + last-Working epoch),
    /// HOLD_REC_BYTES each; linear-probe table, pid 0 = empty.
    status_hold: [layout.HOLD_ENTRIES * HOLD_REC_BYTES]u8 = undefined,

    /// One header line of scratch, HDR_BUF_CAP bytes, built by draw header.
    header: [layout.HDR_BUF_CAP]u8 = undefined,

    /// tmux `list-panes` capture buffer; PANE PTR/LEN pairs point into here.
    out_buf: [layout.OUT_BUF_BYTES]u8 = undefined,

    /// tmux `capture-pane` buffer for status classification.
    cps_out: [layout.CPS_OUT_BYTES]u8 = undefined,

    /// read_file_tail window: the trailing JSONL_TAIL_BYTES of a session JSONL.
    jsonl_tail: [layout.JSONL_TAIL_BYTES]u8 = undefined,

    // ── Typed region accessors ────────────────────────────────────────────
    // Slice views the later tracks (refresh / render / status_hold / header)
    // use; the offset math into each region stays in those callers, per the
    // LAYER-0 contract.

    /// Whole row region (`MAX_PANES * ROW_BYTES`).
    pub inline fn rowRegion(self: *Arena) []u8 {
        return self.rows[0..];
    }

    /// The i-th ROW_BYTES record (i < MAX_PANES).
    pub inline fn row(self: *Arena, i: usize) []u8 {
        const start = i * layout.ROW_BYTES;
        return self.rows[start..][0..layout.ROW_BYTES];
    }

    /// The i-th PCACHE_BYTES cache slot (i < MAX_PANES).
    pub inline fn cacheSlot(self: *Arena, i: usize) []u8 {
        const start = i * layout.PCACHE_BYTES;
        return self.pane_cache[start..][0..layout.PCACHE_BYTES];
    }

    /// The i-th status-hold record (i < HOLD_ENTRIES).
    pub inline fn holdSlot(self: *Arena, i: usize) []u8 {
        const start = i * HOLD_REC_BYTES;
        return self.status_hold[start..][0..HOLD_REC_BYTES];
    }

    /// Header scratch line.
    pub inline fn headerBuf(self: *Arena) []u8 {
        return self.header[0..];
    }

    /// tmux list-panes capture buffer.
    pub inline fn outBuf(self: *Arena) []u8 {
        return self.out_buf[0..];
    }

    /// tmux capture-pane (status) buffer.
    pub inline fn cpsBuf(self: *Arena) []u8 {
        return self.cps_out[0..];
    }

    /// JSONL read_file_tail window.
    pub inline fn jsonlTail(self: *Arena) []u8 {
        return self.jsonl_tail[0..];
    }
};

/// Status-hold record: u64 pid + u64 last-raw-Working epoch (status_hold.inc).
/// Not in layout.zig because it is an arena-internal table, not part of the
/// cross-module byte contract; defined here so the table size is fixed at
/// comptime alongside the region it sizes.
pub const HOLD_REC_BYTES: usize = 16;
pub const HOLD_OFF_PID: usize = 0;
pub const HOLD_OFF_EPOCH: usize = 8;

/// The single live arena instance. Uninitialized ⇒ it lands in `.bss` at zero
/// file cost (the entire point of the §2.1 decision). All access goes through
/// this one root.
pub var g: Arena = .{};

// Ungated placeholder (not in build.zig's attested_tests): anchors the
// .bss-vs-mmap decision by asserting the row region is exactly the fixed
// MAX_PANES * ROW_BYTES it must be — the structural fact that makes a plain
// `.bss` global sufficient (no allocator, all sizes fixed).
test "arena.__local__" {
    try std.testing.expectEqual(
        layout.MAX_PANES * layout.ROW_BYTES,
        g.rowRegion().len,
    );
    // Per-record accessors land on the contract offsets.
    try std.testing.expectEqual(@as(usize, layout.ROW_BYTES), g.row(0).len);
    try std.testing.expectEqual(@as(usize, layout.PCACHE_BYTES), g.cacheSlot(0).len);
    try std.testing.expectEqual(@as(usize, HOLD_REC_BYTES), g.holdSlot(0).len);
}
