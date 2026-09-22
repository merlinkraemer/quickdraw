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

# --- fixtures ---------------------------------------------------------------
export HOME="$TMP/home"
mkdir -p "$HOME/.config/herdr" "$TMP/bin" "$TMP/pia-bin"
unset PIA_BIN_DIR STUB_SESSIONS_FAIL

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
  env -u HERDR_WORKSPACE_ID -u HERDR_ACTIVE_WORKSPACE_ID TERM=xterm "$@" > "$out" 2>"$TMP/stderr"
}

# --- 1. tree via pia-sessions on PATH --------------------------------------
{
  printf '1: threads-harness\t(wG) *\n'
  printf '   ● 3  12:41  Resume worker sp…\n'
  printf '   ● 0  09:05  A very long orch…\n'
  printf '2: quickdraw\t(wH)\n'
  printf '   ● 1  08:00  Fix order file\n'
  printf '   ● 2  10:10  Deferred pane se…\n'
} > "$TMP/expected-tree"

run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list
check "tree: order file, indented children, 32-col truncation" "$TMP/expected-tree" "$TMP/out"

# --- 2. pia-sessions fails -> flat fallback --------------------------------
{
  printf '1: threads-harness\t(wG) *\n'
  printf '2: quickdraw\t(wH)\n'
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
  printf '1: quickdraw\t(wH)\n'
  printf '   ● 1  08:00  Fix order file\n'
  printf '   ● 2  10:10  Deferred pane se…\n'
  printf '2: threads-harness\t(wG) *\n'
  printf '   ● 3  12:41  Resume worker sp…\n'
  printf '   ● 0  09:05  A very long orch…\n'
} > "$TMP/expected-moved"

run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW" --list
check "move: children stay under their workspace" "$TMP/expected-moved" "$TMP/out"

# --- 8. popup frame renders the selected row --------------------------------
printf 'threads-harness\nquickdraw\n' > "$ORDER_FILE"
printf 'jq' | run "$TMP/out" env PATH="$TMP/bin:$SAFE_PATH" "$QUICKDRAW"
if grep -qF '>  ● 3  12:41  Resume worker sp…' "$TMP/out" \
   && grep -qF '   ● 2  10:10  Deferred pane se…' "$TMP/out" \
   && grep -qF '1: threads-harness *' "$TMP/out"; then
  echo "ok - popup: selected child row, indented sibling row"
  pass=$((pass + 1))
else
  echo "FAIL - popup: selected child row, indented sibling row"
  fail=$((fail + 1))
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "$pass passed, 0 failed"
  exit 0
fi
echo "$pass passed, $fail failed"
exit 1