#!/usr/bin/env bash
# Incremental snapshot builder for the terminal picker.
#
# The extraction cache (one JSON per session) is the fulltext store. A manifest
# records the validation triple (updated/parts/max) each file was built from, so
# a refresh only re-extracts sessions whose triple changed and patches the
# persisted snapshot instead of slurping and re-assembling every cache file.
#
# Layout under the cache directory:
#   extractions/ses_*.json          per-session records (shared with the TUI)
#   index/manifest.jsonl            id + validation triple per cache file
#   index/snapshot.<key>.jsonl      last good snapshot for a variant
#   index/snapshot.<key>.ids        the session ids that snapshot holds
#   index/witness.<key>             cheap DB fingerprint that snapshot was built from
#
# The caller (sesh-list.sh) owns locking, settings and status publication. This
# script prints the status line to publish and exits 0 when it published a
# snapshot, non-zero when it could not.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JQ_BIN=${SESH_JQ:-jq}
SQLITE_BIN=${SESH_SQLITE:-sqlite3}
SNAPSHOT_VERSION=1

DB_PATH=''
STATE_DIR=''
CACHE_DIR=''
SCOPE=''
LIMIT=''
ARCHIVED=0

usage() {
  echo "usage: ${0##*/} refresh --db PATH --state DIR --cache DIR [--scope DIR] [--limit N] [--archived 0|1]" >&2
  exit 2
}

MODE=${1:-}
[ "$#" -gt 0 ] && shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --db) [ "$#" -ge 2 ] || usage; DB_PATH=$2; shift ;;
    --state) [ "$#" -ge 2 ] || usage; STATE_DIR=$2; shift ;;
    --cache) [ "$#" -ge 2 ] || usage; CACHE_DIR=$2; shift ;;
    --scope) [ "$#" -ge 2 ] || usage; SCOPE=$2; shift ;;
    --limit) [ "$#" -ge 2 ] || usage; LIMIT=$2; shift ;;
    --archived) [ "$#" -ge 2 ] || usage; ARCHIVED=$2; shift ;;
    *) usage ;;
  esac
  shift
done
[ "$MODE" = refresh ] || usage
[ -n "$DB_PATH" ] && [ -n "$STATE_DIR" ] && [ -n "$CACHE_DIR" ] || usage
case "$LIMIT" in ''|*[!0-9]*) usage ;; esac
case "$ARCHIVED" in 0|1) ;; *) usage ;; esac

EXTRACTIONS="$CACHE_DIR/extractions"
INDEX_DIR="$CACHE_DIR/index"
SNAPSHOT="$STATE_DIR/snapshot.jsonl"

ensure_private() {
  [ ! -L "$1" ] || { echo "stale: cache directory is a symlink; showing last good snapshot"; return 1; }
  mkdir -p "$1"
  [ -O "$1" ] || { echo "stale: cache directory is not owned by this user; showing last good snapshot"; return 1; }
  chmod 700 "$1"
}
ensure_private "$EXTRACTIONS" || exit 1
ensure_private "$INDEX_DIR" || exit 1

# A variant is the assembly parameters that shape a snapshot. Only the default
# universe is persisted: --limit slices after sorting, so a patched limited
# snapshot could lose ordering, and --archived changes the whole universe.
variant_key=$(printf '%s|%s|%s' "$SCOPE" "$LIMIT" "$ARCHIVED" | cksum | awk '{print $1}')
persist=0
[ "$LIMIT" = 0 ] && [ "$ARCHIVED" = 0 ] && persist=1
snapshot_cache="$INDEX_DIR/snapshot.$variant_key.jsonl"
ids_cache="$INDEX_DIR/snapshot.$variant_key.ids"
witness="$INDEX_DIR/witness.$variant_key"
MANIFEST="$INDEX_DIR/manifest.jsonl"

scratch=$(mktemp -d "$STATE_DIR/.index.XXXXXX") || { echo 'stale: snapshot construction failed; showing last good snapshot'; exit 1; }
trap 'rm -rf "$scratch"' EXIT

atomic_text() {
  local dest=$1 contents=$2 tmp
  tmp=$(mktemp "$(dirname "$dest")/.tmp.XXXXXX") || return 1
  printf '%s\n' "$contents" > "$tmp" && mv -f "$tmp" "$dest"
}

publish_cached_snapshot() {
  # Hardlink when the cache and the state dir share a filesystem; otherwise copy
  # through a temp file so a concurrent render never reads a partial snapshot.
  if [ -f "$SNAPSHOT" ] && [ "$SNAPSHOT" -ef "$snapshot_cache" ]; then return 0; fi
  if ln -f "$snapshot_cache" "$SNAPSHOT" 2>/dev/null; then return 0; fi
  local tmp
  tmp=$(mktemp "$STATE_DIR/.snap.XXXXXX") || return 1
  cp -f "$snapshot_cache" "$tmp" && mv -f "$tmp" "$SNAPSHOT"
}

db_json() { "$SQLITE_BIN" -json -readonly "$DB_PATH" "$1"; }

# --- 1. metadata -----------------------------------------------------------
sessions="$scratch/sessions.json"
if ! db_json "SELECT id, directory, title, time_created, time_updated, COALESCE(time_archived, 0) AS archived, COALESCE(parent_id, '') AS parent FROM session_v2 ORDER BY time_updated DESC;" > "$sessions" 2>/dev/null; then
  echo 'stale: opencode database query failed; showing last good snapshot'
  exit 1
fi
[ -s "$sessions" ] || printf '[]\n' > "$sessions"
"$JQ_BIN" -e 'type == "array"' "$sessions" >/dev/null 2>&1 || { echo 'stale: opencode database query failed; showing last good snapshot'; exit 1; }

session_count=$("$JQ_BIN" 'length' "$sessions")
max_updated=$("$JQ_BIN" '([.[].time_updated] | max) // 0' "$sessions")
if dbsig=$(stat -c '%s:%y' "$DB_PATH" 2>/dev/null); then :; else dbsig=$(stat -f '%z:%Fm' "$DB_PATH" 2>/dev/null || printf '?'); fi
signature="$SNAPSHOT_VERSION|$DB_PATH|$dbsig|$max_updated|$session_count"

# --- 3. manifest -----------------------------------------------------------
manifest_ok=0
if [ -s "$MANIFEST" ] && "$JQ_BIN" -s -e 'all(.[]; (.id | type) == "string")' "$MANIFEST" >/dev/null 2>&1; then
  manifest_ok=1
fi
if [ "$manifest_ok" = 0 ]; then
  # One-time migration: derive the validation triples from the cache files that
  # already exist, instead of re-extracting the whole history.
  : > "$scratch/manifest.rebuilt"
  if [ -n "$(find "$EXTRACTIONS" -maxdepth 1 -type f -name '*.json' -print -quit 2>/dev/null)" ]; then
    find "$EXTRACTIONS" -maxdepth 1 -type f -name '*.json' -print0 2>/dev/null \
      | xargs -0 "$JQ_BIN" -c 'select(.cacheSchema == 3 and (.cacheSession | type) == "string") | {id: .cacheSession, updated: (.cacheUpdated // 0), parts: (.cacheParts // 0), max: (.cacheMax // 0)}' \
      > "$scratch/manifest.rebuilt" 2>/dev/null || true
  fi
  mv -f "$scratch/manifest.rebuilt" "$MANIFEST"
fi
# Files rewritten behind the manifest's back (an older release, a manual copy)
# are re-extracted, so a corrupt record can never survive a refresh.
newer="$scratch/newer.ids"
find "$EXTRACTIONS" -maxdepth 1 -type f -name 'ses_*.json' -newer "$MANIFEST" -print 2>/dev/null \
  | sed 's#.*/##; s/\.json$//' | sort -u > "$newer" || true

# Nothing changed in the database since this variant was built: reuse it whole.
if [ "$persist" = 1 ] && [ -f "$snapshot_cache" ] && [ -f "$ids_cache" ] && [ -f "$MANIFEST" ] && [ -f "$witness" ] \
  && [ ! -s "$newer" ] \
  && [ "$(cat "$witness" 2>/dev/null || true)" = "$signature" ]; then
  publish_cached_snapshot
  echo fresh
  exit 0
fi

# --- 2. message stats ------------------------------------------------------
parts="$scratch/parts.json"
if ! db_json "SELECT session_id, COUNT(*) AS n, MAX(time_updated) AS m FROM session_message GROUP BY session_id;" > "$parts" 2>/dev/null; then
  printf '[]\n' > "$parts"
fi
"$JQ_BIN" -e 'type == "array"' "$parts" >/dev/null 2>&1 || printf '[]\n' > "$parts"

meta="$scratch/meta.json"
"$JQ_BIN" -s '
  .[0] as $s | .[1] as $p
  | ($p | map({key: .session_id, value: .}) | from_entries) as $stats
  | [$s[] | . + {partCount: ($stats[.id].n // 0), partMax: ($stats[.id].m // 0)}]
' "$sessions" "$parts" > "$meta"


# --- 4. universe and delta -------------------------------------------------
want="$scratch/want.json"
"$JQ_BIN" -c --arg scope "$SCOPE" --argjson archived "$ARCHIVED" '
  [.[] | select($archived == 1 or ((.archived | tonumber) == 0 and .parent == ""))
       | select($scope == "" or .directory == $scope)]
' "$meta" > "$want"

# Sessions whose cache no longer matches the database.
changed="$scratch/changed.json"
"$JQ_BIN" -c --slurpfile manifest "$MANIFEST" '
  ($manifest | map({key: .id, value: .}) | from_entries) as $have
  | [.[] | . as $s
     | ($have[$s.id]) as $c
     | select($c == null
              or $c.updated != $s.time_updated
              or $c.parts != $s.partCount
              or $c.max != $s.partMax)]
' "$meta" > "$changed"

changed_in_want="$scratch/changed-in-want.json"
"$JQ_BIN" -c --slurpfile want "$want" '
  ($want[0] | map({key: .id, value: true}) | from_entries) as $in
  | [ .[] | select($in[.id] == true) ]
' "$changed" > "$changed_in_want" 2>/dev/null || printf '[]\n' > "$changed_in_want"


# Delta = changed sessions inside this universe plus any cache file that was
# rewritten after the manifest was published.
to_extract="$scratch/to-extract.jsonl"
{
  "$JQ_BIN" -r '.[].id' "$changed_in_want"
  cat "$newer"
} | sort -u > "$scratch/delta.ids"
"$JQ_BIN" -nc --slurpfile want "$want" --rawfile list "$scratch/delta.ids" '
  ($want[0] | map({key: .id, value: .}) | from_entries) as $meta
  | ($list | split("\n") | map(select(length > 0))) as $ids
  | $ids[] | $meta[.] | select(. != null)
' > "$to_extract"

# --- 5. prune vanished sessions --------------------------------------------
"$JQ_BIN" -r '.id' "$MANIFEST" 2>/dev/null | sort -u > "$scratch/manifest.ids" || true
"$JQ_BIN" -r '.[].id' "$meta" | sort -u > "$scratch/db.ids"
comm -23 "$scratch/manifest.ids" "$scratch/db.ids" > "$scratch/pruned.ids" || true
# A cache file whose session vanished is an orphan even without a manifest entry.
find "$EXTRACTIONS" -maxdepth 1 -type f -name 'ses_*.json' -print 2>/dev/null \
  | sed 's#.*/##; s/\.json$//' | sort -u > "$scratch/file.ids"
comm -23 "$scratch/file.ids" "$scratch/db.ids" > "$scratch/orphan.ids" || true
sort -u "$scratch/pruned.ids" "$scratch/orphan.ids" -o "$scratch/pruned.ids" 2>/dev/null || true
if [ -s "$scratch/pruned.ids" ]; then
  while IFS= read -r id; do
    case "$id" in ses_[A-Za-z0-9]*) rm -f "$EXTRACTIONS/$id.json" ;; esac
  done < "$scratch/pruned.ids"
fi

# --- 6. extract the delta ---------------------------------------------------
extract_failed=0
: > "$scratch/parts.jsonl"
: > "$scratch/new-records.jsonl"
delta_count=$(wc -l < "$to_extract" | tr -d ' ')
if [ "$delta_count" -gt 0 ]; then
  stale_ids=()
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    stale_ids+=("$("$JQ_BIN" -r '.id' <<< "$row")")
  done < "$to_extract"

  j=0
  while [ "$j" -lt "${#stale_ids[@]}" ]; do
    chunk=''
    for ((i = j; i < j + 200 && i < ${#stale_ids[@]}; i++)); do
      chunk="${chunk:+$chunk,}'${stale_ids[$i]}'"
    done
    if ! db_json "SELECT session_id, json_object('type', 'text', 'text', json_extract(data, '\$.text')) AS data, seq, -1 AS ordinal FROM session_message WHERE session_id IN ($chunk) AND type = 'user' AND json_type(data, '\$.text') = 'text'
      UNION ALL SELECT m.session_id, c.value AS data, m.seq, CAST(c.key AS INTEGER) AS ordinal FROM session_message m, json_each(m.data, '\$.content') c WHERE m.session_id IN ($chunk) AND m.type = 'assistant' AND json_extract(c.value, '\$.type') = 'text' ORDER BY session_id, seq, ordinal;" 2>/dev/null \
      | "$JQ_BIN" -c '.[]?' >> "$scratch/parts.jsonl"; then
      extract_failed=1
      break
    fi
    j=$((j + 200))
  done

  if [ "$extract_failed" = 0 ]; then
    "$JQ_BIN" -cnr --arg extractions "$EXTRACTIONS" --slurpfile stale "$to_extract" --slurpfile parts "$scratch/parts.jsonl" '
      ($parts
       | map({sid: .session_id,
              text: ((.data | try fromjson catch null)
                     | if type == "object" and .type == "text" and (.text | type) == "string" then .text else empty end)})
       | group_by(.sid)
       | map({key: .[0].sid, value: ([.[].text] | join(" "))})
       | from_entries) as $bySid
      | $stale[]
      | select((.id | type) == "string" and (.id | test("^ses_[A-Za-z0-9]+$")))
      | . as $s
      | ($bySid[$s.id] // "") as $text
      | (if ($s.title // "") == ""
         then (($text | gsub("[\r\n]+"; " ") | if length > 70 then .[0:67] + "..." else . end) | select(length > 0) // "(untitled)")
         else $s.title end) as $title
      | {sessionId: $s.id,
         cachePath: ($extractions + "/" + $s.id + ".json"),
         record: {cacheSchema: 3, cacheSession: $s.id,
                  cacheUpdated: ($s.time_updated // 0), cacheParts: ($s.partCount // 0), cacheMax: ($s.partMax // 0),
                  sessionId: $s.id, transcriptPath: "", source: "opencode",
                  cwd: ($s.directory // ""),
                  title: ($title | gsub("[\r\n]+"; " ") | if length > 70 then .[0:67] + "..." else . end),
                  updatedEpoch: ((($s.time_updated // 0) / 1000 | floor) | if . > 0 then . else ((($s.time_created // 0) / 1000) | floor) end),
                  fulltextLower: (($title + " " + $text) | ascii_downcase)}}
      | "\(.sessionId)\n\(.cachePath)\n\(.record | tojson)"' > "$scratch/records" || extract_failed=1
  fi

  if [ "$extract_failed" = 0 ]; then
    while IFS= read -r sid && IFS= read -r cache_path && IFS= read -r record; do
      [ -n "$sid" ] || continue
      tmp=$(mktemp "$EXTRACTIONS/$sid.json.XXXXXX") || { extract_failed=1; break; }
      printf '%s\n' "$record" > "$tmp"
      mv "$tmp" "$cache_path"
      printf '%s\n' "$record" >> "$scratch/new-records.jsonl"
    done < "$scratch/records"
  fi
fi

# --- 7. manifest update -----------------------------------------------------
# Only rewrite the manifest when a cache file was created or removed.
if [ -s "$scratch/new-records.jsonl" ] || [ -s "$scratch/pruned.ids" ]; then
  if [ "$extract_failed" = 0 ]; then
    "$JQ_BIN" -cs --slurpfile meta "$meta" --slurpfile fresh "$scratch/new-records.jsonl" '
      ($meta[0] | map({key: .id, value: true}) | from_entries) as $live
      | ($fresh | map({id: .cacheSession, updated: .cacheUpdated, parts: .cacheParts, max: .cacheMax})
               | map({key: .id, value: .}) | from_entries) as $by
      | (map({key: .id, value: .}) | from_entries) as $old
      | [ ($old + $by) | to_entries[] | select($live[.key] == true) | .value ]
      | .[]
    ' "$MANIFEST" > "$scratch/manifest.next" 2>/dev/null || cp -f "$MANIFEST" "$scratch/manifest.next"
  else
    # Keep vanished ids out even when extraction failed; triples stay untouched.
    "$JQ_BIN" -cs --slurpfile meta "$meta" '
      ($meta[0] | map({key: .id, value: true}) | from_entries) as $live
      | [ .[] | select($live[.id] == true) ]
      | .[]
    ' "$MANIFEST" > "$scratch/manifest.next" 2>/dev/null || cp -f "$MANIFEST" "$scratch/manifest.next"
  fi
  mv -f "$scratch/manifest.next" "$MANIFEST"
fi

# --- 8. snapshot ------------------------------------------------------------
pins=$("$SCRIPT_DIR/sesh-pins.sh" read 2>/dev/null || printf '{"sessions":[],"directories":[]}')

rows_from_ids() { # stdin: one session id per line; stdout: snapshot rows
  local files=() id
  while IFS= read -r id; do
    case "$id" in ses_[A-Za-z0-9]*) [ -f "$EXTRACTIONS/$id.json" ] && files+=("$EXTRACTIONS/$id.json") ;; esac
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  "$JQ_BIN" -c --slurpfile meta "$meta" '
    ($meta[0] | map({key: .id, value: .}) | from_entries) as $m
    | . as $r
    | $m[$r.sessionId] as $x
    | select($x != null)
    | {sessionId: $r.sessionId, malformedRecords: 0, agentId: "", agentState: "",
       liveState: "unknown", transcriptPath: "", source: "opencode",
       archived: (if (($x.archived // 0) | tonumber) == 0 then 0 else 1 end),
       cwd: (if ($r.cwd // "") != "" then $r.cwd else $x.directory end),
       updatedEpoch: ($r.updatedEpoch // (($x.time_updated / 1000 | floor))),
       title: (if ($r.title // "") != "" then $r.title else ($x.title // "(untitled)") end),
       searchText: (($r.title // "" | ascii_downcase) + " " + ($r.fulltextLower // ""))}
  ' "${files[@]}"
}

if [ "$persist" = 1 ] && [ -f "$snapshot_cache" ] && [ -f "$ids_cache" ]; then
  # Patch: drop what left the universe or changed, append the changed ones.
  : > "$scratch/drop.ids"
  cat "$scratch/pruned.ids" >> "$scratch/drop.ids" 2>/dev/null || true
  "$JQ_BIN" -r '.[].id' "$changed_in_want" >> "$scratch/drop.ids" 2>/dev/null || true
  # Sessions that left the universe (archived, scoped out) also go away.
  "$JQ_BIN" -r '.[].id' "$want" | sort -u > "$scratch/want.ids"
  sort -u "$ids_cache" > "$scratch/old.ids"
  comm -23 "$scratch/old.ids" "$scratch/want.ids" >> "$scratch/drop.ids"
  comm -13 "$scratch/old.ids" "$scratch/want.ids" > "$scratch/enter.ids"
  sort -u "$scratch/drop.ids" -o "$scratch/drop.ids"

  # Rows to append: changed ids plus ids that just entered this universe.
  { "$JQ_BIN" -r '.[].id' "$changed_in_want" 2>/dev/null || true
    cat "$scratch/enter.ids" 2>/dev/null || true
  } | sort -u > "$scratch/add.ids"

  if [ ! -s "$scratch/drop.ids" ] && [ ! -s "$scratch/add.ids" ]; then
    # Nothing in this universe changed: keep the persisted snapshot untouched.
    snapshot_changed=0
    sort -u "$ids_cache" > "$scratch/ids.next"
  else
    snapshot_changed=1
    patched="$scratch/snapshot.patched"
    if [ -s "$scratch/drop.ids" ]; then
      args=()
      while IFS= read -r id; do
        case "$id" in ses_[A-Za-z0-9]*) args+=(-e "^\\{\"sessionId\":\"$id\"") ;; esac
      done < "$scratch/drop.ids"
      if [ "${#args[@]}" -gt 0 ]; then
        grep -v -E "${args[@]}" "$snapshot_cache" > "$patched" || true
      else
        cp -f "$snapshot_cache" "$patched"
      fi
    else
      cp -f "$snapshot_cache" "$patched"
    fi
    if [ -s "$scratch/add.ids" ]; then
      rows_from_ids < "$scratch/add.ids" >> "$patched"
    fi
    # Membership for the next patch.
    {
      grep -v -F -x -f "$scratch/drop.ids" "$ids_cache" 2>/dev/null || cat "$ids_cache"
      cat "$scratch/add.ids" 2>/dev/null || true
    } | sed '/^$/d' | sort -u > "$scratch/ids.next"
  fi
else
  # Full build for this variant: read only the cache files it needs.
  "$JQ_BIN" -r '.[].id' "$want" > "$scratch/want.ids"
  : > "$scratch/hist"
  files=()
  while IFS= read -r id; do
    case "$id" in ses_[A-Za-z0-9]*) [ -f "$EXTRACTIONS/$id.json" ] && files+=("$EXTRACTIONS/$id.json") ;; esac
  done < "$scratch/want.ids"
  if [ "${#files[@]}" -gt 0 ]; then
    cat "${files[@]}" > "$scratch/hist"
  fi
  "$JQ_BIN" -cs --slurpfile meta "$want" --argjson pins "$pins" --arg scope "$SCOPE" --argjson limit "$LIMIT" --argjson archived "$ARCHIVED" '
    . as $hist
    | ($meta[0]) as $meta
    | ($hist | map({key: .sessionId, value: .}) | from_entries) as $histById
    | [$meta[]
       | select((.id | type) == "string" and (.id | test("^ses_[A-Za-z0-9]+$")))
       | . as $m | ($histById[$m.id] // {}) as $h
       | {sessionId: $m.id, malformedRecords: 0, agentId: "", agentState: "",
          liveState: "unknown", transcriptPath: "", source: "opencode",
          archived: (if (($m.archived // 0) | tonumber) == 0 then 0 else 1 end),
          cwd: (if ($h.cwd // "") != "" then $h.cwd else $m.directory end),
          updatedEpoch: ($h.updatedEpoch // (($m.time_updated / 1000 | floor))),
          title: (if ($h.title // "") != "" then $h.title else ($m.title // "(untitled)") end)}
       | .searchText = ((.title | ascii_downcase) + " " + ($histById[.sessionId].fulltextLower // ""))]
     | sort_by([(.cwd as $dir | $pins.directories | index($dir) != null), (.sessionId as $id | $pins.sessions | index($id) != null), .updatedEpoch]) | reverse
    | (if $limit == 0 then . else .[:$limit] end)[]
  ' "$scratch/hist" > "$scratch/snapshot.built"
  cp -f "$scratch/snapshot.built" "$scratch/snapshot.patched"
  "$JQ_BIN" -r '.sessionId' "$scratch/snapshot.built" | sort -u > "$scratch/ids.next"
  snapshot_changed=1
fi

if [ "$snapshot_changed" = 1 ]; then
  mv -f "$scratch/snapshot.patched" "$SNAPSHOT"
else
  publish_cached_snapshot
fi

if [ "$persist" = 1 ]; then
  if [ "$snapshot_changed" = 1 ]; then
    snap_tmp=$(mktemp "$INDEX_DIR/.snap.XXXXXX") || snap_tmp=''
    if [ -n "$snap_tmp" ]; then cp -f "$SNAPSHOT" "$snap_tmp" && mv -f "$snap_tmp" "$snapshot_cache"; fi
    ids_tmp=$(mktemp "$INDEX_DIR/.ids.XXXXXX") || ids_tmp=''
    if [ -n "$ids_tmp" ]; then cp -f "$scratch/ids.next" "$ids_tmp" && mv -f "$ids_tmp" "$ids_cache"; fi
  fi
  atomic_text "$witness" "$signature" || true
  # Keep the index bounded: the newest few variants are enough.
  ls -t "$INDEX_DIR"/snapshot.*.jsonl 2>/dev/null | tail -n +5 | while IFS= read -r old; do
    key=$(basename "$old" .jsonl | sed 's/^snapshot\.//')
    rm -f "$old" "$INDEX_DIR/snapshot.$key.ids" "$INDEX_DIR/witness.$key"
  done
fi

if [ "$extract_failed" = 1 ]; then
  echo 'stale: transcript extraction incomplete; refresh to retry'
  exit 0
fi
echo fresh
