#!/bin/bash
# Antigravity CLI status line: mirrors Starship (dir + git_branch + git_status)
# and appends remaining 5h / weekly quota, while also feeding ~/.topnotchers/usage/antigravity.json.

input=$(cat)

cwd=$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty' 2>/dev/null)

reset='\033[0m'
dir_color='\033[2;36m'      # dim cyan
branch_color='\033[2;3;36m' # dim italic cyan
status_color='\033[2;36m'   # dim cyan
limits_color='\033[2m'      # dim

git_root=""
if [ -n "$cwd" ]; then
  git_root=$(git -C "$cwd" --no-optional-locks rev-parse --show-toplevel 2>/dev/null)
fi

truncate_last2() {
  local path="$1"
  IFS='/' read -r -a parts <<< "$path"
  local n=${#parts[@]}
  if [ "$n" -gt 2 ]; then
    echo "…/${parts[$((n-2))]}/${parts[$((n-1))]}"
  else
    echo "$path"
  fi
}

# --- directory segment ---
dir_display=""
if [ -n "$git_root" ]; then
  repo_name=$(basename "$git_root")
  rel_path=${cwd#"$git_root"}
  rel_path=${rel_path#/}
  if [ -n "$rel_path" ]; then
    dir_display="${dir_color}${repo_name}/$(truncate_last2 "$rel_path")${reset}"
  else
    dir_display="${dir_color}${repo_name}${reset}"
  fi
elif [ -n "$cwd" ]; then
  display_path="$cwd"
  case "$display_path" in
    "$HOME"/*) display_path="~${display_path#$HOME}" ;;
    "$HOME") display_path="~" ;;
  esac
  dir_display="${dir_color}$(truncate_last2 "$display_path")${reset}"
fi

# --- git_branch & git_status segments ---
branch_display=""
status_display=""
if [ -n "$git_root" ]; then
  branch=$(git -C "$cwd" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null || \
           git -C "$cwd" --no-optional-locks rev-parse --short HEAD 2>/dev/null)
  [ -n "$branch" ] && branch_display=" ${branch_color}${branch}${reset}"

  symbols=""
  ab=$(git -C "$cwd" --no-optional-locks rev-list --left-right --count 'HEAD...@{upstream}' 2>/dev/null)
  if [ -n "$ab" ]; then
    ahead=$(echo "$ab" | awk '{print $1}')
    behind=$(echo "$ab" | awk '{print $2}')
    if [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
      symbols="⇕⇡${ahead}⇣${behind} "
    elif [ "$ahead" -gt 0 ]; then
      symbols="⇡${ahead} "
    elif [ "$behind" -gt 0 ]; then
      symbols="⇣${behind} "
    fi
  fi
  porcelain=$(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null)
  if [ -n "$porcelain" ]; then
    echo "$porcelain" | grep -q '^??' && symbols="${symbols}? "
    echo "$porcelain" | grep -qE '^.M|^M.' && symbols="${symbols}! "
  fi
  [ -n "$symbols" ] && status_display=" ${status_color}${symbols}${reset}"
fi

# --- quota (5h / weekly remaining) + optional usage export ---
now=$(date +%s)
quota_json=$(printf '%s' "$input" | jq -c --argjson now "$now" '
  def fam($m):
    if ($m | ascii_downcase | test("claude")) then "claude"
    elif ($m | ascii_downcase | test("gpt|o[134]")) then "gpt"
    else "gemini" end;
  (.quota // {}) as $q |
  (fam(.model.id // .model.display_name // "gemini")) as $f |
  ($q | to_entries | map(select(.value | type == "object" and has("remaining_fraction")))) as $all |
  ($all | map(select(.key | ascii_downcase | contains($f)))) as $fam_entries |
  (if ($fam_entries | length) > 0 then $fam_entries else $all end) as $entries |
  ($entries | map(select((.key | ascii_downcase | test("5h|five|short|session")) or ((.value.reset_in_seconds // 999999) <= 25200))) | first) as $five |
  ($entries | map(select((.key | ascii_downcase | test("week|7d")) or ((.value.reset_in_seconds // 0) > 86400))) | first) as $week |
  {
    five_left: (if $five then (($five.value.remaining_fraction * 100) | round) else null end),
    week_left: (if $week then (($week.value.remaining_fraction * 100) | round) else null end),
    topnotchers: (
      {}
      + (if $five then {five_hour: {used_percentage: (((1 - $five.value.remaining_fraction) * 100) | round), resets_at: (if $five.value.reset_in_seconds then ($now + $five.value.reset_in_seconds) else null end)}} else {} end)
      + (if $week then {seven_day: {used_percentage: (((1 - $week.value.remaining_fraction) * 100) | round), resets_at: (if $week.value.reset_in_seconds then ($now + $week.value.reset_in_seconds) else null end)}} else {} end)
    )
  }
' 2>/dev/null)

usage_out="${AGY_USAGE_FILE:-}"
if [ -z "$usage_out" ] && [ -d "$HOME/.topnotchers" ]; then
  usage_out="$HOME/.topnotchers/usage/antigravity.json"
fi
if [ -n "$quota_json" ] && [ -n "$usage_out" ]; then
  tn=$(printf '%s' "$quota_json" | jq -c 'select(.topnotchers | length > 0) | .topnotchers' 2>/dev/null)
  if [ -n "$tn" ]; then
    mkdir -p "$(dirname "$usage_out")"
    printf '%s\n' "$tn" > "$usage_out" 2>/dev/null
  fi
fi

five_left=$(printf '%s' "$quota_json" | jq -r '.five_left // empty' 2>/dev/null)
week_left=$(printf '%s' "$quota_json" | jq -r '.week_left // empty' 2>/dev/null)

limits=""
if [ -n "$five_left" ] || [ -n "$week_left" ]; then
  parts=()
  [ -n "$five_left" ] && parts+=("5h:${five_left}%")
  [ -n "$week_left" ] && parts+=("wk:${week_left}%")
  joined="${parts[*]}"
  limits="  ${limits_color}${joined} left${reset}"
fi

printf "%b\n" "${dir_display}${branch_display}${status_display}${limits}"
