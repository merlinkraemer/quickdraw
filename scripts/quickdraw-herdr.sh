#!/bin/bash
# quickdraw for herdr — herdr port of scripts/quickdraw.sh (the tmux M-e switcher).
# Lists herdr workspaces (tmux session ≈ herdr workspace) as a tree: each workspace
# is a selectable project row, and the live orchestrator sessions of that workspace
# (from pia-sessions) are indented under it with a title and trailing count badge.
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

# The popup inherits the launching shell's environment, so COLUMNS/LINES can
# describe a different terminal. Prefer the popup's controlling PTY and only
# accept inherited dimensions when they agree with that measurement. The
# fallback is deliberately conservative: the old popup's 29-column interior.
refresh_terminal_size() {
  local tty_size="" rows="" cols="" width="" height="" tput_size=""
  local inherited_cols="${COLUMNS:-}" inherited_rows="${LINES:-}"

  tty_size=$(stty size < /dev/tty 2>/dev/null || true)
  if [ -n "$tty_size" ]; then
    read -r rows cols <<< "$tty_size"
  fi

  if [[ ! "$cols" =~ ^[0-9]+$ ]] || [ "$cols" -lt 1 ]; then
    # Clear inherited geometry; command substitution can make tput fall back
    # to terminfo's default (often 80), so only trust conservative answers.
    tput_size=$(env -u COLUMNS -u LINES tput cols < /dev/tty 2>/dev/null || true)
    if [[ "$tput_size" =~ ^[0-9]+$ ]] && [ "$tput_size" -gt 0 ] && [ "$tput_size" -le 29 ]; then
      cols=$tput_size
    fi
  fi
  if [[ ! "$rows" =~ ^[0-9]+$ ]] || [ "$rows" -lt 1 ]; then
    tput_size=$(env -u COLUMNS -u LINES tput lines < /dev/tty 2>/dev/null || true)
    if [[ "$tput_size" =~ ^[0-9]+$ ]] && [ "$tput_size" -gt 0 ] && [ "$tput_size" -le 12 ]; then
      rows=$tput_size
    fi
  fi

  if [[ "$cols" =~ ^[0-9]+$ ]] && [ "$cols" -gt 0 ]; then
    width=$cols
    if [[ "$inherited_cols" =~ ^[0-9]+$ ]] && [ "$inherited_cols" -eq "$cols" ]; then
      width=$inherited_cols
    fi
  else
    width=29
  fi
  if [[ "$rows" =~ ^[0-9]+$ ]] && [ "$rows" -gt 0 ]; then
    height=$rows
    if [[ "$inherited_rows" =~ ^[0-9]+$ ]] && [ "$inherited_rows" -eq "$rows" ]; then
      height=$inherited_rows
    fi
  else
    height=12
  fi

  POPUP_WIDTH=$width
  POPUP_HEIGHT=$height
}

POPUP_WIDTH=29
POPUP_HEIGHT=12
viewport_start=0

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

# Truncates by characters (not UTF-8 bytes); the popup symbols occupy one cell.
truncate_text() {
  local text=$1 max=$2
  [ "$max" -gt 0 ] || { printf ''; return; }
  if [ "${#text}" -le "$max" ]; then
    printf '%s' "$text"
  elif [ "$max" -eq 1 ]; then
    printf '…'
  else
    printf '%s…' "${text:0:$((max - 1))}"
  fi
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
#   row_label/pane/session/count/hhmm/title/number: per row kind ("" when N/A)
# Also refreshes ids[]/labels[] (workspaces only), which order/move use.
load_rows() {
  row_kind=(); row_ws_idx=(); row_ws_id=(); row_label=(); row_number=()
  row_pane=(); row_session=(); row_count=(); row_hhmm=(); row_title=()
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

    if [ -n "${orcs[$id]+x}" ]; then
      local os opid opane otitle ohhmm ocount
      while IFS=$'\x1f' read -r os opid opane otitle ohhmm ocount; do
        [ -z "$os" ] && continue
        row_kind+=("O"); row_ws_idx+=("$((w - 1))"); row_ws_id+=("$id")
        row_label+=(""); row_number+=("")
        row_pane+=("$opane"); row_session+=("$os"); row_count+=("$ocount")
        row_hhmm+=("$ohhmm"); row_title+=("$otitle")
      done <<< "${orcs[$id]}"
    fi
  done < <(get_ordered_workspaces)
}

# Formats one row within its terminal-cell budget. The optional scroll marker is
# kept in a reserved final column so it never clips a title or count badge.
render_row() {
  local index=$1 current_id=$2 selected=$3 scroll_marker=$4
  local prefix="  " row_width=$POPUP_WIDTH marker_width=${#4}
  [ "$selected" = true ] && prefix="> "
  row_width=$((row_width - marker_width))
  [ "$row_width" -lt 0 ] && row_width=0

  local body_width=$((row_width - ${#prefix}))
  [ "$body_width" -lt 0 ] && body_width=0
  local body="" line="${prefix}"

  if [ "${row_kind[$index]}" = W ]; then
    local base="${row_number[$index]}: " label="${row_label[$index]}" label_room
    if [ "${row_ws_id[$index]}" = "$current_id" ]; then
      label_room=$((body_width - ${#base} - 2))
      [ "$label_room" -lt 0 ] && label_room=0
      label=$(truncate_text "$label" "$label_room")
      body="${base}${label}"
      local padding=$((body_width - ${#body} - 1))
      [ "$padding" -lt 0 ] && padding=0
      printf -v body '%s%*s*' "$body" "$padding" ''
    else
      label_room=$((body_width - ${#base}))
      [ "$label_room" -lt 0 ] && label_room=0
      label=$(truncate_text "$label" "$label_room")
      body="${base}${label}"
    fi
  else
    local child_width=$((body_width - 2)) title="${row_title[$index]}"
    local count="${row_count[$index]:-0}" badge="" normalized
    normalized=$count
    [ "$child_width" -lt 0 ] && child_width=0
    while [[ "$normalized" == 0* && ${#normalized} -gt 1 ]]; do normalized=${normalized#0}; done
    if [ -n "$normalized" ] && [ "$normalized" != 0 ]; then
      badge="●${count}"
      if [ "${#badge}" -gt "$child_width" ]; then
        if [ "$child_width" -eq 1 ]; then
          badge="●"
        elif [ "$child_width" -gt 1 ]; then
          badge="●${count:0:$((child_width - 2))}…"
        else
          badge=""
        fi
      fi
    fi

    if [ -n "$badge" ]; then
      local title_room=$((child_width - ${#badge} - 1))
      [ "$title_room" -lt 0 ] && title_room=0
      title=$(truncate_text "$title" "$title_room")
      local padding=$((child_width - ${#title} - ${#badge}))
      [ "$padding" -lt 0 ] && padding=0
      printf -v body '  %s%*s%s' "$title" "$padding" '' "$badge"
    else
      title=$(truncate_text "$title" "$child_width")
      body="  ${title}"
    fi
  fi

  line+="$body$scroll_marker"
  printf '%s' "$line"
}

select_current_row() {
  selected_idx=0
  local i
  for i in "${!row_kind[@]}"; do
    if [ "${row_kind[$i]}" = W ] && [ "${row_ws_id[$i]}" = "$current_id" ]; then
      selected_idx=$i
      break
    fi
  done
}

# Draw the current viewport. One PTY row is reserved by the clear-line/header
# output, so list capacity is terminal height minus one.
render_view() {
  local current_id=$1 selected_idx=$2 interactive=$3
  local total=${#row_kind[@]}
  [ "$total" -gt 0 ] || return 0

  refresh_terminal_size
  local height visible
  height=$POPUP_HEIGHT
  visible=$((height - 1))
  [ "$visible" -lt 1 ] && visible=1

  if [ "$selected_idx" -lt "$viewport_start" ]; then
    viewport_start=$selected_idx
  elif [ "$selected_idx" -ge $((viewport_start + visible)) ]; then
    viewport_start=$((selected_idx - visible + 1))
  fi
  [ "$viewport_start" -lt 0 ] && viewport_start=0

  local end=$((viewport_start + visible))
  [ "$end" -gt "$total" ] && end=$total
  local output="" i selected marker
  if [ "$interactive" = true ]; then
    output+=$'\033[H\033[?25l\033[K\n'
  fi

  for ((i = viewport_start; i < end; i++)); do
    selected=false
    [ "$i" -eq "$selected_idx" ] && selected=true
    marker=""
    if [ "$i" -eq "$viewport_start" ] && [ "$viewport_start" -gt 0 ]; then marker="↑"; fi
    if [ "$i" -eq $((end - 1)) ] && [ "$end" -lt "$total" ]; then
      if [ -n "$marker" ]; then marker="↑↓"; else marker="↓"; fi
    fi
    local line
    line=$(render_row "$i" "$current_id" "$selected" "$marker")
    if [ "$interactive" = true ]; then
      output+="$line"$'\033[K\n'
    else
      output+="$line"$'\n'
    fi
  done

  if [ "$interactive" = true ]; then
    output+=$'\033[J'
    printf '%s' "$output"
  else
    printf '%s' "$output"
  fi
}

show_list() {
  render_view "$1" "$2" true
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

  select_current_row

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

# Non-interactive smoke test: print the same width-limited viewport as the popup.
if [ "${1:-}" = "--list" ]; then
  current_id=$(detect_current_id)
  load_rows
  select_current_row
  render_view "$current_id" "$selected_idx" false
  exit 0
fi

inner
exit 0
