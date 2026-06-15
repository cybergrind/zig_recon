#!/bin/sh
# parity-smoke.sh — Phase 4 FINAL ACCEPTANCE GATE (real-backend Iron Law).
#
# Exercises the LIVE system: real tmux, the real default tmux server's panes,
# the real ~/.claude, real /proc. NO mocks. The TUI requires a tty, so the
# binary is launched under a pty via `script -qec ... /dev/null`-style capture.
#
# What it asserts (see the per-assertion EXACT vs TOLERANCE notes in-line):
#   1. ReleaseSmall build exists.
#   2. Launches under a pty: emits the turquoise header line and either a
#      well-formed 7-column screen OR the `(no claude panes)` empty-state, plus
#      the footer; enters and leaves the alt-screen; hides+shows the cursor.
#   3. `q` exits 0 with termios-restore markers (ESC[?1049l + ESC[?25h).
#   4. A forced terminal-setup failure (stdin not a tty) exits 2.
#   5. Parity vs the FASM oracle build/fast_recon over the SAME live default
#      tmux server: header/footer EXACT; per-row #/Session/Project/Model EXACT;
#      Status by membership {Working,Input,Idle,New}; Last by skew tolerance.
#      Empty-state, when reachable, EXACT.
#   6. SIZE GATE: stat -c %s zig-out/bin/zig_recon <= 17425.
#
# Honesty note (brief §4): the binaries exec tmux with envp=NULL (verified:
# zig src/os/proc.zig + oracle src/os/proc.inc `xor edx,edx`), so BOTH always
# query the DEFAULT tmux server regardless of $TMUX. The empty-state therefore
# cannot be forced at runtime without killing the user's live claude sessions;
# it is asserted EXACT only when the default server genuinely has no claude
# panes at run time, and is otherwise covered by the `render.empty_state` unit
# test. This is reported, never silently skipped.
set -eu

ZR_DIR="/mnt/extra/1000/devel/github/fast_recon/zig_recon"
REPO_DIR="/mnt/extra/1000/devel/github/fast_recon"
BIN="$ZR_DIR/zig-out/bin/zig_recon"
ORACLE="$REPO_DIR/build/fast_recon"
SIZE_MAX=17425

fail() { printf '\nPARITY-SMOKE FAIL: %s\n' "$*" >&2; exit 1; }
ok()   { printf '  [ok]   %s\n' "$*"; }
note() { printf '  [note] %s\n' "$*"; }

cd "$ZR_DIR"

# ── Step 1: build ReleaseSmall + assert existence ────────────────────────────
echo "== Step 1: build ReleaseSmall =="
zig build || fail "zig build failed"
[ -f "$BIN" ] || fail "binary not found at $BIN"
ok "binary exists: $BIN"

# A pty launcher: `script` gives the child a real tty so enter_raw succeeds.
# Feeds the supplied keystrokes on the child's stdin, captures the typescript.
# usage: pty_run <keys> <outfile> <cmd...>
pty_run() {
    keys="$1"; outf="$2"; shift 2
    printf '%s' "$keys" | script -qec "$*" "$outf" >/dev/null 2>&1
    return $?
}

# ── Step 4 (run early — independent): forced terminal-setup failure → exit 2 ──
echo "== Step 4: forced terminal-setup failure → exit 2 =="
# stdin from /dev/null (not a tty) ⇒ termEnterRaw's TCGETS ioctl returns
# -ENOTTY ⇒ main() exit(2). EXACT.
set +e
"$BIN" < /dev/null > /dev/null 2>&1
rc_nontty=$?
set -e
[ "$rc_nontty" -eq 2 ] || fail "non-tty exit expected 2, got $rc_nontty"
ok "non-tty (enter_raw fails) exits 2 [EXACT]"

# ── Step 2 + 3: pty launch, header/screen/footer, q→exit0, termios restore ───
echo "== Steps 2+3: pty launch, screen shape, q→exit 0, alt-screen + cursor =="
ZOUT="$(mktemp)"
set +e
pty_run 'q' "$ZOUT" "$BIN"
rc_q=$?
set -e
[ "$rc_q" -eq 0 ] || fail "q quit expected exit 0, got $rc_q"
ok "q quits with exit 0 [EXACT]"

python3 - "$ZOUT" <<'PY' || fail "screen-shape / alt-screen / cursor assertions failed"
import sys
d = open(sys.argv[1], "rb").read()
nl = d.find(b"\n"); body = d[nl+1:]  # drop `script` banner line
def need(cond, msg):
    print(("  [ok]   " if cond else "  [FAIL] ") + msg)
    if not cond: sys.exit(1)

# Header line, in turquoise (ESC[38;5;51m), with all 7 column tokens.
need(b"\x1b[38;5;51m" in body, "header turquoise ESC[38;5;51m present [EXACT]")
for tok in (b"#", b"Session", b"Project", b"Status", b"Model", b"Context", b"Last"):
    need(tok in body, f"header token {tok!r} present [EXACT]")

# alt-screen on/off + cursor hide/show (termios-restore proxy).
need(b"\x1b[?1049h" in body, "alt-screen ENTER ESC[?1049h present [EXACT]")
need(b"\x1b[?1049l" in body, "alt-screen LEAVE ESC[?1049l present [EXACT]")
need(b"\x1b[?25l" in body, "cursor HIDE ESC[?25l present [EXACT]")
need(b"\x1b[?25h" in body, "cursor SHOW ESC[?25h present [EXACT]")

# Either a 7-column populated screen OR the empty-state; footer always present.
empty = b"(no claude panes)" in body
need(empty or (b"Working" in body or b"Idle" in body or b"Input" in body or b"New" in body),
     "well-formed populated screen OR empty-state [EXACT]")
need(b" j/k move  x kill  q quit" in body, "footer present [EXACT]")
print(f"  [note] live state: {'EMPTY (no claude panes)' if empty else 'POPULATED (live claude panes)'}")
PY
rm -f "$ZOUT"

# ── Step 5: parity vs FASM oracle over the SAME live default tmux server ──────
echo "== Step 5: parity vs FASM oracle =="
if [ ! -x "$ORACLE" ]; then
    note "oracle $ORACLE missing — attempting to build via repo Makefile"
    if command -v fasm >/dev/null 2>&1; then
        ( cd "$REPO_DIR" && make ) || fail "make of FASM oracle failed"
    else
        note "fasm UNAVAILABLE — cannot build oracle; falling back to standalone"
        note "shape validation only (header/footer/empty-state/exit-codes, done above)"
    fi
fi

if [ -x "$ORACLE" ]; then
    OOUT="$(mktemp)"; ZOUT="$(mktemp)"
    # Run BOTH back-to-back against the same live default server. (envp=NULL in
    # both ⇒ both hit the default tmux server; $TMUX is irrelevant.)
    set +e
    pty_run 'q' "$OOUT" "$ORACLE";              rc_o=$?
    pty_run 'q' "$ZOUT" "$BIN";                 rc_z=$?
    set -e
    [ "$rc_o" -eq 0 ] || fail "oracle q quit expected exit 0, got $rc_o"
    [ "$rc_z" -eq 0 ] || fail "zig q quit expected exit 0, got $rc_z"
    ok "oracle and zig both exit 0 under pty [EXACT]"

    python3 - "$OOUT" "$ZOUT" <<'PY' || fail "oracle/zig column parity failed"
import sys, re
ansi = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]")
def need(cond, msg):
    print(("  [ok]   " if cond else "  [FAIL] ") + msg)
    if not cond: sys.exit(1)

def rows(p):
    d = open(p, "rb").read()
    nl = d.find(b"\n"); d = d[nl+1:]            # drop `script` banner
    # Render emits absolute cursor moves ESC[<row>;1H before each line.
    parts = re.split(rb"\x1b\[(\d+);1H", d)
    out = {}
    for i in range(1, len(parts), 2):
        rn = int(parts[i])
        content = ansi.sub(b"", parts[i+1])
        # row 8 (footer) carries the trailing `script done` banner — keep only
        # up to the footer text's logical end (first newline).
        nl2 = content.find(b"\n")
        if nl2 != -1: content = content[:nl2]
        out[rn] = content
    return out

O = rows(sys.argv[1]); Z = rows(sys.argv[2])
need(set(O.keys()) == set(Z.keys()),
     f"row set matches (oracle {sorted(O)} vs zig {sorted(Z)}) [EXACT]")

# Column byte offsets in the stripped row (layout.zig COL_*_W):
#   # 0..4  Session 4..21  Project 21..46  Status 46..57
#   Model 57..70  Context 70..85  Last 85..97
C = {"num":(0,4),"sess":(4,21),"proj":(21,46),"status":(46,57),
     "model":(57,70),"context":(70,85),"last":(85,97)}
STATUS_OK = (b"Working", b"Input", b"Idle", b"New")
LAST_RE = re.compile(rb"^\s*(?:-|\d+[smhd] ago|just now)?\s*$")

header_rn = min(O.keys())
footer_rn = max(O.keys())
empty_oracle = any(b"(no claude panes)" in v for v in O.values())
empty_zig    = any(b"(no claude panes)" in v for v in Z.values())
need(empty_oracle == empty_zig,
     f"empty-state agreement (oracle={empty_oracle} zig={empty_zig}) [EXACT]")

# Header EXACT and footer EXACT.
need(O[header_rn] == Z[header_rn], "header row byte-identical [EXACT]")
need(O[footer_rn] == Z[footer_rn], "footer row byte-identical [EXACT]")

if empty_oracle:
    # Empty-state is fully deterministic — EXACT equality everywhere.
    for rn in O:
        need(O[rn] == Z[rn], f"empty-state row {rn} byte-identical [EXACT]")
    print("  [note] LIVE empty-state reached: full EXACT equality asserted")
else:
    # Populated rows: between header and footer.
    data_rns = [rn for rn in sorted(O) if rn != header_rn and rn != footer_rn]
    need(len(data_rns) >= 1, "at least one populated pane row [EXACT]")
    for rn in data_rns:
        o, z = O[rn], Z[rn]
        need(len(o) == len(z), f"row {rn} same width {len(o)} vs {len(z)} [EXACT]")
        for col in ("num", "sess", "proj", "model", "context"):
            a, b = C[col]
            need(o[a:b] == z[a:b], f"row {rn} {col} byte-identical [EXACT]")
        # Status: deterministic class can differ by a tick → MEMBERSHIP only.
        a, b = C["status"]
        so = o[a:b]; sz = z[a:b]
        need(any(lbl in so for lbl in STATUS_OK), f"row {rn} oracle Status in set [TOLERANCE]")
        need(any(lbl in sz for lbl in STATUS_OK), f"row {rn} zig Status in set [TOLERANCE]")
        # Last: relative time advances between the two runs → SKEW tolerance.
        a, b = C["last"]
        need(LAST_RE.match(o[a:b]) is not None, f"row {rn} oracle Last well-formed [TOLERANCE]")
        need(LAST_RE.match(z[a:b]) is not None, f"row {rn} zig Last well-formed [TOLERANCE]")
    print(f"  [note] LIVE populated: {len(data_rns)} pane row(s); "
          f"#/Session/Project/Model/Context EXACT, Status membership, Last skew-tolerant")
PY
    rm -f "$OOUT" "$ZOUT"
else
    note "STANDALONE FALLBACK: oracle unavailable, shape-only validation done in Steps 2-4"
fi

# ── Step 6: SIZE GATE ─────────────────────────────────────────────────────────
echo "== Step 6: SIZE GATE =="
SIZE="$(stat -c %s "$BIN")"
printf '  binary size: %s bytes (limit %s)\n' "$SIZE" "$SIZE_MAX"
[ "$SIZE" -le "$SIZE_MAX" ] || fail "size $SIZE exceeds limit $SIZE_MAX"
ok "size $SIZE <= $SIZE_MAX [EXACT]"

echo
echo "PARITY-SMOKE PASS (size=$SIZE)"
