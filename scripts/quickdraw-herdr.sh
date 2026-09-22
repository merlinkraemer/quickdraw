#!/bin/bash
# quickdraw for herdr — herdr port of scripts/quickdraw.sh (the tmux M-e switcher).
# Lists herdr workspaces (tmux session ≈ herdr workspace) as a tree: each workspace
# is a selectable project row, and the live orchestrator sessions of that workspace
# (from pia-sessions) are indented under it as "● N  HH:MM  title".
# Bound via [[keys.command]] type="popup" in ~/.config/herdr/config.toml.
# Debug/smoke test: quickdraw-herdr.sh --list
# Only re-exec if NOT already in bash 5+ (avoid infinite loop)
if [[ ! "$BASH_VERSION" =~ ^[5-9]\. ]]; then
  if [ -x /opt/homebrew/bin/bash ]; then
    exec /opt/homebrew/bin/bash "$0" "$@"
  elif [ -x /usr/local/bin/bash ]; then
    exec /usr/local/bin/bash "$0" "$@"
  fi
fi
set -u

HERDR="${HERDR_BIN_PATH:-herdr}"
ORDER_FILE="$HOME/.config/herdr/quickdraw-order"
# Width of the herdr popup; child rows are truncated to fit it.
POPUP_WIDTH=32

# Resolves the pia-sessions CLI: PATH, then $PIA_BIN_DIR, then ~/.pi/agent-astra/bin.
resolve_pia_sessions() {
  local candidate
  candidate=$(command -v pia-sessions 2>/dev/null || true)
  if [ -n "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  if [ -n "${PIA_BIN_DIR:-}" ] && [ -x "$PIA_BIN_DIR/pia-sessions" ]; then
    printf '%s\n' "$PIA_BIN_DIR/pia-sessions"; return 0
  fi
  if [ -x "$HOME/.pi/agent-astra/bin/pia-sessions" ]; then
    printf '%s\n' "$HOME/.pi/agent-astra/bin/pia-sessions"; return 0
  fi
  return 0
}

# Emits the raw pia-sessions TSV (workspace_id<TAB>session<TAB>pid<TAB>pane<TAB>title<TAB>HH:MM<TAB>count)
# or nothing when the CLI is missing/fails, so the popup degrades to the flat workspace list.
list_orchestrators() {
  local bin out
  bin=$(resolve_pia_sessions)
  [ -n "$bin" ] || return 0
  out=$("$bin" 2>/dev/null) || return 0
  [ -n "$out" ] && printf '%s\n' "$out"
}

# Truncates a title so a child row ("   ● N  HH:MM  title") fits POPUP_WIDTH columns.
truncate_title() {
  local title=$1 count=$2 avail
  avail=$((POPUP_WIDTH - 14 - ${#count}))
  if [ "$avail" -lt 1 ]; then avail=1; fi
  if [ "${#title}" -gt "$avail" ]; then
    if [ "$avail" -eq 1 ]; then
      title="…"
    else
      title="${title:0:$((avail - 1))}…"
    fi
  fi
  printf '%s\n' "$title"
}

# Emits TSV lines: workspace_id<TAB>label<TAB>number<TAB>focused(true|false)
list_workspaces() {
  if command -v jq >/dev/null 2>&1; then
    "$HERDR" workspace list 2>/dev/null \
      | jq -r '.result.workspaces[] | [.workspace_id, .label, .number, .focused] | @tsv'
  else
    "$HERDR" workspace list 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
for w in d["result"]["workspaces"]:
    print("\t".join([w["workspace_id"], w["label"], str(w["number"]), "true" if w["focused"] else "false"]))
'
  fi
}

# Prints the id of the current workspace: env var when herdr exposes it,
# otherwise the focused row from the live list.
detect_current_id() {
  local current_id="${HERDR_ACTIVE_WORKSPACE_ID:-${HERDR_WORKSPACE_ID:-}}"
  if [ -z "$current_id" ]; then
    local id label number focused
    while IFS=$'\t' read -r id label number focused; do
      if [ "$focused" = "true" ]; then current_id="$id"; break; fi
    done < <(list_workspaces)
  fi
  printf '%s\n' "$current_id"
}

# Emits TSV lines: workspace_id<TAB>label, in display order.
# Order comes from ORDER_FILE (labels, most recently saved order), with live-only
# entries kept and new workspaces appended by label (then number). Workspaces are
# identified internally by workspace_id; the order file is keyed by label like
# tmux quickdraw keys sessions by name.
get_ordered_workspaces() {
  declare -A rank=()
  local r=0 label
  if [ -f "$ORDER_FILE" ]; then
    while IFS= read -r label; do
      [ -z "$label" ] && continue
      if [ -z "${rank[$label]+_}" ]; then
        rank["$label"]=$r
        r=$((r + 1))
      fi
    done < "$ORDER_FILE"
  fi

  local id number focused
  while IFS=$'\t' read -r id label number focused; do
    [ -z "$id" ] && continue
    printf '%05d\t%s\t%s\t%s\n' "${rank[$label]:-99999}" "$label" "$number" "$id"
  done < <(list_workspaces) | sort -t$'\t' -k1,1n -k2,2 -k3,3n | awk -F'\t' '{ print $4 "\t" $2 }'
}

save_order() {
  mkdir -p "$(dirname "$ORDER_FILE")"
  printf '%s\n' "$@" > "$ORDER_FILE"
}

# Builds the flat row model from the ordered workspaces and their orchestrators.
# Globals (parallel arrays):
#   row_kind[i]    W (workspace/project row) or O (orchestrator child row)
#   row_ws_idx[i]  display index of the owning workspace
#   row_ws_id[i]   herdr workspace id
#   row_text[i]    display text without the 2-column cursor prefix
#   row_label/pane/session/count/hhmm/title/number: per row kind ("" when N/A)
# Also refreshes ids[]/labels[] (workspaces only), which order/move use.
load_rows() {
  row_kind=(); row_ws_idx=(); row_ws_id=(); row_label=(); row_number=()
  row_pane=(); row_session=(); row_count=(); row_hhmm=(); row_title=(); row_text=()
  ids=(); labels=()

  local sessions
  sessions=$(list_orchestrators)
  declare -A orcs=()
  if [ -n "$sessions" ]; then
    local ws s pid pane title hhmm count orc
    while IFS=$'\t' read -r ws s pid pane title hhmm count; do
      [ -z "$ws" ] && continue
      orc=$(printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' \
        "$s" "$pid" "$pane" "$title" "${hhmm:-}" "${count:-0}")
      if [ -n "${orcs[$ws]+x}" ]; then
        orcs[$ws]+=$'\n'"$orc"
      else
        orcs[$ws]="$orc"
      fi
    done <<< "$sessions"
  fi

  local w=0 id label number
  while IFS=$'\t' read -r id label number; do
    [ -z "$id" ] && continue
    w=$((w + 1))
    ids+=("$id")
    labels+=("$label")
    row_kind+=("W"); row_ws_idx+=("$((w - 1))"); row_ws_id+=("$id")
    row_label+=("$label"); row_number+=("$w")
    row_pane+=(""); row_session+=(""); row_count+=(""); row_hhmm+=(""); row_title+=("")
    row_text+=("$w: $label")

    if [ -n "${orcs[$id]+x}" ]; then
      local os opid opane otitle ohhmm ocount disp
      while IFS=$'\x1f' read -r os opid opane otitle ohhmm ocount; do
        [ -z "$os" ] && continue
        disp=$(truncate_title "$otitle" "$ocount")
        row_kind+=("O"); row_ws_idx+=("$((w - 1))"); row_ws_id+=("$id")
        row_label+=(""); row_number+=("")
        row_pane+=("$opane"); row_session+=("$os"); row_count+=("$ocount")
        row_hhmm+=("$ohhmm"); row_title+=("$disp")
        row_text+=("● ${ocount}  ${ohhmm}  ${disp}")
      done <<< "${orcs[$id]}"
    fi
  done < <(get_ordered_workspaces)
}

show_list() {
  local current_id=$1
  local selected_idx=$2
  [ ${#row_text[@]} -eq 0 ] && exit 0

  local output=""
  output+=$'\033[H'
  output+=$'\033[?25l'
  output+=$'\033[K\n'

  local i
  for i in "${!row_text[@]}"; do
    local prefix="  " marks=""
    [ "$i" -eq "$selected_idx" ] && prefix="> "

    if [ "${row_kind[$i]}" = "W" ]; then
      [ "${row_ws_id[$i]}" = "$current_id" ] && marks="*"
      output+="${prefix}${row_text[$i]} ${marks}"$'\033[K\n'
    else
      output+="${prefix} ${row_text[$i]}"$'\033[K\n'
    fi
  done

  output+=$'\033[J'
  printf '%s' "$output"
}

# First row index of the workspace block whose display index is $1.
workspace_row_index() {
  local target=$1 i
  for i in "${!row_kind[@]}"; do
    if [ "${row_kind[$i]}" = "W" ] && [ "${row_ws_idx[$i]}" = "$target" ]; then
      printf '%s\n' "$i"; return 0
    fi
  done
  printf '0\n'
}

# Moves the selected row's whole workspace block up/down; the selection follows the block.
move_selected() {
  local direction=$1
  local ws_i="${row_ws_idx[$selected_idx]}"
  local offset=$(( selected_idx - $(workspace_row_index "$ws_i") ))
  local new_i=$ws_i
  move_workspace new_i "$direction" "$ws_i" || return 0
  load_rows
  local base
  base=$(workspace_row_index "$new_i")
  selected_idx=$((base + offset))
  [ "$selected_idx" -ge "${#row_kind[@]}" ] && selected_idx=$(( ${#row_kind[@]} - 1 ))
}

# Pins the selected row's workspace block to a slot (i3-style).
slot_selected() {
  local slot=$1
  local ws_i="${row_ws_idx[$selected_idx]}"
  local offset=$(( selected_idx - $(workspace_row_index "$ws_i") ))
  local new_i=$ws_i
  move_to_slot new_i "$slot" "$ws_i" || return 0
  load_rows
  local base
  base=$(workspace_row_index "$new_i")
  selected_idx=$((base + offset))
  [ "$selected_idx" -ge "${#row_kind[@]}" ] && selected_idx=$(( ${#row_kind[@]} - 1 ))
}

# Enter dispatch: workspace rows focus the workspace; orchestrator rows focus the
# workspace first, then the pane (if the pane is gone the workspace stays focused).
activate_row() {
  local i=$1
  switch_to "${row_ws_id[$i]}"
  [ "${row_kind[$i]}" = "O" ] || return 0
  local pane="${row_pane[$i]}"
  [ -n "$pane" ] && [ "$pane" != "-" ] && "$HERDR" pane focus "$pane" >/dev/null 2>&1
  return 0
}

# Move the selected workspace up/down in the list.
# Uses namerefs (bash 5+) to modify the caller's ids/labels/selected_idx in-place.
# Usage: move_workspace new_idx_ref direction selected_idx
move_workspace() {
  declare -n _mv_idx=$1
  local direction=$2
  local current_idx=$3

  local target_idx=$current_idx
  if   [ "$direction" = "up"   ] && [ "$current_idx" -gt 0 ]; then
    target_idx=$((current_idx - 1))
  elif [ "$direction" = "down" ] && [ "$current_idx" -lt $((${#labels[@]} - 1)) ]; then
    target_idx=$((current_idx + 1))
  else
    return 1
  fi

  local tmp
  tmp="${ids[$current_idx]}";    ids[$current_idx]="${ids[$target_idx]}";       ids[$target_idx]="$tmp"
  tmp="${labels[$current_idx]}"; labels[$current_idx]="${labels[$target_idx]}"; labels[$target_idx]="$tmp"

  save_order "${labels[@]}"
  _mv_idx=$target_idx
}

# Move the selected workspace to a specific numbered slot (i3-style).
# Uses namerefs (bash 5+) to modify the caller's ids/labels/selected_idx in-place.
# Usage: move_to_slot new_idx_ref target_slot selected_idx
move_to_slot() {
  declare -n _sl_idx=$1
  local target_slot=$2
  local _selected_idx=$3

  local max_idx=$((${#labels[@]} - 1))
  local target_idx=$((target_slot - 1))
  [ "$target_idx" -lt 0 ]         && target_idx=0
  [ "$target_idx" -gt "$max_idx" ] && target_idx=$max_idx
  [ "$target_idx" -eq "$_selected_idx" ] && return 1

  local moving_id="${ids[$_selected_idx]}"
  local moving_label="${labels[$_selected_idx]}"
  local tmp_ids=() tmp_labels=()
  for i in "${!ids[@]}"; do
    [ "$i" -ne "$_selected_idx" ] && { tmp_ids+=("${ids[$i]}"); tmp_labels+=("${labels[$i]}"); }
  done

  local result_ids=() result_labels=()
  local inserted=false
  for i in "${!tmp_ids[@]}"; do
    if [ "$i" -eq "$target_idx" ] && [ "$inserted" = false ]; then
      result_ids+=("$moving_id"); result_labels+=("$moving_label"); inserted=true
    fi
    result_ids+=("${tmp_ids[$i]}"); result_labels+=("${tmp_labels[$i]}")
  done
  if [ "$inserted" = false ]; then
    result_ids+=("$moving_id"); result_labels+=("$moving_label")
  fi

  ids=("${result_ids[@]}")
  labels=("${result_labels[@]}")
  save_order "${labels[@]}"
  _sl_idx=$target_idx
}

switch_to() {
  local target_id=$1
  [ -n "$target_id" ] && [ "$target_id" != "$current_id" ] && \
    "$HERDR" workspace focus "$target_id" >/dev/null 2>&1
}

inner() {
  trap 'tput cnorm' EXIT

  current_id=$(detect_current_id)
  load_rows

  selected_idx=0
  for i in "${!row_kind[@]}"; do
    if [ "${row_kind[$i]}" = "W" ] && [ "${row_ws_id[$i]}" = "$current_id" ]; then
      selected_idx=$i; break
    fi
  done

  # Shift+number → slot number
  declare -A SLOT_MAP=([!]=1 [@]=2 ['#']=3 ['$']=4 [%]=5 ['^']=6 [&]=7 ['*']=8 ['(']=9 [')']=10)

  while true; do
    show_list "$current_id" "$selected_idx"

    IFS= read -rsn1 key
    [ $? -ne 0 ] && exit 0

    # Enter — dispatch on the highlighted row (workspace vs orchestrator)
    if [ -z "$key" ]; then
      activate_row "$selected_idx"
      exit 0
    fi

    if [ "$key" = $'\x1b' ]; then
      read -rsn1 -t 0.01 key2 2>/dev/null

      if [ "$key2" = $'\x1b' ]; then
        # Option modifier: ESC ESC [ ...
        read -rsn1 -t 0.01 key3 2>/dev/null
        if [ "$key3" = "[" ]; then
          read -rsn1 -t 0.01 key4 2>/dev/null
          if [ "$key4" = "1" ]; then
            read -rsn3 -t 0.01 key5 2>/dev/null
            case "$key5" in
              ";2A") move_selected "up" ;;
              ";2B") move_selected "down" ;;
            esac
          elif [ "$key4" = "A" ]; then
            move_selected "up"
          elif [ "$key4" = "B" ]; then
            move_selected "down"
          fi
        fi
        continue

      elif [ "$key2" = "[" ]; then
        read -rsn1 -t 0.01 key3 2>/dev/null

        if [ "$key3" = "1" ]; then
          read -rsn3 -t 0.01 key4 2>/dev/null
          case "$key4" in
            ";2A") move_selected "up" ;;
            ";2B") move_selected "down" ;;
          esac
        elif [ "$key3" = "A" ]; then
          if [ "$selected_idx" -gt 0 ]; then
            selected_idx=$((selected_idx - 1))
          else
            selected_idx=$(( ${#row_kind[@]} - 1 ))
          fi
        elif [ "$key3" = "B" ]; then
          if [ "$selected_idx" -lt $((${#row_kind[@]} - 1)) ]; then
            selected_idx=$((selected_idx + 1))
          else
            selected_idx=0
          fi
        fi
        continue

      else
        # Plain Escape
        exit 0
      fi
    fi

    case "$key" in
      [1-9]|0)
        sel=$key
        [ "$sel" = "0" ] && sel=10
        if [ "$((sel - 1))" -lt "${#ids[@]}" ]; then
          switch_to "${ids[$((sel-1))]}"
        fi
        exit 0
        ;;
      j)
        if [ "$selected_idx" -lt $((${#row_kind[@]} - 1)) ]; then
          selected_idx=$((selected_idx + 1))
        else
          selected_idx=0
        fi
        ;;
      J)
        move_selected "down"
        ;;
      k)
        if [ "$selected_idx" -gt 0 ]; then
          selected_idx=$((selected_idx - 1))
        else
          selected_idx=$(( ${#row_kind[@]} - 1 ))
        fi
        ;;
      K)
        move_selected "up"
        ;;
      q)
        exit 0
        ;;
      *)
        if [[ -n "${SLOT_MAP[$key]+_}" ]]; then
          slot_selected "${SLOT_MAP[$key]}"
        fi
        ;;
    esac
  done
}

# Non-interactive smoke test: print the tree (workspaces + orchestrators).
if [ "${1:-}" = "--list" ]; then
  current_id=$(detect_current_id)
  load_rows
  for r in "${!row_kind[@]}"; do
    if [ "${row_kind[$r]}" = "W" ]; then
      mark=""
      [ "${row_ws_id[$r]}" = "$current_id" ] && mark=" *"
      printf '%s: %s\t(%s)%s\n' "${row_number[$r]}" "${row_label[$r]}" "${row_ws_id[$r]}" "$mark"
    else
      printf '   ● %s  %s  %s\n' "${row_count[$r]}" "${row_hhmm[$r]}" "${row_title[$r]}"
    fi
  done
  exit 0
fi

inner
exit 0
