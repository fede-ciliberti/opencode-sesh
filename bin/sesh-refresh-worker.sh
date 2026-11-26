#!/usr/bin/env bash
# A short-lived worker owned by one picker.  It serializes expensive refreshes;
# fzf only ever asks the list script to render the last published snapshot.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The list script can be overridden for reuse; default is the opencode list.
LIST="${SESH_LIST:-$SCRIPT_DIR/sesh-list.sh}"
JQ_BIN=${SESH_JQ:-jq}
STATE_DIR=''
MODE=${1:-}
[ "$#" -gt 0 ] && shift
SCOPE=''
LIMIT=60
TARGET=''
TIMEOUT=12
SELECTED_ID=''

usage() { echo "usage: ${0##*/} init|worker|render|request|wait --state-dir DIR [options]" >&2; exit 2; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --state-dir) [ "$#" -ge 2 ] || usage; STATE_DIR=$2; shift ;;
    --scope) [ "$#" -ge 2 ] || usage; SCOPE=$2; shift ;;
    --limit) [ "$#" -ge 2 ] || usage; LIMIT=$2; shift ;;
    --query) [ "$#" -ge 2 ] || usage; QUERY=$2; shift ;;
    --selected-id) [ "$#" -ge 2 ] || usage; SELECTED_ID=$2; shift ;;
    --target) [ "$#" -ge 2 ] || usage; TARGET=$2; shift ;;
    --timeout) [ "$#" -ge 2 ] || usage; TIMEOUT=$2; shift ;;
    *) usage ;;
  esac
  shift
done
[ -n "$STATE_DIR" ] || usage
case "$LIMIT" in ''|*[!0-9]*) usage;; esac

atomic_text() {
  local dest=$1 contents=$2 tmp
  tmp=$(mktemp "$STATE_DIR/.worker.XXXXXX") || return 1
  printf '%s\n' "$contents" > "$tmp"
  mv -f "$tmp" "$dest"
}
request_number() { [ -f "$STATE_DIR/worker-request" ] && cat "$STATE_DIR/worker-request" 2>/dev/null || printf '0\n'; }

case "$MODE" in
  init)
    mkdir -p "$STATE_DIR"
    # Settings exist before the first concurrent cache render.
    settings=$("$JQ_BIN" -cn --arg scope "$SCOPE" --argjson limit "$LIMIT" '{scope:$scope,limit:$limit}')
    atomic_text "$STATE_DIR/settings.json" "$settings"
    atomic_text "$STATE_DIR/worker-request" 1
    atomic_text "$STATE_DIR/worker-complete" 0
    ;;
  render)
    "$LIST" --state-dir "$STATE_DIR" --query "${QUERY:-}" --selected-id "$SELECTED_ID"
    # An empty, first snapshot should not look like a broken picker.
    if [ ! -f "$STATE_DIR/status" ] && [ -f "$STATE_DIR/worker.pid" ]; then
      printf '\t\tunknown\tLoading sessions…\t\tnotice:loading\n'
    fi
    ;;
  request)
    current=$(request_number)
    case "$current" in ''|*[!0-9]*) current=0;; esac
    current=$((current + 1))
    atomic_text "$STATE_DIR/worker-request" "$current"
    printf '%s\n' "$current"
    ;;
  wait)
    case "$TARGET" in ''|*[!0-9]*) usage;; esac
    case "$TIMEOUT" in ''|*[!0-9]*) usage;; esac
    deadline=$((SECONDS + TIMEOUT))
    while [ "$SECONDS" -lt "$deadline" ]; do
      complete=$(cat "$STATE_DIR/worker-complete" 2>/dev/null || printf 0)
      case "$complete" in ''|*[!0-9]*) complete=0;; esac
      if [ "$complete" -ge "$TARGET" ]; then
        case "$(cat "$STATE_DIR/status" 2>/dev/null || true)" in
          fresh|'stale: transcript extraction incomplete; refresh to retry') ;;
          *) exit 1 ;;
        esac
        exit 0
      fi
      worker=$(cat "$STATE_DIR/worker.pid" 2>/dev/null || true)
      case "$worker" in ''|*[!0-9]*) exit 1;; esac
      kill -0 "$worker" 2>/dev/null || exit 1
      sleep 1
    done
    exit 1
    ;;
  worker)
    # Monitor mode gives each background scan its own process group, so cleanup
    # can terminate exactly the list process and its foreground children.  It is
    # enabled only across that fork: while job control is on, Bash hands the
    # controlling terminal to every foreground child's new process group and
    # never hands it back, which would take the terminal away from the picker's
    # fzf and kill it as soon as this worker ran its next ordinary command.
    scan_pid=''; sleep_pid=''
    cleanup() {
      # Only signal and reap children started by this worker; never search for
      # processes by name or touch another picker's state directory.
      if [ -n "$scan_pid" ]; then kill -TERM -- "-$scan_pid" 2>/dev/null || kill -TERM "$scan_pid" 2>/dev/null || true; wait "$scan_pid" 2>/dev/null || true; fi
      if [ -n "$sleep_pid" ]; then kill -TERM "$sleep_pid" 2>/dev/null || true; wait "$sleep_pid" 2>/dev/null || true; fi
      rm -f "$STATE_DIR/worker-scan.pid" "$STATE_DIR/worker-sleep.pid" "$STATE_DIR/worker.pid"
    }
    trap cleanup EXIT
    trap 'exit 130' HUP INT TERM
    atomic_text "$STATE_DIR/worker.pid" "$$"
    # Requests are served immediately; the database file is revalidated only
    # when it actually changed, at most once every REVALIDATE_SECONDS. A busy
    # second terminal must not turn an idle picker into a poller.
    REVALIDATE_SECONDS=10
    last_scan=0
    last_sig=''
    db_path=''
    if [ -n "${SESH_DB:-}" ]; then
      db_path=$SESH_DB
    else
      db_path="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db"
      if [ ! -f "$db_path" ]; then
        db_path=$("${SESH_OPENCODE:-opencode}" debug paths 2>/dev/null | awk '$1 == "db" { sub(/^db[ \t]+/, ""); print; exit }' || true)
      fi
    fi
    file_signature() {
      [ -n "$1" ] && [ -f "$1" ] || return 0
      stat -c '%y:%s' "$1" 2>/dev/null || stat -f '%Fm:%z' "$1" 2>/dev/null || true
    }
    while :; do
      serving=$(request_number)
      case "$serving" in ''|*[!0-9]*) serving=0;; esac
      complete=$(cat "$STATE_DIR/worker-complete" 2>/dev/null || printf 0)
      case "$complete" in ''|*[!0-9]*) complete=0;; esac
      now=$SECONDS
      sig=$(file_signature "$db_path")
      scan=0
      if [ "$serving" -gt "$complete" ]; then
        scan=1
      elif [ -n "$sig" ] && [ "$sig" != "$last_sig" ] && [ $((now - last_scan)) -ge "$REVALIDATE_SECONDS" ]; then
        scan=1
      fi
      if [ "$scan" = 1 ]; then
        # Capture the request before the scan. A request arriving during it is
        # deliberately served by the next scan, never mistaken for this one.
        serving=$(request_number)
        case "$serving" in ''|*[!0-9]*) serving=0;; esac
        last_sig=$sig
        last_scan=$now
        set -m
        # The scan reports its outcome through $STATE_DIR/status, which the picker
        # header shows; its stderr would land on the terminal mid-interaction. A
        # deferred scan (another action, such as the Ctrl-G scope toggle, holds the
        # refresh lock) is expected and retried, not something to show the user.
        "$LIST" --refresh --wait-lock 3 --state-dir "$STATE_DIR" >/dev/null 2>&1 &
        scan_pid=$!
        set +m
        atomic_text "$STATE_DIR/worker-scan.pid" "$scan_pid"
        scan_rc=0
        wait "$scan_pid" || scan_rc=$?
        if [ "$scan_rc" = 0 ]; then
          atomic_text "$STATE_DIR/worker-complete" "$serving"
        else
          # Nothing was published, so no waiting dispatcher can be satisfied by a
          # later scan either: answer every outstanding request now.  Discredit the
          # previous "fresh" marker FIRST -- a reader that sees the advanced
          # counter must never still see the old status -- and only release the
          # counter once that stale marker is actually on disk.
          if [ "$scan_rc" = 75 ]; then
            scan_status='stale: refresh deferred; another action holds the refresh lock'
          else
            scan_status='stale: refresh worker scan failed'
          fi
          answered=$(request_number)
          case "$answered" in ''|*[!0-9]*) answered=$serving;; esac
          [ "$answered" -ge "$serving" ] || answered=$serving
          if atomic_text "$STATE_DIR/status" "$scan_status"; then
            atomic_text "$STATE_DIR/worker-complete" "$answered"
          fi
        fi
        scan_pid=''
        rm -f "$STATE_DIR/worker-scan.pid"
        continue
      fi
      sleep 1 &
      sleep_pid=$!
      atomic_text "$STATE_DIR/worker-sleep.pid" "$sleep_pid"
      wait "$sleep_pid" || true
      sleep_pid=''
      rm -f "$STATE_DIR/worker-sleep.pid"
    done
    ;;
  *) usage ;;
esac
