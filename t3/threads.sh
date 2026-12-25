# Prints every T3 Code project of this machine with its threads, for
# reviewr.t3 (run by bash, over ssh for another machine). One record per
# project, each starting with \036: the project as JSON on a line, its GitHub
# remotes on a line, then `t3 thread list --json`.
set -u
PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
T3=$(command -v t3 || echo "$HOME/.t3/bin/t3")
[ -x "$T3" ] || { echo "t3 is not installed" >&2; exit 1; }
db="${T3CODE_HOME:-$HOME/.t3}/userdata/statev2.sqlite"
out=$(mktemp -d)
export T3 out
trap 'rm -rf "$out"' EXIT

# No t3 command lists projects, so this one table is read directly.
sqlite3 -readonly -separator $'\t' "$db" "select project_id, workspace_root,
    json_object('id', project_id, 'title', title, 'root', workspace_root)
  from projection_projects where deleted_at is null and archived_at is null" > "$out/projects" || exit 1

[ -s "$out/projects" ] || exit 0

one() {
  IFS=$'\t' read -r id root json <<< "$1"
  file=$(mktemp "$out/p.XXXXXX")
  {
    printf '\036%s\n' "$json"
    git -C "$root" config --get-regexp '^remote\..*\.url$' 2>/dev/null | awk '{printf "%s ", $2}'
    echo
    "$T3" thread list --project "$id" --json
  } > "$file" 2> "$file.err" || { cat "$file.err" >&2; rm -f "$file"; touch "$out/failed"; }
}
export -f one
tr '\n' '\0' < "$out/projects" | xargs -0 -P 6 -n 1 bash -c 'one "$1"' _
cat "$out"/p.?????? 2>/dev/null
[ ! -e "$out/failed" ]
