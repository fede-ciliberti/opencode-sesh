#!/usr/bin/env bash
# Build and render a picker-local opencode session snapshot.
# Source of truth is the opencode SQLite database: no transcript files to
# walk, no live-agent poller to consult. Only --refresh publishes
# snapshot.jsonl; readers only render it.
# TSV: agentId, sessionId, liveState, display, cwd, trackingId.
# Every row, including headers/notices, requires a unique nonempty trackingId.
set -euo pipefail
umask 077
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

LIMIT=0
LIMIT_SET=0
SCOPE_SET=0
REFRESH=0
HEADER=0
WAIT_LOCK=0
TOGGLE_SCOPE=0
INCLUDE_ARCHIVED=0
ARCHIVED_SET=0
SEED=0
POLL=0
VARIANT=''
STATE_DIR=''
QUERY=''
SELECTED_ID=''
SCOPE_CWD=''
usage() { echo "usage: ${0##*/} [--refresh] [--header] [--seed --variant KEY] [--poll] [--wait-lock SECONDS] --state-dir DIR [--cwd] [--limit N] [--archived] [--toggle-scope] [--query TEXT]" >&2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --wait-lock|--state-dir|--limit|--query|--selected-id|--variant)
      [ "$#" -ge 2 ] || { echo "$1 requires an argument" >&2; exit 2; } ;;
  esac
  case "$1" in
    --refresh) REFRESH=1 ;;
    --header) HEADER=1 ;;
    --wait-lock) WAIT_LOCK=${2:-}; shift ;;
    --state-dir) STATE_DIR=${2:-}; shift ;;
    --cwd) SCOPE_CWD=$PWD; SCOPE_SET=1 ;;
    --limit) LIMIT=${2:-}; LIMIT_SET=1; shift ;;
    --archived) INCLUDE_ARCHIVED=1; ARCHIVED_SET=1 ;;
    --toggle-scope) TOGGLE_SCOPE=1 ;;
    --query) QUERY=${2:-}; shift ;;
    --selected-id) SELECTED_ID=${2:-}; shift ;;
    --selected-id=*) SELECTED_ID=${1#--selected-id=} ;;
    --seed) SEED=1 ;;
    --poll) POLL=1 ;;
    --variant) VARIANT=${2:-}; shift ;;
    --help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
  shift
done
case "$LIMIT" in ''|*[!0-9]*) echo "--limit must be a non-negative integer" >&2; exit 2;; esac
case "$WAIT_LOCK" in ''|*[!0-9]*) echo "--wait-lock must be a non-negative integer" >&2; exit 2;; esac
[ -n "$STATE_DIR" ] || { usage; exit 2; }

SNAPSHOT="$STATE_DIR/snapshot.jsonl"
STATUS="$STATE_DIR/status"
LOCK="$STATE_DIR/refresh.lock"
SETTINGS="$STATE_DIR/settings.json"
JQ_BIN=${SESH_JQ:-jq}
OPENCODE_BIN=${SESH_OPENCODE:-opencode}
CACHE_DIR=${SESH_CACHE_DIR:-"${XDG_CACHE_HOME:-"$HOME/.cache"}/sesh"}
EXTRACTIONS="$CACHE_DIR/extractions"
INDEX_DIR="$CACHE_DIR/index"

# The picker shows ALL sessions across every directory by default; --cwd (or
# the Ctrl-G toggle) narrows to one. Scope and limit apply at assembly time,
# so metadata always covers the whole database and cache pruning is safe.
SCOPE_CWD_SETTING=''
if [ -f "$SETTINGS" ]; then
  "$JQ_BIN" -e '
    type == "object" and (.scope | type) == "string"
    and (.limit | type) == "number" and .limit >= 0 and .limit == (.limit | floor)
    and ((.archived // 0) == 0 or .archived == 1)
    and ((.cwd // "") | type) == "string"
  ' "$SETTINGS" >/dev/null 2>&1 || { echo 'sesh: invalid settings' >&2; exit 2; }
  [ "$LIMIT_SET" = 1 ] || LIMIT=$("$JQ_BIN" -r '.limit' "$SETTINGS")
  [ "$SCOPE_SET" = 1 ] || SCOPE_CWD=$("$JQ_BIN" -r '.scope' "$SETTINGS")
  [ "$ARCHIVED_SET" = 1 ] || INCLUDE_ARCHIVED=$("$JQ_BIN" -r '.archived // 0' "$SETTINGS" 2>/dev/null || printf '0')
  SCOPE_CWD_SETTING=$("$JQ_BIN" -r '.cwd // ""' "$SETTINGS" 2>/dev/null || true)
fi
[ "$SCOPE_SET" = 1 ] || [ -n "$SCOPE_CWD_SETTING" ] || SCOPE_CWD_SETTING=$PWD
# An explicit --cwd both scopes and remembers the directory, so a later
# scope toggle can return to it. A toggle back to global leaves it intact.
if [ "$SCOPE_SET" = 1 ] && [ -n "$SCOPE_CWD" ] && [ "$TOGGLE_SCOPE" = 0 ]; then SCOPE_CWD_SETTING=$SCOPE_CWD; fi

if [ "$TOGGLE_SCOPE" = 1 ]; then
  if [ -n "$SCOPE_CWD" ]; then SCOPE_CWD=''; else SCOPE_CWD=$SCOPE_CWD_SETTING; fi
  SCOPE_SET=1
fi

GREEN=$'\033[32m'; CYAN=$'\033[36m'; GRAY=$'\033[90m'; MAGENTA=$'\033[35m'; RED=$'\033[31m'; BOLD=$'\033[1m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'

resolve_db() {
  if [ -n "${SESH_DB:-}" ]; then printf '%s\n' "$SESH_DB"; return 0; fi
  local default="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db" from_cli=''
  if [ -f "$default" ]; then printf '%s\n' "$default"; return 0; fi
  if command -v "$OPENCODE_BIN" >/dev/null 2>&1; then
    from_cli=$("$OPENCODE_BIN" debug paths 2>/dev/null | awk '$1 == "db" { sub(/^db[ \t]+/, ""); print; exit }' || true)
  fi
  if [ -n "$from_cli" ] && [ -f "$from_cli" ]; then printf '%s\n' "$from_cli"; return 0; fi
  return 1
}

SQLITE_BIN=''
if [ -n "${SESH_SQLITE:-}" ]; then
  SQLITE_BIN=$SESH_SQLITE
elif command -v sqlite3 >/dev/null 2>&1; then
  SQLITE_BIN=sqlite3
fi

db_json() { "$SQLITE_BIN" -json -readonly "$DB_PATH" "$1"; }

valid_session_id() { [[ "$1" =~ ^ses_[A-Za-z0-9]+$ ]]; }

atomic_text() {
  local dest=$1 contents=$2 tmp
  tmp=$(mktemp "$STATE_DIR/.tmp.XXXXXX") || return 1
  printf '%s\n' "$contents" > "$tmp"
  mv -f "$tmp" "$dest"
}
set_status() { atomic_text "$STATUS" "$1"; }

# One-line fzf --header: the effective scope, how many sessions the snapshot
# holds and whether it is fresh. Reads published state only, so it stays cheap
# enough to run on fzf's 3s poll without touching the database.
header() {
  local state='' count=0 scope='all dirs' line=''
  [ -f "$STATUS" ] && state=$(cat "$STATUS" 2>/dev/null || true)
  if [ -f "$SNAPSHOT" ]; then
    count=$(wc -l < "$SNAPSHOT" 2>/dev/null || printf '0')
    count=${count//[!0-9]/}
    [ -n "$count" ] || count=0
  fi
  if [ -n "$SCOPE_CWD" ]; then
    case "$SCOPE_CWD" in
      "$HOME") scope='~' ;;
      "$HOME"/*) scope="~${SCOPE_CWD#"$HOME"}" ;;
      *) scope=$SCOPE_CWD ;;
    esac
  fi
  line="${CYAN}${scope}${RESET}  ${GRAY}·${RESET}  ${GRAY}${count} sessions${RESET}"
  [ "$INCLUDE_ARCHIVED" = 1 ] && line="${line}  ${GRAY}·${RESET}  ${YELLOW}archived shown${RESET}"
  [ -n "$state" ] && [ "$state" != fresh ] && line="${line}  ${GRAY}·${RESET}  ${YELLOW}${state}${RESET}"
  printf '%s' "$line"
}

render() {
  local state='' notice=''
  [ -f "$STATUS" ] && state=$(cat "$STATUS" 2>/dev/null || true)
  # A non-actionable selection (a directory header, a stale notice) leaves a
  # one-shot message here so the reopened picker explains itself instead of
  # repainting the same list as if the key had been ignored.
  if [ -f "$STATE_DIR/action-notice" ]; then
    notice=$(cat "$STATE_DIR/action-notice" 2>/dev/null || true)
    rm -f "$STATE_DIR/action-notice" 2>/dev/null || true
  fi
  if [ ! -f "$SNAPSHOT" ]; then
    [ -n "$notice" ] && printf '\t\tunknown\t%s%s%s\t\tnotice:action\n' "$YELLOW" "$notice" "$RESET"
    [ -n "$state" ] && [ "$state" != fresh ] && printf '\t\tunknown\t%s%s%s\t\tnotice:live-state\n' "$YELLOW" "$state" "$RESET"
    return 0
  fi
  {
    [ -n "$notice" ] && printf '\t\tunknown\t%s%s%s\t\tnotice:action\n' "$YELLOW" "$notice" "$RESET"
    [ -n "$state" ] && [ "$state" != fresh ] && printf '\t\tunknown\t%s%s%s\t\tnotice:live-state\n' "$YELLOW" "$state" "$RESET"
    "$JQ_BIN" -sr --argjson pins "$("${BASH_SOURCE[0]%/*}/sesh-pins.sh" read)" --arg green "$GREEN" --arg cyan "$CYAN" --arg gray "$GRAY" --arg magenta "$MAGENTA" --arg red "$RED" --arg bold "$BOLD" --arg yellow "$YELLOW" --arg reset "$RESET" --arg query "$QUERY" --arg home "$HOME" --arg cwd "$PWD" --arg selected "$SELECTED_ID" '
      def ago($epoch):
        ((now - ($epoch | tonumber)) | floor) as $s
        | if $s < 60 then "now" elif $s < 3600 then "\($s / 60 | floor)m" elif $s < 86400 then "\($s / 3600 | floor)h" else "\($s / 86400 | floor)d" end;
      def homepath:
        . as $p | if $p == "" then "?" elif $p == $home then "~" elif ($home != "" and startswith($home + "/")) then "~" + .[($home|length):] else . end;
      # Non-actionable rows: an empty field 2 makes Enter/Ctrl-F/Ctrl-X no-ops,
      # and the unique id keeps fzf from falling back to a neighbouring session.
      def notice_row($msg; $id): (["", "", "unknown", ($yellow + $msg + $reset), "", $id] | @tsv);
      # Preserve a vanished selection so the picker keeps its identity instead
      # of jumping to a different session; keep it until the user moves away.
      (if ($selected | test("^ses_[A-Za-z0-9]+$")) and (any(.sessionId == $selected) | not)
       then notice_row("Selected session is no longer available; choose another session"; $selected)
       else empty end),
      # An empty result set must say so: with the info line hidden and an empty
      # preview, a filtered-to-nothing list is otherwise an indistinguishable
      # blank screen.
      (($query | ascii_downcase) as $q
      | [.[] | select($q == "" or (.searchText | contains($q)))] as $matched
      | (if ($matched | length) == 0
         then notice_row(if $q == "" then "No sessions in this store" else "No sessions match \"" + $query + "\"" end; "notice:no-match")
         else empty end),
        ($matched
       | group_by(.cwd)
       # Search relevance, not just recency: a title hit outranks a
       # transcript-only hit, and the current project rises while a query is
       # active. Both are query-gated so the idle list keeps pure pin+recency
       # ordering (the scope toggle, not this, is what narrows the list).
       | map({cwd: .[0].cwd, updated: (map(.updatedEpoch) | max),
              pinDirectory: (.[0].cwd as $dir | $pins.directories | index($dir) != null),
              pinSession: (any(.[]; .sessionId as $id | $pins.sessions | index($id) != null)),
              current: (($q != "") and (.[0].cwd == $cwd)),
              titleHit: (($q != "") and any(.[]; (.title | ascii_downcase | contains($q)))),
              items: (sort_by([(.sessionId as $id | $pins.sessions | index($id) != null),
                               (if $q != "" then (.title | ascii_downcase | contains($q)) else false end),
                               .updatedEpoch]) | reverse)})
       | sort_by([.pinDirectory, .pinSession, .current, .titleHit, .updated]) | reverse
       | .[] as $g
       | (["", "", "unknown", ($magenta + (if $g.pinDirectory then "★ " else "" end) + ($g.cwd | homepath | gsub("[\u0000-\u001f\u007f-\u009f]";" ")) + $reset), $g.cwd, ("hdr:" + $g.cwd)] | @tsv),
        ($g.items | to_entries[] | .key as $i | .value as $s
         # Archived rows are opt-in and need to look like it; nothing else about
         # a row is knowable here (live agent state is not exposed by opencode).
         | (if $s.archived == 1 then $yellow else $gray end) as $c
         | ($gray + (if $i == (($g.items|length)-1) then "└" else "├" end) + $reset) as $branch
          | [$s.agentId, $s.sessionId, $s.liveState, ($branch + " " + $c + (if ($s.sessionId as $id | $pins.sessions | index($id)) != null then "★ " else "" end) + ($s.title | gsub("[\u0000-\u001f\u007f-\u009f]";" ")) + (if $s.archived == 1 then " · archived" else "" end) + $reset + "  " + $gray + ago($s.updatedEpoch) + $reset), $s.cwd, $s.sessionId] | @tsv)))
    ' "$SNAPSHOT"
  } || printf '\t\tunknown\t%sSnapshot rendering failed; retry refresh%s\t\tnotice:render-error\n' "$YELLOW" "$RESET"
}

release_lock() { rm -f "$LOCK/pid" 2>/dev/null || true; rmdir "$LOCK" 2>/dev/null || true; }
acquire_lock() {
  if mkdir "$LOCK" 2>/dev/null; then printf '%s\n' "$$" > "$LOCK/pid"; return 0; fi
  # Only the owner removes a lock; stale reclamation can race a new owner.
  return 1
}

lock_error() { printf 'sesh: refresh lock is busy: %s; if it persists, stop all sesh pickers before removing this lock directory\n' "$LOCK" >&2; }

acquire_lock_wait() {
  local remaining=$WAIT_LOCK
  while ! acquire_lock; do
    [ "$remaining" -gt 0 ] || { lock_error; return 75; }
    sleep 1
    remaining=$((remaining - 1))
  done
}

private_dir() {
  # These are dedicated sesh directories, never the shared XDG parent. Refuse
  # symlinks/foreign ownership rather than changing permissions on their target.
  [ ! -L "$1" ] || { echo "sesh: private directory is a symlink: $1" >&2; return 1; }
  mkdir -p "$1"
  [ -O "$1" ] || { echo "sesh: private directory is not owned by this user: $1" >&2; return 1; }
  chmod 700 "$1"
}

refresh() {
  private_dir "$STATE_DIR"
  private_dir "$CACHE_DIR"
  private_dir "$EXTRACTIONS"
  private_dir "$INDEX_DIR"
  # Migrate warm caches too, including temporary files left by older versions.
  # Do not follow symlinks or chmod unrelated files outside our extraction store.
  # SIGKILL orphans stay: the cache is shared, but refresh locks are picker-local,
  # so removing unowned temp files could interrupt another picker's writer.
  find "$EXTRACTIONS" -maxdepth 1 -type f -user "$(id -u)" \( -name 'ses_*.json' -o -name 'ses_*.json.tmp' -o -name 'ses_*.json.??????' \) -exec chmod 600 {} +
  if [ "${SESH_LOCK_HELD:-}" != "$STATE_DIR" ]; then
    if [ "$WAIT_LOCK" -gt 0 ]; then acquire_lock_wait || return $?; else acquire_lock || { lock_error; return 75; }; fi
  fi
  if [ "${SESH_LOCK_HELD:-}" = "$STATE_DIR" ]; then
    trap 'true' EXIT
  else
    trap 'release_lock' EXIT
  fi
  trap 'exit 130' HUP INT TERM
  # Persist the effective scope (after any toggle) so renders and workers agree.
  if [ "$SCOPE_SET" = 1 ] || [ ! -f "$SETTINGS" ]; then
    atomic_text "$SETTINGS" "$("$JQ_BIN" -cn --arg scope "$SCOPE_CWD" --argjson limit "$LIMIT" --arg cwd "$SCOPE_CWD_SETTING" --argjson archived "$INCLUDE_ARCHIVED" '{scope:$scope,limit:$limit,cwd:$cwd,archived:$archived}')"
  fi
  DB_PATH=$(resolve_db) || {
    if [ -f "$SNAPSHOT" ]; then set_status 'stale: opencode database is unavailable; showing last good snapshot'; else set_status 'unavailable: opencode database is unavailable'; fi
    return 1
  }
  [ -f "$DB_PATH" ] || {
    if [ -f "$SNAPSHOT" ]; then set_status 'stale: opencode database is unavailable; showing last good snapshot'; else set_status 'unavailable: opencode database is unavailable'; fi
    return 1
  }
  if [ -z "$SQLITE_BIN" ]; then
    if [ -f "$SNAPSHOT" ]; then set_status 'stale: sqlite3 is not available; showing last good snapshot'; else set_status 'unavailable: sqlite3 is not available'; fi
    return 1
  fi
  # The incremental builder owns the cache manifest, the delta extraction and the
  # persisted snapshot; this function owns locking, settings and the status file.
  local status=''
  status=$(SESH_JQ="$JQ_BIN" SESH_SQLITE="$SQLITE_BIN" bash "$SCRIPT_DIR/sesh-index.sh" refresh \
    --db "$DB_PATH" --state "$STATE_DIR" --cache "$CACHE_DIR" \
    --scope "$SCOPE_CWD" --limit "$LIMIT" --archived "$INCLUDE_ARCHIVED" 2>/dev/null) || true
  case "$status" in
    fresh|stale:*) set_status "$status" ;;
    *) set_status 'stale: snapshot construction failed; showing last good snapshot'; return 1 ;;
  esac
}

# Seed this picker with the last good snapshot for its variant so the list is
# on screen immediately; the worker then validates it in the background.
if [ "$SEED" = 1 ]; then
  [ -n "$VARIANT" ] || { echo '--seed requires --variant KEY' >&2; exit 2; }
  cached="$INDEX_DIR/snapshot.$VARIANT.jsonl"
  if [ -f "$cached" ]; then
    [ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR"
    if [ -f "$SNAPSHOT" ] && [ "$SNAPSHOT" -ef "$cached" ]; then :; else
      if ! ln -f "$cached" "$SNAPSHOT" 2>/dev/null; then
        seed_tmp=$(mktemp "$STATE_DIR/.snap.XXXXXX") && cp -f "$cached" "$seed_tmp" && mv -f "$seed_tmp" "$SNAPSHOT"
      fi
    fi
    atomic_text "$STATUS" 'checking'
    : > "$STATE_DIR/seeded"
  fi
  exit 0
fi

# fzf poll: emit a reload only when the published snapshot actually changed, so
# an idle picker neither re-renders nor re-parses anything.
if [ "$POLL" = 1 ]; then
  poll_key='none'
  if [ -f "$SNAPSHOT" ]; then
    poll_key=$(stat -c '%y' "$SNAPSHOT" 2>/dev/null || stat -f '%Fm' "$SNAPSHOT" 2>/dev/null || printf none)
  fi
  seen=$(cat "$STATE_DIR/poll-seen" 2>/dev/null || true)
  if [ "$poll_key" != "$seen" ]; then
    atomic_text "$STATE_DIR/poll-seen" "$poll_key"
    selected=''
    case "$SELECTED_ID" in ses_[A-Za-z0-9]*) selected=" --selected-id $(printf '%q' "$SELECTED_ID")" ;; esac
    printf 'reload-sync(exec %q render --state-dir %q --query "$FZF_QUERY"%s)\n' "$SCRIPT_DIR/sesh-refresh-worker.sh" "$STATE_DIR" "$selected"
  fi
  exit 0
fi

if [ "$HEADER" = 1 ]; then header; exit 0; fi
if [ "$REFRESH" = 1 ] || [ "$TOGGLE_SCOPE" = 1 ]; then refresh; fi
render
