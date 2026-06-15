//! header.zig — column header row builder (PLAN.md §2.2 LAYER 1).
//!
//! Port target: the FASM oracle `src/app/header.inc` (pad_label_to,
//! build_header, COL_* widths). Composes the static header line once at startup
//! using the LAYER-0 `core/str.zig` byte primitives and the LAYER-0
//! `layout.zig` column geometry contract.
//!
//! Layer-1: depends only on LAYER-0 `core/str.zig` + `layout.zig` (and std).

const std = @import("std");
const str = @import("../core/str.zig");
const layout = @import("../layout.zig");

// Dependency anchor: pin the LAYER-0 layout contract this module builds on.
comptime {
    std.debug.assert(layout.MAX_PANES > 0);
}

/// The seven header columns, in render order. Zig-idiomatic deepening of the
/// FASM `_col_table` (_data.inc:31-38): labels from _data.inc:16-29, widths
/// from the layout COL_*_W contract (header.inc:7-22).
const Column = struct {
    label: []const u8,
    width: usize,
};

const col_table = [_]Column{
    .{ .label = "#", .width = layout.COL_NUM_W },
    .{ .label = "Session", .width = layout.COL_SESSION_W },
    .{ .label = "Project", .width = layout.COL_PROJECT_W },
    .{ .label = "Status", .width = layout.COL_STATUS_W },
    .{ .label = "Model", .width = layout.COL_MODEL_W },
    .{ .label = "Context", .width = layout.COL_CONTEXT_W },
    .{ .label = "Last", .width = layout.COL_LAST_W },
};

/// padLabelTo — copy `label` into `dst` then fill the remainder of the field
/// with 0x20 spaces up to `width`; returns `width` (header.inc:30-52). Caller
/// guarantees `label.len <= width` and `dst.len >= width`.
pub fn padLabelTo(dst: []u8, label: []const u8, width: usize) usize {
    std.debug.assert(label.len <= width);
    std.debug.assert(dst.len >= width);
    _ = str.memcpy(dst[0..label.len], label);
    _ = str.memset(dst[label.len..width], ' ');
    return width;
}

/// buildHeader — render every column into `dst` by walking `col_table`, each
/// label left-justified and right-padded to its field width so labels land at
/// COL_*_OFF (header.inc:56-90). Returns COL_TOTAL_W on success, or 0 if
/// `cap < COL_TOTAL_W` (buffer left untouched).
pub fn buildHeader(dst: []u8, cap: usize) usize {
    if (cap < layout.COL_TOTAL_W) return 0;
    var cursor: usize = 0;
    for (col_table) |col| {
        cursor += padLabelTo(dst[cursor..], col.label, col.width);
    }
    std.debug.assert(cursor == layout.COL_TOTAL_W);
    return layout.COL_TOTAL_W;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "header.build" {
    // Port of tests/test_build_header.asm.
    const expectEqual = std.testing.expectEqual;
    const SENTINEL: u8 = 0xCC;

    // --- short-cap path: cap=10 (< COL_TOTAL_W=97) returns 0, buf untouched ---
    var buf = [_]u8{SENTINEL} ** 256;
    try expectEqual(@as(usize, 0), buildHeader(&buf, 10));
    try expectEqual(SENTINEL, buf[0]); // sentinel preserved

    // --- happy path: cap=256 returns COL_TOTAL_W ---
    buf = [_]u8{SENTINEL} ** 256;
    try expectEqual(layout.COL_TOTAL_W, buildHeader(&buf, 256));

    // first byte of each column at its COL_*_OFF
    try expectEqual(@as(u8, '#'), buf[layout.COL_NUM_OFF]);
    try expectEqual(@as(u8, 'S'), buf[layout.COL_SESSION_OFF]);
    try expectEqual(@as(u8, 'P'), buf[layout.COL_PROJECT_OFF]);
    try expectEqual(@as(u8, 'S'), buf[layout.COL_STATUS_OFF]);
    try expectEqual(@as(u8, 'M'), buf[layout.COL_MODEL_OFF]);
    try expectEqual(@as(u8, 'C'), buf[layout.COL_CONTEXT_OFF]);
    try expectEqual(@as(u8, 'L'), buf[layout.COL_LAST_OFF]);

    // byte just before each non-first label is a space
    try expectEqual(@as(u8, ' '), buf[layout.COL_SESSION_OFF - 1]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_PROJECT_OFF - 1]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_STATUS_OFF - 1]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_MODEL_OFF - 1]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_CONTEXT_OFF - 1]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_LAST_OFF - 1]);

    // trailing sentinel preserved at COL_TOTAL_W
    try expectEqual(SENTINEL, buf[layout.COL_TOTAL_W]);

    // every byte in [0, COL_TOTAL_W) is printable (0x20..0x7E)
    for (buf[0..layout.COL_TOTAL_W]) |b| {
        try std.testing.expect(b >= 0x20 and b <= 0x7E);
    }
}

test "header.align" {
    // Port of tests/test_header_align.asm. Assert directly on the buffer
    // (ignore the FASM arena plumbing).
    const expectEqual = std.testing.expectEqual;

    var buf = [_]u8{0} ** layout.HDR_BUF_CAP;
    const len = buildHeader(&buf, layout.HDR_BUF_CAP);

    // total width matches the sum of column widths
    try expectEqual(layout.COL_TOTAL_W, len);

    // each label's first char sits at its COL_*_OFF; the byte before each
    // non-first label is a space (data-under-label alignment invariant).
    try expectEqual(@as(u8, '#'), buf[layout.COL_NUM_OFF]);

    try expectEqual(@as(u8, 'S'), buf[layout.COL_SESSION_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_SESSION_OFF - 1]);

    try expectEqual(@as(u8, 'P'), buf[layout.COL_PROJECT_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_PROJECT_OFF - 1]);

    try expectEqual(@as(u8, 'S'), buf[layout.COL_STATUS_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_STATUS_OFF - 1]);

    try expectEqual(@as(u8, 'M'), buf[layout.COL_MODEL_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_MODEL_OFF - 1]);

    try expectEqual(@as(u8, 'C'), buf[layout.COL_CONTEXT_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_CONTEXT_OFF - 1]);

    try expectEqual(@as(u8, 'L'), buf[layout.COL_LAST_OFF]);
    try expectEqual(@as(u8, ' '), buf[layout.COL_LAST_OFF - 1]);
}
