# Source in ~/.zshrc for `agy resume` fzf conversation picker.
agy() {
  [[ "$1" == resume ]] || { command agy "$@"; return; }
  shift
  local dir=$HOME/.gemini/antigravity-cli pick id ws
  pick=$(sqlite3 -separator $'\t' "$dir/conversation_summaries.db" \
      "select conversation_id, strftime('%m-%d %H:%M', last_user_input_time, 'localtime'), step_count, workspace_uris,
              case when title='' then substr(replace(preview, char(10), ' '), 1, 70) else title end
       from conversation_summaries where parent_conversation_id='' order by last_user_input_time desc" |
    while IFS=$'\t' read -r id t n ws title; do
      [[ -e "$dir/conversations/$id.db" && "$n" -gt 0 ]] || continue
      ws=${${ws#\[\"file://}%%\"*}
      printf '%s\t%s\t%s\t%4s steps\t%s\n' "$id" "$ws" "$t" "$n" "$title  ${ws/#$HOME/~}"
    done | fzf --delimiter=$'\t' --with-nth=3.. --no-sort --reverse --prompt='agy resume> ' --height=60%) || return
  id=${pick%%$'\t'*}; ws=$(cut -f2 <<<"$pick")
  ( cd "${ws:-$PWD}" 2>/dev/null; command agy --conversation "$id" "$@" )
}
