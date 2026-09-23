#!/bin/bash
# Deterministic smoke test for scripts/quickdraw-herdr.sh.
#
# Stubs herdr (via HERDR_BIN_PATH) and pia-sessions (PATH / PIA_BIN_DIR / HOME
# fallbacks) with fixed fixtures, then asserts the exact `--list` tree, the
# workspace order read from a temp quickdraw-order file, the flat fallback when
# pia-sessions fails or is missing, Enter dispatch argv, and that reordering a
# workspace carries its orchestrator children with it.
#
# Run: scripts/test-quickdraw-herdr.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUICKDRAW="$SCRIPT_DIR/quickdraw-herdr.sh"
SAFE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
check() { # name expected_file actual_file
  local name=$1
  if diff -u "$2" "$3" > "$TMP/diff"; then
    echo "ok - $name"
    pass=$((pass + 1))
  else
    echo "FAIL - $name"
    sed 's/^/    /' "$TMP/diff"
    fail=$((fail + 1))
  fi
}
check_text() { # name expected actual
  printf '%s' "$2" > "$TMP/expected-text"
  if [ -z "$3" ]; then
    : > "$TMP/actual-text"
  else
    printf '%s\n' "$3" > "$TMP/actual-text"
  fi
  check "$1" "$TMP/expected-text" "$TMP/actual-text"
}
assert_width() { # name terminal_width output_file
  if python3 - "$2" "$3" <<'PY'
import sys
width = int(sys.argv[1])
for number, line in enumerate(open(sys.argv[2], encoding="utf-8").read().splitlines(), 1):
    if len(line) > width:
        print(f"line {number} is {len(line)} characters (limit {width}): {line!r}")
        sys.exit(1)
PY
  then
    echo "ok - $1"
    pass=$((pass + 1))
  else
    echo "FAIL - $1"
    fail=$((fail + 1))
  fi
}

# --- fixtures ---------------------------------------------------------------
export HOME="$TMP/home"
mkdir -p "$HOME/.config/herdr" "$TMP/bin" "$TMP/pia-bin"
unset PIA_BIN_DIR STUB_SESSIONS_FAIL HERDR_WORKSPACE_ID HERDR_ACTIVE_WORKSPACE_ID

ORDER_FILE="$HOME/.config/herdr/quickdraw-order"
printf 'threads-harness\nquickdraw\n' > "$ORDER_FILE"

export HERDR_BIN_PATH="$TMP/bin/herdr"
export STUB_LOG="$TMP/herdr.log"
export STUB_SESSIONS_FILE="$TMP/sessions.tsv"

cat > "$TMP/bin/herdr" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "workspace list")
    cat <<'JSON'
{"result":{"workspaces":[{"workspace_id":"wG","label":"threads-harness","number":1,"focused":true},{"workspace_id":"wH","label":"quickdraw","number":2,"focused":false}]}}
JSON
    ;;
  *)
    printf '%s\n' "$*" >> "$STUB_LOG"
    ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/herdr"

cat > "$TMP/bin/pia-sessions" <<'STUB'
#!/bin/bash
if [ -n "${STUB_SESSIONS_FAIL:-}" ]; then
  echo "pia-sessions: boom" >&2
  exit 1
fi
cat "$STUB_SESSIONS_FILE"
STUB
chmod +x "$TMP/bin/pia-sessions"

# workspace_id<TAB>session<TAB>pid<TAB>pane<TAB>title<TAB>HH:MM<TAB>count
printf 'wG\t1001\t11111\twG:p1\tResume worker spawn retry logic\t12:41\t3\n' > "$STUB_SESSIONS_FILE"
printf 'wG\t1002\t22222\twG:p2\tA very long orchestrator title that must be truncated\t09:05\t0\n' >> "$STUB_SESSIONS_FILE"
printf 'wH\t1003\t33333\twH:p3\tFix order file\t08:00\t1\n' >> "$STUB_SESSIONS_FILE"
# Orchestrator whose workspace is not in the live herdr list: must be dropped.
printf 'wZ\t1009\t99999\twZ:p9\tOrphan session\t07:00\t2\n' >> "$STUB_SESSIONS_FILE"
# Orchestrator without a recorded pane (part A emits "-").
printf 'wH\t1004\t44444\t-\tDeferred pane session\t10:10\t2\n' >> "$STUB_SESSIONS_FILE"

run() { # env-prefixed command with the popup-friendly env; stdout -> "$1"
  local out=$1; shift
  env -u HERDR_WORKSPACE_ID -u HERDR_ACTIVE_WORKSPACE_ID TERM=xterm COLUMNS=29 LINES=12 "$@" > "$out" 2>"$TMP/stderr"
}
run_pty() { # output rows cols inherited_columns inherited_lines command [args...]
  local output=$1 rows=$2 cols=$3 columns=$4 lines=$5
  shift 5
  python3 - "$output" "$rows" "$cols" "$columns" "$lines" "$TMP/bin:$SAFE_PATH" "$@" <<'PY'
import fcntl
import os
import pty
import select
import struct
import sys
import termios
import time

output_path, rows, cols, columns, lines, path = sys.argv[1:7]
command = sys.argv[7:]
pid, master = pty.fork()
if pid == 0:
    fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", int(rows), int(cols), 0, 0))
    env = os.environ.copy()
    env.update({"COLUMNS": columns, "LINES": lines, "TERM": "xterm", "PATH": path})
    os.execvpe(command[0], command, env)

output = bytearray()
deadline = time.monotonic() + 10
while time.monotonic() < deadline:
    ready, _, _ = select.select([master], [], [], 0.5)
    if not ready:
        continue
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    output.extend(chunk)
else:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
    raise SystemExit("PTY command timed out")
_, status = os.waitpid(pid, 0)
if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
    raise SystemExit(f"PTY command exited with wait status {status}")
open(output_path, "wb").write(output)
PY
}

# --- 1. tree via pia-sessions on PATH --------------------------------------
{
  printf '> 1: threads-harness        *\n'
  printf '    Resume worker spawn r… ●3\n'
  printf '    A very long orchestrator…\n'
  printf '  2: quickdraw\n'
  printf '    Fix order file         ●1\n'
  printf '    Deferred pane session  ●2\n'
} > "$TMP/expected-tree"

run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list
check "tree: title first, count badge right-aligned, zero count omitted" "$TMP/expected-tree" "$TMP/out"
if grep -qF '●0' "$TMP/out" || grep -qF '12:41' "$TMP/out"; then
  echo "FAIL - row: count zero has no badge and start time is omitted"
  fail=$((fail + 1))
else
  echo "ok - row: count zero has no badge and start time is omitted"
  pass=$((pass + 1))
fi
run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" COLUMNS=20 "$QUICKDRAW" --list
assert_width "width: ignores unverified COLUMNS and falls back to 29" 29 "$TMP/out"
run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list
assert_width "width: all rows fit 29 columns" 29 "$TMP/out"
run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" COLUMNS=57 "$QUICKDRAW" --list
assert_width "width: ignores unverified COLUMNS and falls back to 29" 29 "$TMP/out"

# A real controlling PTY proves stale inherited geometry is ignored. The
# instrumented wrapper logs competing sources, then renders the actual script.
cat > "$TMP/pty-probe" <<'PROBE'
#!/bin/bash
{
  printf 'COLUMNS=%s\n' "${COLUMNS-}"
  printf 'tput cols=%s\n' "$(tput cols 2>/dev/null || true)"
  printf 'stty size < /dev/tty=%s\n' "$(stty size </dev/tty 2>/dev/null || true)"
  printf 'tput cols 2>/dev/tty=%s\n' "$(tput cols 2>/dev/tty 2>/dev/null || true)"
  printf 'tput cols < /dev/tty with COLUMNS unset=%s\n' "$(env -u COLUMNS -u LINES tput cols </dev/tty 2>/dev/null || true)"
} >> "$PTY_MEASUREMENTS"
exec "$QUICKDRAW" --list
PROBE
chmod +x "$TMP/pty-probe"
export PTY_MEASUREMENTS="$TMP/pty-measurements.log" QUICKDRAW
if run_pty "$TMP/pty-render" 12 29 120 40 "$TMP/pty-probe" \
   && python3 - "$TMP/pty-render" "$PTY_MEASUREMENTS" <<'PY'
import sys
render_path, measurements_path = sys.argv[1:]
measurements = open(measurements_path, encoding="utf-8").read()
expected = [
    "COLUMNS=120",
    "tput cols=120",
    "stty size < /dev/tty=12 29",
    "tput cols 2>/dev/tty=120",
    "tput cols < /dev/tty with COLUMNS unset=80",
]
for item in expected:
    if item not in measurements:
        raise SystemExit(f"missing PTY measurement {item!r}:\\n{measurements}")
for number, line in enumerate(open(render_path, encoding="utf-8").read().splitlines(), 1):
    if len(line) > 29:
        raise SystemExit(f"rendered PTY line {number} is {len(line)} chars (> 29): {line!r}")
PY
then
  echo "ok - PTY: COLUMNS=120 but 29x12 popup render fits its own width"
  sed 's/^/    /' "$PTY_MEASUREMENTS"
  pass=$((pass + 1))
else
  echo "FAIL - PTY: popup dimensions must come from its own terminal"
  fail=$((fail + 1))
fi
# Restore the standard-width render for the path-resolution cases below.
run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list

# --- 2. pia-sessions fails -> flat fallback --------------------------------
{
  printf '> 1: threads-harness        *\n'
  printf '  2: quickdraw\n'
} > "$TMP/expected-flat"

run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" STUB_SESSIONS_FAIL=1 "$QUICKDRAW" --list
check "fallback: pia-sessions exits non-zero" "$TMP/expected-flat" "$TMP/out"

# --- 3. pia-sessions missing -> flat fallback ------------------------------
run "$TMP/out" env PATH="$SAFE_PATH" "$QUICKDRAW" --list
check "fallback: pia-sessions not on PATH/PIA_BIN_DIR/HOME" "$TMP/expected-flat" "$TMP/out"

# --- 4. PIA_BIN_DIR fallback ------------------------------------------------
cp "$TMP/bin/pia-sessions" "$TMP/pia-bin/pia-sessions"
run "$TMP/out" env PATH="$SAFE_PATH" PIA_BIN_DIR="$TMP/pia-bin" "$QUICKDRAW" --list
check "resolve: \$PIA_BIN_DIR/pia-sessions" "$TMP/expected-tree" "$TMP/out"

# --- 5. \$HOME/.pi/agent-astra/bin fallback ---------------------------------
mkdir -p "$HOME/.pi/agent-astra/bin"
cp "$TMP/bin/pia-sessions" "$HOME/.pi/agent-astra/bin/pia-sessions"
run "$TMP/out" env PATH="$SAFE_PATH" "$QUICKDRAW" --list
check "resolve: \$HOME/.pi/agent-astra/bin/pia-sessions" "$TMP/expected-tree" "$TMP/out"

# --- 6. Enter dispatch argv -------------------------------------------------
: > "$STUB_LOG"
printf 'jjjj\n' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
check_text "enter: orchestrator row focuses workspace then pane" \
  $'workspace focus wH\npane focus wH:p3\n' "$(cat "$STUB_LOG")"

: > "$STUB_LOG"
printf 'jjj\n' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
check_text "enter: workspace row focuses workspace only" \
  $'workspace focus wH\n' "$(cat "$STUB_LOG")"

: > "$STUB_LOG"
printf 'jjjjj\n' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
check_text "enter: orchestrator row without a pane focuses workspace only" \
  $'workspace focus wH\n' "$(cat "$STUB_LOG")"

# --- 7. moving a workspace carries its children ------------------------------
printf 'threads-harness\nquickdraw\n' > "$ORDER_FILE"
printf 'Jq' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
check_text "move: J on first workspace saves new order" \
  $'quickdraw\nthreads-harness\n' "$(cat "$ORDER_FILE")"

{
  printf '  1: quickdraw\n'
  printf '    Fix order file         ●1\n'
  printf '    Deferred pane session  ●2\n'
  printf '> 2: threads-harness        *\n'
  printf '    Resume worker spawn r… ●3\n'
  printf '    A very long orchestrator…\n'
} > "$TMP/expected-moved"

run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list
check "move: children stay under their workspace" "$TMP/expected-moved" "$TMP/out"

# --- 8. popup frame renders the selected row --------------------------------
printf 'threads-harness\nquickdraw\n' > "$ORDER_FILE"
printf 'jq' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
if grep -qF '>   Resume worker spawn r… ●3' "$TMP/out" \
   && grep -qF '    Deferred pane session  ●2' "$TMP/out" \
   && grep -qF '1: threads-harness' "$TMP/out"; then
  echo "ok - popup: selected child row, indented sibling row"
  pass=$((pass + 1))
else
  echo "FAIL - popup: selected child row, indented sibling row"
  fail=$((fail + 1))
fi

printf '\033[Bq' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
if grep -qF '>   Resume worker spawn r… ●3' "$TMP/out"; then
  echo "ok - arrows: Down selects the next child row"
  pass=$((pass + 1))
else
  echo "FAIL - arrows: Down selects the next child row"
  fail=$((fail + 1))
fi

printf '\033[Aq' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
if grep -qF '>   Deferred pane session  ●2' "$TMP/out"; then
  echo "ok - arrows: Up wraps to the last child row"
  pass=$((pass + 1))
else
  echo "FAIL - arrows: Up wraps to the last child row"
  fail=$((fail + 1))
fi

# --- 9. scrolling keeps a deep current workspace visible ---------------------
cp "$STUB_SESSIONS_FILE" "$TMP/sessions-short.tsv"
for n in 1010 1011 1012 1013 1014 1015 1016 1017; do
  printf 'wG\t%s\t%s\twG:p%s\tExtra orchestrator task %s\t11:11\t1\n' "$n" "$n" "$n" "$n" >> "$STUB_SESSIONS_FILE"
done
export HERDR_ACTIVE_WORKSPACE_ID=wH
run_pty "$TMP/out" 6 29 120 40 "$QUICKDRAW" --list
unset HERDR_ACTIVE_WORKSPACE_ID
assert_width "scroll: viewport rows fit 29 columns" 29 "$TMP/out"
if python3 - "$TMP/out" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
assert len(lines) == 5, f"expected 5 viewport rows, got {len(lines)}"
assert lines[0].endswith("↑"), f"missing above marker: {lines[0]!r}"
assert lines[-1].endswith("↓"), f"missing below marker: {lines[-1]!r}"
assert any(line.startswith("> 2: quickdraw") for line in lines), "selected workspace not visible"
PY
then
  echo "ok - scroll: selected row stays visible with above/below markers"
  pass=$((pass + 1))
else
  echo "FAIL - scroll: selected row stays visible with above/below markers"
  sed 's/^/    /' "$TMP/out"
  fail=$((fail + 1))
fi
cp "$TMP/sessions-short.tsv" "$STUB_SESSIONS_FILE"

echo
if [ "$fail" -eq 0 ]; then
  echo "$pass passed, 0 failed"
  exit 0
fi
echo "$pass passed, $fail failed"
exit 1