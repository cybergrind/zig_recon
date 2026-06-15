//! git_info.zig — repo / branch / relative-dir resolution via `git`
//! (PLAN.md §3.4 Project column, §3.8).
//!
//! Port target: the FASM oracle `src/app/git_info.inc`. Two shell-outs per call:
//!   `/usr/bin/git -C <cwd> rev-parse --show-toplevel`   → repo toplevel path
//!   `/usr/bin/git -C <cwd> rev-parse --abbrev-ref HEAD`  → current branch
//! From the toplevel we derive the repo name (basename) and the relative dir
//! (cwd minus the toplevel prefix). A nonzero `git` exit (not a repo) or a spawn
//! failure yields an empty `GitInfo`.
//!
//! The oracle packs results into a 256-byte struct (git_info.inc:3-20). Here we
//! use fixed-capacity buffers with explicit lengths and expose typed slice
//! accessors; the capacities match the oracle (repo 64, dir 128, branch 40).
//!
//! Layer-3: depends on core/str.zig (memcpy / strlen / basename / memcmp),
//! os/proc.zig (execCapture).

const std = @import("std");
const str = @import("../core/str.zig");
const proc = @import("../os/proc.zig");

/// Capacity of the repo-name buffer (git_info.inc GIT_OFF_REPO_BUF span = 64).
pub const REPO_CAP: usize = 64;
/// Capacity of the relative-dir buffer (GIT_OFF_DIR_BUF span = 128).
pub const DIR_CAP: usize = 128;
/// Capacity of the branch buffer (GIT_OFF_BR_BUF span = 40).
pub const BRANCH_CAP: usize = 40;

/// `git` binary path and argument tokens (git_info.inc / _data.inc:5-10).
const PATH_GIT = "/usr/bin/git";
const ARG_C = "-C";
const ARG_REVPARSE = "rev-parse";
const ARG_TOPLEVEL = "--show-toplevel";
const ARG_ABBREV = "--abbrev-ref";
const ARG_HEAD = "HEAD";

/// Capture buffer size for a single `git` invocation (_data.inc:12).
const GI_BUF_BYTES: usize = 4096;

/// Resolved project info. Mirrors the oracle's 256-byte struct: each field is a
/// fixed-capacity buffer plus a length; the slice accessors return the live
/// span. A default-initialised `GitInfo` is the "not a repo / failed" result
/// (all lengths zero), matching the oracle's `.not_git` / `.err` exits.
pub const GitInfo = struct {
    repo_name_buf: [REPO_CAP]u8 = undefined,
    repo_name_len: usize = 0,
    relative_dir_buf: [DIR_CAP]u8 = undefined,
    relative_dir_len: usize = 0,
    branch_buf: [BRANCH_CAP]u8 = undefined,
    branch_len: usize = 0,

    pub fn repoName(self: *const GitInfo) []const u8 {
        return self.repo_name_buf[0..self.repo_name_len];
    }
    pub fn relativeDir(self: *const GitInfo) []const u8 {
        return self.relative_dir_buf[0..self.relative_dir_len];
    }
    pub fn branch(self: *const GitInfo) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }
};

/// trimLf (git_info.inc:25-42) — drop trailing CR / LF / space from `s`.
fn trimLf(s: []const u8) []const u8 {
    var n = s.len;
    while (n > 0) {
        switch (s[n - 1]) {
            '\n', '\r', ' ' => n -= 1,
            else => break,
        }
    }
    return s[0..n];
}

/// parseGitOutput (git_info.inc:96-160) — derive repo name and relative dir
/// from a `rev-parse --show-toplevel` capture, then record a branch capture.
/// Both captures are raw stdout (with trailing newline). `cwd` is the directory
/// queried. Pulled out as a pure function so the parse can be tested without a
/// live `git` (PLAN §4 track 3P).
///
/// `toplevel_raw` / `branch_raw` are trimmed of trailing CR/LF/space here. The
/// repo name is the toplevel basename (capped at REPO_CAP). The relative dir is
/// `cwd` with the `toplevel + '/'` prefix removed (empty when cwd == toplevel or
/// is not under it), capped at DIR_CAP. The branch is the trimmed branch capture
/// capped at BRANCH_CAP.
fn parseGitOutput(out: *GitInfo, cwd: []const u8, toplevel_raw: []const u8, branch_raw: []const u8) void {
    const toplevel = trimLf(toplevel_raw);

    // repo name = basename(toplevel), capped at REPO_CAP (git_info.inc:102-115).
    const base = str.basename(toplevel);
    const repo_n = @min(base.len, REPO_CAP);
    _ = str.memcpy(out.repo_name_buf[0..repo_n], base[0..repo_n]);
    out.repo_name_len = repo_n;

    // relative dir = cwd minus "<toplevel>/" prefix (git_info.inc:117-159).
    out.relative_dir_len = 0;
    if (cwd.len > toplevel.len and
        str.memcmp(cwd[0..toplevel.len], toplevel) == 0 and
        cwd[toplevel.len] == '/')
    {
        const rel = cwd[toplevel.len + 1 ..];
        const dir_n = @min(rel.len, DIR_CAP);
        _ = str.memcpy(out.relative_dir_buf[0..dir_n], rel[0..dir_n]);
        out.relative_dir_len = dir_n;
    }

    // branch = trimmed branch capture, capped at BRANCH_CAP (git_info.inc:180-193).
    const br = trimLf(branch_raw);
    const br_n = @min(br.len, BRANCH_CAP);
    _ = str.memcpy(out.branch_buf[0..br_n], br[0..br_n]);
    out.branch_len = br_n;
}

/// gitProjectInfo (git_info.inc:65-226) — resolve repo name, relative dir and
/// branch for `cwd` by shelling out to `git` twice. Returns an all-empty
/// `GitInfo` when `cwd` is not inside a repository (nonzero `git` exit) or when
/// a spawn fails (oracle `.not_git` / `.err`). `cwd` need not be NUL-terminated;
/// it is copied into a NUL-terminated argv buffer here.
pub fn gitProjectInfo(cwd: []const u8) GitInfo {
    var info: GitInfo = .{};

    // NUL-terminate cwd for argv.
    var cwd_buf: [DIR_CAP + REPO_CAP + 64]u8 = undefined;
    if (cwd.len + 1 > cwd_buf.len) return info; // pathological: treat as not-a-repo
    @memcpy(cwd_buf[0..cwd.len], cwd);
    cwd_buf[cwd.len] = 0;
    const cwd_z: [*:0]const u8 = @ptrCast(&cwd_buf);

    const path_git: [*:0]const u8 = PATH_GIT;
    const arg_c: [*:0]const u8 = ARG_C;
    const arg_revparse: [*:0]const u8 = ARG_REVPARSE;
    const arg_toplevel: [*:0]const u8 = ARG_TOPLEVEL;
    const arg_abbrev: [*:0]const u8 = ARG_ABBREV;
    const arg_head: [*:0]const u8 = ARG_HEAD;

    // --- git -C <cwd> rev-parse --show-toplevel ---
    var top_buf: [GI_BUF_BYTES]u8 = undefined;
    const top_argv = [_:null]?[*:0]const u8{ path_git, arg_c, cwd_z, arg_revparse, arg_toplevel };
    const top = proc.execCapture(path_git, &top_argv, &top_buf);
    const toplevel_raw: []const u8 = switch (top) {
        .err => return info, // spawn failed (git_info.inc:91 .err)
        .ok => |r| blk: {
            if (r.status != 0) return info; // nonzero exit → not a repo (.not_git)
            break :blk top_buf[0..r.bytes];
        },
    };

    // --- git -C <cwd> rev-parse --abbrev-ref HEAD ---
    var br_buf: [GI_BUF_BYTES]u8 = undefined;
    const br_argv = [_:null]?[*:0]const u8{ path_git, arg_c, cwd_z, arg_revparse, arg_abbrev, arg_head };
    const br = proc.execCapture(path_git, &br_argv, &br_buf);
    const branch_raw: []const u8 = switch (br) {
        .err => "", // .br_skip: leave branch empty
        .ok => |r| if (r.status != 0) "" else br_buf[0..r.bytes],
    };

    parseGitOutput(&info, cwd, toplevel_raw, branch_raw);
    return info;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "git_info.parse" {
    // FOCUSED parse test on captured toplevel/branch output (PLAN §4 track 3P).
    // Exercises parseGitOutput directly with synthetic `git` captures so it does
    // not depend on a live repo; the live two-shell-out path is exercised in the
    // real binary.
    const expectEqualStrings = std.testing.expectEqualStrings;

    // 1. cwd is a subdir of the toplevel; captures carry trailing newlines.
    {
        var gi: GitInfo = .{};
        parseGitOutput(&gi, "/home/u/proj/src/app", "/home/u/proj\n", "main\n");
        try expectEqualStrings("proj", gi.repoName());
        try expectEqualStrings("src/app", gi.relativeDir());
        try expectEqualStrings("main", gi.branch());
    }

    // 2. cwd == toplevel → empty relative dir.
    {
        var gi: GitInfo = .{};
        parseGitOutput(&gi, "/home/u/proj", "/home/u/proj\n", "feature/x\n");
        try expectEqualStrings("proj", gi.repoName());
        try expectEqualStrings("", gi.relativeDir());
        try expectEqualStrings("feature/x", gi.branch());
    }

    // 3. trailing CR/LF/space trimming on both captures.
    {
        var gi: GitInfo = .{};
        parseGitOutput(&gi, "/a/b/repo", "/a/b/repo\r\n", "  detached \r\n");
        try expectEqualStrings("repo", gi.repoName());
        try expectEqualStrings("", gi.relativeDir());
        try expectEqualStrings("  detached", gi.branch());
    }

    // 4. cwd not under toplevel (no shared prefix) → empty relative dir.
    {
        var gi: GitInfo = .{};
        parseGitOutput(&gi, "/elsewhere/dir", "/home/u/proj\n", "main\n");
        try expectEqualStrings("proj", gi.repoName());
        try expectEqualStrings("", gi.relativeDir());
    }

    // 5. toplevel that shares a prefix but is not a directory boundary
    //    ("/home/u/proj" vs cwd "/home/u/project") → no '/' after prefix → empty.
    {
        var gi: GitInfo = .{};
        parseGitOutput(&gi, "/home/u/project", "/home/u/proj\n", "main\n");
        try expectEqualStrings("", gi.relativeDir());
    }

    // 6. default GitInfo is the "not a repo" result: all empty.
    {
        const gi: GitInfo = .{};
        try expectEqualStrings("", gi.repoName());
        try expectEqualStrings("", gi.relativeDir());
        try expectEqualStrings("", gi.branch());
    }
}
