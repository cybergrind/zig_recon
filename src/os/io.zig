//! io.zig — file-slurp helpers over raw syscalls (PLAN.md §2.2 LAYER 1).
//!
//! Port target: the FASM oracle `src/os/io.inc` (read_file_all / read_file_tail
//! / path_mtime / release_file). Built on the LAYER-0 `os/sys.zig` raw-syscall
//! wrappers; reads JSONL transcripts into the arena and stats their mtime.
//!
//! Layer-1: depends only on LAYER-0 `os/sys.zig` (and std for testing).
//!
//! Calling-convention note (mirrors sys.zig): the LAYER-0 wrappers return a raw
//! `isize` (negative = `-errno`, no Zig error sets) and `fstat`/`stat` take a
//! `*anyopaque` statbuf whose fields the caller reads via byte offsets. The
//! kernel `struct stat` here only needs `st_size` (offset 48) and
//! `st_mtime.tv_sec` (offset 88).
//!
//! The FASM oracle reports results across registers (rax/rdx/rcx/r8). In Zig we
//! fold that into small result structs and make the empty-file sentinel
//! explicit: an empty file maps to no pages, so the oracle returns ptr = 1 (a
//! non-null sentinel) with len = 0. We preserve that exact sentinel so callers
//! (and `releaseFile`) behave identically to the FASM build.

const std = @import("std");
const sys = @import("sys.zig");

/// Page granularity mmap offsets must respect (PAGE_SIZE_LOG = 12, io.inc:118).
const PAGE_SIZE: usize = 4096;

/// Byte offset of `st_size` inside the kernel `struct stat` (io.inc:4).
const STAT_SIZE_OFFSET: usize = 48;
/// Byte offset of `st_mtime.tv_sec` inside the kernel `struct stat`
/// (io.inc:245).
const STAT_MTIME_SEC_OFFSET: usize = 88;
/// Size of the on-stack kernel `struct stat` scratch buffer (io.inc:5).
const STAT_BUF_BYTES: usize = 144;

/// Non-null sentinel pointer the oracle returns for an empty (size-0) file:
/// mmap cannot create a zero-length mapping, so the address `1` stands in for
/// "valid but empty" (io.inc:16,77). `releaseFile` treats ptr <= 1 as a no-op.
pub const EMPTY_SENTINEL: [*]const u8 = @ptrFromInt(1);

/// A whole-file mapping. `ptr` is page-aligned and read-only; for an empty file
/// `ptr == EMPTY_SENTINEL` and `len == 0`. Pass both fields back to
/// `releaseFile` when done.
///
/// Error convention (mirrors LAYER-0 sys.zig, which has no Zig error sets):
/// `err == 0` means success; a negative `err` is the `-errno` from the failing
/// syscall, in which case `ptr`/`len` are meaningless. Callers test `err`
/// rather than unwrapping an error union.
pub const File = struct {
    ptr: [*]const u8 = EMPTY_SENTINEL,
    len: usize = 0,
    err: isize = 0,

    /// True when the call failed; `err` then holds the negative `-errno`.
    pub fn failed(self: File) bool {
        return self.err < 0;
    }

    /// View the mapping as a byte slice. Safe for the empty-file sentinel too
    /// (yields a zero-length slice over the sentinel address).
    pub fn bytes(self: File) []const u8 {
        return self.ptr[0..self.len];
    }
};

/// A tail mapping: like `File`, plus the file offset of byte 0 of the mapping
/// (`offset == 0` ⇒ whole-file map). `len` covers from `offset` to EOF. Same
/// `err`-based error convention as `File`.
pub const FileTail = struct {
    ptr: [*]const u8 = EMPTY_SENTINEL,
    len: usize = 0,
    offset: u64 = 0,
    err: isize = 0,

    pub fn failed(self: FileTail) bool {
        return self.err < 0;
    }

    pub fn bytes(self: FileTail) []const u8 {
        return self.ptr[0..self.len];
    }
};

/// `mmap` reports failure as a `-errno` value in the top error band. A valid
/// x86_64 userspace address is far below 2^63, so a negative `isize` from the
/// raw wrapper is unambiguously an error.
inline fn mmapFailed(rc: isize) bool {
    return rc < 0 and rc > -4096;
}

/// read_file_all(path) — open(O_RDONLY) / fstat / mmap(PROT_READ, MAP_PRIVATE,
/// off 0) / close (io.inc:17-105).
///
/// Returns a whole-file read-only mapping. A size-0 file yields the
/// `EMPTY_SENTINEL` ptr with `len == 0` (io.inc:72-83). On error the returned
/// `File.err` is the negative `-errno` from the failing syscall (`File.failed()`
/// is true).
pub fn readFileAll(path: [*:0]const u8) File {
    const fd_raw = sys.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd_raw < 0) return .{ .err = fd_raw };
    const fd: sys.fd_t = @intCast(fd_raw);

    var statbuf: [STAT_BUF_BYTES]u8 align(8) = undefined;
    const st = sys.fstat(fd, &statbuf);
    if (st < 0) {
        _ = sys.close(fd);
        return .{ .err = st };
    }
    const size: u64 = std.mem.readInt(u64, statbuf[STAT_SIZE_OFFSET..][0..8], .little);

    if (size == 0) {
        _ = sys.close(fd);
        return .{ .ptr = EMPTY_SENTINEL, .len = 0 };
    }

    const m = sys.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (mmapFailed(m)) {
        _ = sys.close(fd);
        return .{ .err = m };
    }
    _ = sys.close(fd);

    return .{ .ptr = @ptrFromInt(@as(usize, @bitCast(m))), .len = @intCast(size) };
}

/// read_file_tail(path, cap) — map only the last `cap` bytes (io.inc:107-231).
///
/// For `size <= cap` the whole file is mapped (offset 0), exactly like
/// `readFileAll`. Otherwise the start offset is `floor(size - cap)` rounded
/// down to a `PAGE_SIZE` boundary so mmap accepts it; the mapping then runs
/// from that offset to EOF. A size-0 file yields the `EMPTY_SENTINEL` ptr with
/// `len == 0` and `offset == 0` (io.inc:191-203). On error `FileTail.err` holds
/// the negative `-errno` (`FileTail.failed()` is true).
pub fn readFileTail(path: [*:0]const u8, cap: usize) FileTail {
    const fd_raw = sys.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd_raw < 0) return .{ .err = fd_raw };
    const fd: sys.fd_t = @intCast(fd_raw);

    var statbuf: [STAT_BUF_BYTES]u8 align(8) = undefined;
    const st = sys.fstat(fd, &statbuf);
    if (st < 0) {
        _ = sys.close(fd);
        return .{ .err = st };
    }
    const size: u64 = std.mem.readInt(u64, statbuf[STAT_SIZE_OFFSET..][0..8], .little);

    if (size == 0) {
        _ = sys.close(fd);
        return .{ .ptr = EMPTY_SENTINEL, .len = 0, .offset = 0 };
    }

    // offset = 0 for small files, else page-aligned floor(size - cap).
    var offset: u64 = 0;
    if (size > cap) {
        offset = (size - cap) & ~@as(u64, PAGE_SIZE - 1);
    }
    const len: usize = @intCast(size - offset);

    const m = sys.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, @intCast(offset));
    if (mmapFailed(m)) {
        _ = sys.close(fd);
        return .{ .err = m };
    }
    _ = sys.close(fd);

    return .{ .ptr = @ptrFromInt(@as(usize, @bitCast(m))), .len = len, .offset = offset };
}

/// path_mtime(path) — stat(path) and return `st_mtime.tv_sec` (io.inc:233-253).
///
/// Returns the modification time in seconds on success, or the negative
/// `-errno` from a failed stat (e.g. a missing path).
pub fn pathMtime(path: [*:0]const u8) isize {
    var statbuf: [STAT_BUF_BYTES]u8 align(8) = undefined;
    const st = sys.stat(path, &statbuf);
    if (st < 0) return st;
    const secs: i64 = std.mem.readInt(i64, statbuf[STAT_MTIME_SEC_OFFSET..][0..8], .little);
    return @intCast(secs);
}

/// release_file(ptr, len) — munmap the mapping (io.inc:255-265).
///
/// A no-op when `len == 0` or `ptr <= 1` (the empty-file sentinel), so it is
/// always safe to call on a `File`/`FileTail` regardless of how it was
/// produced.
pub fn releaseFile(ptr: [*]const u8, len: usize) void {
    if (len == 0) return;
    if (@intFromPtr(ptr) <= 1) return;
    _ = sys.munmap(ptr, len);
}

// ── Tests ───────────────────────────────────────────────────────────────────
//
// Ports of the FASM oracle cases (tests/test_read_file*.asm,
// tests/test_path_mtime.asm). They use real /tmp files exactly as the FASM
// tests do.

const linux = std.os.linux;

/// Create/truncate a /tmp file and write `data`, mirroring the FASM fixture
/// setup (open O_WRONLY|O_CREAT|O_TRUNC 0644 / write / close).
fn writeFixture(path: [*:0]const u8, data: []const u8) !void {
    const fd_raw = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd_raw >= 0);
    const fd: sys.fd_t = @intCast(fd_raw);
    if (data.len > 0) {
        const w = sys.write(fd, data.ptr, data.len);
        try std.testing.expectEqual(@as(isize, @intCast(data.len)), w);
    }
    try std.testing.expectEqual(@as(isize, 0), sys.close(fd));
}

fn unlinkPath(path: [*:0]const u8) void {
    _ = linux.syscall1(.unlink, @intFromPtr(path));
}

test "io.read_file" {
    // Port of tests/test_read_file.asm: write 13-byte "hello, world!", read it
    // back via readFileAll, verify length and bytes, unlink.
    const path: [*:0]const u8 = "/tmp/fast_recon_rfa_test";
    const payload = "hello, world!";
    try std.testing.expectEqual(@as(usize, 13), payload.len);

    try writeFixture(path, payload);
    defer unlinkPath(path);

    const f = readFileAll(path);
    defer releaseFile(f.ptr, f.len);
    try std.testing.expect(!f.failed());
    try std.testing.expect(@intFromPtr(f.ptr) != 0);
    try std.testing.expectEqual(@as(usize, 13), f.len);
    try std.testing.expectEqualStrings(payload, f.bytes());

    // Empty-file case → non-null sentinel ptr (1), len 0.
    const epath: [*:0]const u8 = "/tmp/fast_recon_rfa_empty_test";
    try writeFixture(epath, "");
    defer unlinkPath(epath);

    const e = readFileAll(epath);
    defer releaseFile(e.ptr, e.len);
    try std.testing.expect(!e.failed());
    try std.testing.expectEqual(@as(usize, 0), e.len);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(e.ptr));
}

test "io.read_file_tail" {
    // Port of tests/test_read_file_tail.asm.
    const BIG_BYTES: usize = 10000;
    const TAIL_CAP: usize = 4096;
    const path: [*:0]const u8 = "/tmp/test_read_file_tail.bin";

    // content[i] = 'A' + (i % 26)
    var content: [BIG_BYTES]u8 = undefined;
    for (0..BIG_BYTES) |i| content[i] = 'A' + @as(u8, @intCast(i % 26));

    try writeFixture(path, content[0..BIG_BYTES]);
    defer unlinkPath(path);

    // 1. Large file: tail mapping with page-aligned offset.
    {
        const t = readFileTail(path, TAIL_CAP);
        defer releaseFile(t.ptr, t.len);
        try std.testing.expect(!t.failed());

        // offset = floor((10000-4096)/4096)*4096 = 4096
        const expected_offset = ((BIG_BYTES - TAIL_CAP) / PAGE_SIZE) * PAGE_SIZE;
        try std.testing.expectEqual(@as(u64, 4096), expected_offset);
        try std.testing.expectEqual(@as(u64, expected_offset), t.offset);
        try std.testing.expectEqual(BIG_BYTES - 4096, t.len);

        // Mapped tail bytes must match the source at `offset`.
        try std.testing.expectEqualSlices(u8, content[t.offset..BIG_BYTES], t.bytes());
        // Spot-check first/last bytes against the FASM oracle expectations.
        try std.testing.expectEqual(@as(u8, 'O'), t.bytes()[0]); // 'A' + (4096 % 26)
        try std.testing.expectEqual(@as(u8, 'P'), t.bytes()[t.len - 1]); // 'A' + (9999 % 26)
    }

    // 2. Small file (< cap): whole-file map, offset 0.
    {
        try writeFixture(path, content[0..100]);
        const t = readFileTail(path, TAIL_CAP);
        defer releaseFile(t.ptr, t.len);
        try std.testing.expect(!t.failed());
        try std.testing.expectEqual(@as(u64, 0), t.offset);
        try std.testing.expectEqual(@as(usize, 100), t.len);
        try std.testing.expectEqual(@as(u8, 'A'), t.bytes()[0]);
        try std.testing.expectEqualSlices(u8, content[0..100], t.bytes());
    }
}

test "io.path_mtime" {
    // Port of tests/test_path_mtime.asm.
    const path: [*:0]const u8 = "/tmp/test_path_mtime.bin";
    try writeFixture(path, "");
    defer unlinkPath(path);

    const mtime = pathMtime(path);
    try std.testing.expect(mtime > 1700000000); // Nov 2023
    try std.testing.expect(mtime < 4000000000); // year 2096

    // Bogus path → negative (-errno).
    const bogus: [*:0]const u8 = "/tmp/this/path/does/not/exist/zz_zz";
    try std.testing.expect(pathMtime(bogus) < 0);
}
