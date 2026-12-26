#!/usr/bin/env bash
# T3 Code action: opens the review of this thread's pull requests in Rex and
# brings it up in the Rex app, also from a machine that app is connected to.
# REVIEWR_REX_CLIENT names the app when several are connected.
set -euo pipefail
thread="${1:-${T3CODE_THREAD_ID:-}}"
[ -n "$thread" ] || { echo "open.sh: no thread; run it as a T3 Code action" >&2; exit 2; }
rex=$(command -v rex || echo "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")
[ -x "$rex" ] || { echo "open.sh: rex not found" >&2; exit 1; }
case "$thread" in *[!A-Za-z0-9:._-]*) echo "open.sh: not a thread id: $thread" >&2; exit 2 ;; esac

nvim=(nvim --cmd 'lua vim.g.reviewr_standalone = true' -c "ReviewrThreads $thread")
# One session for every review: Rex keeps a session whose last tab closed.
created=$("$rex" window new -s t3-reviews -c "$PWD" --json -- "${nvim[@]}" 2>/dev/null) ||
  created=$("$rex" new t3-reviews -c "$PWD" --json -- "${nvim[@]}")
field() { printf '%s' "$1" | grep -o "\"$2\": *\"[^\"]*\"" | head -n 1 | cut -d'"' -f4 || true; }
# `window new` answers without the session's id, which session.select needs
session=$(field "$("$rex" session inspect t3-reviews --json)" session_id)
window=$(field "$created" window_id)
[ -n "$session" ] || { echo "open.sh: rex did not open a session" >&2; exit 1; }
"$rex" ${REVIEWR_REX_CLIENT:+-C "$REVIEWR_REX_CLIENT"} "do" session.select \
  session_id="$session" ${window:+window_id="$window"}
[ "$(uname)" != Darwin ] || open -a Rex
