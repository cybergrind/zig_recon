const std = @import("std");

// The named tests recorded in the per-HEAD attestation TSV (PLAN.md §6). Each
// is the `test "<name>" {}` block a phase added; the build records one row per
// name once `zig build test` passes. Append to this as phases land.
const attested_tests = [_][]const u8{
    // Phase 0 baseline.
    "layout.contract",
    // Phase 1 — L0 foundation tracks (str / num / sort / sys).
    "str.memcmp",
    "str.memops",
    "str.strlen",
    "num.parse_u64",
    "num.format_u64",
    "sort.idx_desc",
    "sort.idx_desc_stable",
    // Phase 2 — L1 tracks (json / io / proc / term / header).
    "json.find_key",
    "json.skip",
    "io.read_file",
    "io.read_file_tail",
    "io.path_mtime",
    "proc.exec",
    "term.io",
    "header.build",
    "header.align",
    // Phase 3 — L2+L3 domain tracks.
    "panes.parse",
    "model.map",
    "timefmt.relative",
    "format_tokens.format",
    "reconcile.status_last",
    "pane_cache.lookup",
    "order.compute",
    "order.equal_key_stable",
    "procpaths.cwd",
    "procpaths.descend",
    "procpaths.start_epoch",
    "env.scan",
    "status_hold.hold",
    "status.classify",
    "jsonl_first_ts.first",
    "jsonl_locate.find",
    "jsonl_in_cwd.find_excl",
    "jsonl_in_cwd.by_pid_start",
    "jsonl_parse.parse",
    "jsonl_parse.activity",
    "sessions.extract_id",
    "sessions.pid_session",
    "git_info.parse",
    // Phase 4 — RENDER layer.
    "render.header",
    "render.row_columns",
    "render.selection_bg",
    "render.truncation",
    "render.padding",
    "render.footer",
    "render.empty_state",
    // Phase 4 — main() integration (guarded; skips without a live ~/.claude).
    "main.resolve_live",
};

// Size is the primary acceptance criterion (PLAN.md §2.1): every setting below
// is load-bearing for producing a libc-free static ELF under ~17 KB. Do not
// relax any of them without re-measuring `stat -c %s zig-out/bin/zig_recon`.
pub fn build(b: *std.Build) void {
    // Fixed target: x86_64-linux with raw syscalls, never freestanding
    // (PLAN.md §2.1 — freestanding would force a hand-written _start at the
    // same size). The target is pinned, not user-selectable, because the
    // whole program is x86_64-linux syscalls.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .none,
    });

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .single_threaded = true,
        .link_libc = false,
        // Drops .eh_frame / .eh_frame_hdr observed in the size baseline.
        .unwind_tables = .none,
        .omit_frame_pointer = true,
    });

    const exe = b.addExecutable(.{
        .name = "zig_recon",
        .root_module = root_module,
        .linkage = .static,
    });
    b.installArtifact(exe);

    // `zig build test` — runs every `test {}` block reachable from main.zig.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
    });
    const unit_tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(unit_tests);

    // Attestation: append one `<name>\tpass` row PER NAMED TEST to
    // .test-attestation/<HEAD>.tsv so the PLAN.md §6 gate is satisfiable — the
    // gate requires an entry for every test claimed green, not one aggregate
    // row. The Zig runner does not surface per-test names to an external step,
    // so we enumerate the named tests here; the list grows as each phase lands.
    // attest runs only after run_tests succeeds (build-graph dependency).
    const attest = b.addSystemCommand(&.{ "sh", "tools/attest.sh" });
    for (attested_tests) |name| attest.addArg(name);
    attest.step.dependOn(&run_tests.step);

    const test_step = b.step("test", "Run unit tests and record attestation");
    test_step.dependOn(&attest.step);

    // `zig build parity-smoke` — Phase 4 FINAL ACCEPTANCE GATE (Brief 4).
    // Real-backend Iron Law smoke: builds the ReleaseSmall binary, drives it
    // headlessly under a pty, checks header/screen/footer/exit-codes, diffs the
    // deterministic columns against the FASM oracle over the live default tmux
    // server, and enforces the size gate. The script owns all assertions; this
    // step only invokes it (build.zig is otherwise Brief 1's; this is the sole
    // addition). It depends on the install artifact so the binary is fresh.
    const parity = b.addSystemCommand(&.{ "sh", "tools/parity-smoke.sh" });
    parity.step.dependOn(b.getInstallStep());
    const parity_step = b.step("parity-smoke", "Phase 4 real-backend acceptance gate");
    parity_step.dependOn(&parity.step);
}
