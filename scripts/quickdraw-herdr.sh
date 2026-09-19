#!/bin/bash
# quickdraw for herdr — herdr port of scripts/quickdraw.sh (the tmux M-e switcher).
# Lists herdr workspaces (tmux session ≈ herdr workspace) and focuses the chosen one.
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

show_list() {
  local current_id=$1
  local selected_idx=$2
  [ ${#labels[@]} -eq 0 ] && exit 0

  local output=""
  output+=$'\033[H'
  output+=$'\033[?25l'
  output+=$'\033[K\n'

  for i in "${!labels[@]}"; do
    local name="${labels[$i]}"
    local num=$((i + 1))
    local marks=""
    [ "${ids[$i]}" = "$current_id" ] && marks="*"

    if [ "$i" -eq "$selected_idx" ]; then
      output+="> ${num}: ${name} ${marks}"$'\033[K\n'
    else
      output+="  ${num}: ${name} ${marks}"$'\033[K\n'
    fi
  done

  output+=$'\033[J'
  printf '%s' "$output"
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
  mapfile -t rows < <(get_ordered_workspaces)

  ids=()
  labels=()
  local row
  for row in "${rows[@]}"; do
    ids+=("${row%%$'\t'*}")
    labels+=("${row#*$'\t'}")
  done

  selected_idx=0
  for i in "${!ids[@]}"; do
    if [ "${ids[$i]}" = "$current_id" ]; then
      selected_idx=$i; break
    fi
  done

  # Shift+number → slot number
  declare -A SLOT_MAP=([!]=1 [@]=2 ['#']=3 ['$']=4 [%]=5 ['^']=6 [&]=7 ['*']=8 ['(']=9 [')']=10)

  while true; do
    show_list "$current_id" "$selected_idx"

    IFS= read -rsn1 key
    [ $? -ne 0 ] && exit 0

    # Enter — switch to highlighted workspace
    if [ -z "$key" ]; then
      switch_to "${ids[$selected_idx]}"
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
              ";2A") move_workspace selected_idx "up"   "$selected_idx" ;;
              ";2B") move_workspace selected_idx "down" "$selected_idx" ;;
            esac
          elif [ "$key4" = "A" ]; then
            move_workspace selected_idx "up"   "$selected_idx"
          elif [ "$key4" = "B" ]; then
            move_workspace selected_idx "down" "$selected_idx"
          fi
        fi
        continue

      elif [ "$key2" = "[" ]; then
        read -rsn1 -t 0.01 key3 2>/dev/null

        if [ "$key3" = "1" ]; then
          read -rsn3 -t 0.01 key4 2>/dev/null
          case "$key4" in
            ";2A") move_workspace selected_idx "up"   "$selected_idx" ;;
            ";2B") move_workspace selected_idx "down" "$selected_idx" ;;
          esac
        elif [ "$key3" = "A" ]; then
          if [ "$selected_idx" -gt 0 ]; then
            selected_idx=$((selected_idx - 1))
          else
            selected_idx=$((${#labels[@]} - 1))
          fi
        elif [ "$key3" = "B" ]; then
          if [ "$selected_idx" -lt $((${#labels[@]} - 1)) ]; then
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
        if [ "$selected_idx" -lt $((${#labels[@]} - 1)) ]; then
          selected_idx=$((selected_idx + 1))
        else
          selected_idx=0
        fi
        ;;
      J)
        move_workspace selected_idx "down" "$selected_idx"
        ;;
      k)
        if [ "$selected_idx" -gt 0 ]; then
          selected_idx=$((selected_idx - 1))
        else
          selected_idx=$((${#labels[@]} - 1))
        fi
        ;;
      K)
        move_workspace selected_idx "up" "$selected_idx"
        ;;
      q)
        exit 0
        ;;
      *)
        if [[ -n "${SLOT_MAP[$key]+_}" ]]; then
          move_to_slot selected_idx "${SLOT_MAP[$key]}" "$selected_idx"
        fi
        ;;
    esac
  done
}

# Non-interactive smoke test: print the ordered list (id, label, current marker).
if [ "${1:-}" = "--list" ]; then
  mapfile -t rows < <(get_ordered_workspaces)
  current_id=$(detect_current_id)
  i=1
  for row in "${rows[@]}"; do
    id="${row%%$'\t'*}"
    label="${row#*$'\t'}"
    mark=""
    [ "$id" = "$current_id" ] && mark=" *"
    printf '%s: %s\t(%s)%s\n' "$i" "$label" "$id" "$mark"
    i=$((i + 1))
  done
  exit 0
fi

inner
exit 0
