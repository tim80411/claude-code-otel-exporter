#!/usr/bin/env bash
# One-time migration: replace raw Standard-tier .jsonl objects under projects/
# with their .jsonl.zst counterparts. Default mode is a read-only dry-run.
#
# Usage: migrate-jsonl-to-zst.sh [--execute [--limit N]] [--force-active-uploader] [--plan-out FILE]
#
# Classes (raw Standard-tier keys under projects/ ending in .jsonl):
#   ready           K.zst already exists in the bucket
#   await-uploader  no K.zst yet, local source $HOME/.claude/K exists (new uploader will make it)
#   needs-fetch     no K.zst, no local source (this tool downloads, compresses, uploads)
# Archive-tier objects and anything outside projects/ are ignored.
set -euo pipefail

BUCKET_NAME="${BUCKET_NAME:-claude-code-jsonl}"
PREFIX="projects/"
LOCAL_ROOT="${LOCAL_ROOT:-$HOME/.claude}"
ZSTD_LEVEL="${ZSTD_LEVEL:-19}"
RATIO_PCT=17
RECENT_SECS=7200

EXECUTE=0
FORCE=0
PLAN_OUT=""
LIMIT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --execute) EXECUTE=1 ;;
    --force-active-uploader) FORCE=1 ;;
    --limit) shift; LIMIT="${1:?--limit needs a number}" ;;
    --plan-out) shift; PLAN_OUT="${1:?--plan-out needs a file}" ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$LIMIT" in ''|*[!0-9]*) echo "ERROR: --limit must be a non-negative integer" >&2; exit 2 ;; esac
if [ "$LIMIT" -gt 0 ] && [ "$EXECUTE" = 0 ]; then
  echo "ERROR: --limit only applies with --execute" >&2; exit 2
fi

# Preflight: refuse --execute while the verifier is still the unimplemented stub,
# before any oci call. The pattern is built in two pieces so this line does not
# itself contain the marker literally (bracketed parentheses).
if [ "$EXECUTE" = 1 ]; then
  stub_re='^[[:space:]]*#[[:space:]]*TODO[(]human[)][[:space:]]*$'
  if grep -Eq "$stub_re" "$0"; then
    echo "ERROR: verify_replacement is still the unimplemented stub. Implement it before using --execute. Nothing was done." >&2
    exit 2
  fi
fi

for tool in oci jq awk zstd; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool not found on PATH" >&2; exit 1; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/migrate-zst.XXXXXX")"
KEY_TMP=""
cleanup() { rm -rf -- "$WORK"; [ -z "$KEY_TMP" ] || rm -rf -- "$KEY_TMP"; }
trap cleanup EXIT

NS="$(oci os ns get | jq -r .data)"

# ── helpers (usable by verify_replacement) ─────────────────────────────────

# fetch_object <key> <dest-file>: download an object to a local file (read-only on the bucket).
fetch_object() {
  oci os object get --namespace-name "$NS" --bucket-name "$BUCKET_NAME" \
    --name "$1" --file "$2" >/dev/null
}

# remote_size <key>: print the object's size in bytes (HEAD request).
remote_size() {
  oci os object head --namespace-name "$NS" --bucket-name "$BUCKET_NAME" \
    --name "$1" | jq -r '."content-length"'
}

# make_key_tmp: create a per-key temp dir and store its path in the global KEY_TMP
# (not in a subshell, so drop_key_tmp can remove it).
make_key_tmp() {
  KEY_TMP="$(mktemp -d "$WORK/key.XXXXXX")"
}

# drop_key_tmp: remove the per-key temp dir.
drop_key_tmp() {
  [ -z "$KEY_TMP" ] || rm -rf -- "$KEY_TMP"
  KEY_TMP=""
}

# upload_object <local-file> <key>: write an object, never overwriting (--no-overwrite).
# If the put fails because the object already exists (another machine's uploader
# got there first), that counts as success; any other failure returns non-zero.
upload_object() {
  if oci os object put --namespace-name "$NS" --bucket-name "$BUCKET_NAME" \
       --name "$2" --file "$1" --no-overwrite >/dev/null 2>&1; then
    return 0
  fi
  if remote_size "$2" >/dev/null 2>&1; then
    echo "note: $2 already exists, not overwritten" >&2
    return 0
  fi
  return 1
}

# delete_object <key>: delete an object (only reachable from --execute).
delete_object() {
  oci os object delete --namespace-name "$NS" --bucket-name "$BUCKET_NAME" \
    --name "$1" --force >/dev/null
}

# verify_replacement <raw_key> <zst_key> <raw_size> <tmp_dir>
#   raw_key   bucket key of the raw .jsonl object (e.g. projects/foo/abc.jsonl)
#   zst_key   bucket key of its compressed twin (raw_key + ".zst")
#   raw_size  size in bytes of the raw object as seen in the listing
#   tmp_dir   per-key scratch directory, removed by the caller afterwards. For keys
#             this tool just fetched it already contains raw.jsonl (the raw object
#             as downloaded); for ready keys it is empty.
# Fact for the implementer: for a ready key the .zst may have been made from a
# NEWER local file than the raw object (a session that kept growing), so the
# decompressed .zst can legitimately be longer than the raw object, with the raw
# object as its prefix.
# Helpers available: fetch_object <key> <dest>, remote_size <key>, and ZSTD_LEVEL.
# Rule: return 0 only if the .zst actually in the bucket decompresses to content whose
# first <raw_size> bytes are byte-identical to the raw object (it may be longer).
# Never returns 2; every other outcome returns 1 after a one-line reason on stderr.
verify_replacement() {
  local raw_key="$1" zst_key="$2" raw_size="$3" tmp_dir="$4"
  local raw="$tmp_dir/raw.jsonl" zfetched="$tmp_dir/bucket-copy.zst" plain="$tmp_dir/bucket-copy.plain"
  local got dsize
  if [ ! -f "$raw" ] && ! fetch_object "$raw_key" "$raw"; then
    echo "verify: cannot fetch raw: $raw_key" >&2; return 1
  fi
  got=$(wc -c < "$raw" | tr -d ' ')
  if [ "$got" != "$raw_size" ]; then
    echo "verify: raw size changed since listing ($got vs $raw_size): $raw_key" >&2; return 1
  fi
  if ! fetch_object "$zst_key" "$zfetched"; then
    echo "verify: cannot fetch zst: $raw_key" >&2; return 1
  fi
  if ! zstd -q -d -f -o "$plain" -- "$zfetched" 2>/dev/null; then
    echo "verify: zst does not decompress: $raw_key" >&2; return 1
  fi
  dsize=$(wc -c < "$plain" | tr -d ' ')
  if [ "$dsize" -lt "$raw_size" ]; then
    echo "verify: decompressed shorter than raw ($dsize < $raw_size): $raw_key" >&2; return 1
  fi
  # BSD cmp -n is unreliable here, so feed cmp the first N bytes of a regular file.
  if ! head -c "$raw_size" "$plain" | cmp -s - "$raw"; then
    echo "verify: prefix mismatch: $raw_key" >&2; return 1
  fi
  return 0
}

# ── listing and classification ─────────────────────────────────────────────

LIST="$WORK/list.tsv"      # epoch \t tier \t size \t name
oci os object list --namespace-name "$NS" --bucket-name "$BUCKET_NAME" --all \
  --fields name,size,storageTier,timeModified |
  jq -r '.data[] | [((.["time-modified"] // "1970-01-01T00:00:00Z")
        | sub("\\.[0-9]+";"") | sub("\\+00:00$";"Z") | fromdateiso8601),
        .["storage-tier"], .size, .name] | @tsv' > "$LIST"

# Raw Standard keys under projects/: "ready|nozst <TAB> size <TAB> key"
STAGE1="$WORK/stage1.tsv"
awk -F'\t' -v p="$PREFIX" '
  { names[$4] = 1; rows[NR] = $0 }
  END {
    for (i = 1; i <= NR; i++) {
      split(rows[i], f, "\t")
      k = f[4]
      if (index(k, p) == 1 && k ~ /\.jsonl$/ && f[2] == "Standard")
        printf "%s\t%s\t%s\n", ((k ".zst") in names ? "ready" : "nozst"), f[3], k
    }
  }' "$LIST" > "$STAGE1"

PLAN="$WORK/plan.tsv"      # class \t size \t key
: > "$PLAN"
while IFS=$'\t' read -r st size key; do
  if [ "$st" = ready ]; then
    cls=ready
  elif [ -f "$LOCAL_ROOT/$key" ]; then
    cls=await-uploader
  else
    cls=needs-fetch
  fi
  printf '%s\t%s\t%s\n' "$cls" "$size" "$key" >> "$PLAN"
done < "$STAGE1"

[ -z "$PLAN_OUT" ] || cp "$PLAN" "$PLAN_OUT"

NOW="$(date +%s)"
RECENT="$(awk -F'\t' -v now="$NOW" -v win="$RECENT_SECS" -v p="$PREFIX" \
  'index($4,p)==1 && $4 ~ /\.jsonl$/ && ($1+0) >= now-win {n++} END {print n+0}' "$LIST")"

if [ "$EXECUTE" = 0 ]; then
  echo "== Migration plan (dry-run, nothing is written) =="
  total_n=0; total_b=0
  for cls in ready await-uploader needs-fetch; do
    read -r cnt byt <<< "$(awk -F'\t' -v c="$cls" '$1==c {n++; b+=$2} END {printf "%d %.0f", n+0, b+0}' "$PLAN")"
    printf '%-15s objects=%s bytes=%s\n' "$cls" "$cnt" "$byt"
    total_n=$((total_n + cnt)); total_b=$((total_b + byt))
  done
  printf '%-15s objects=%s bytes=%s\n' TOTAL "$total_n" "$total_b"
  printf 'Estimated bytes after compression at %s%%: %s\n' "$RATIO_PCT" "$((total_b * RATIO_PCT / 100))"
  printf 'Raw .jsonl objects under %s modified in the last 2 hours: %s\n' "$PREFIX" "$RECENT"
  if [ "$RECENT" -gt 0 ]; then
    echo "WARNING: an OLD uploader is probably still running somewhere (another Mac or a stale launchd job)."
    echo "         Deleting raw objects while an old uploader is active is pointless: it will re-upload them."
  fi
  [ -z "$PLAN_OUT" ] || echo "Plan written to: $PLAN_OUT"
  exit 0
fi

# ── --execute ──────────────────────────────────────────────────────────────

if [ "$RECENT" -gt 0 ] && [ "$FORCE" = 0 ]; then
  echo "ERROR: $RECENT raw .jsonl object(s) were modified in the last 2 hours; an old uploader is still active." >&2
  echo "       Stop it first, or pass --force-active-uploader." >&2
  exit 1
fi

DELETED=0
SKIPPED=0
PROCESSED=0

# process_verified <raw_key> <size>: uses the current KEY_TMP dir, then removes it.
process_verified() {
  local key="$1" size="$2" rc=0
  verify_replacement "$key" "$key.zst" "$size" "$KEY_TMP" || rc=$?
  drop_key_tmp
  PROCESSED=$((PROCESSED + 1))
  case "$rc" in
    0) delete_object "$key"; DELETED=$((DELETED + 1)); echo "deleted raw: $key" ;;
    2) echo "ABORT: verify_replacement is not implemented (returned 2). Nothing was deleted for this or later keys." >&2; exit 2 ;;
    *) SKIPPED=$((SKIPPED + 1)); echo "SKIP (verify returned $rc): $key" >&2 ;;
  esac
}

limit_reached() { [ "$LIMIT" -gt 0 ] && [ "$PROCESSED" -ge "$LIMIT" ]; }

TOTAL_KEYS="$(awk -F'\t' '$1=="ready" || $1=="needs-fetch" {n++} END {print n+0}' "$PLAN")"

# 1) keys that already have a .zst
while IFS=$'\t' read -r cls size key <&3; do
  [ "$cls" = ready ] || continue
  limit_reached && break
  make_key_tmp
  process_verified "$key" "$size"
done 3< "$PLAN"

# 2) needs-fetch: download raw, compress, upload K.zst, then verify (same dir, raw.jsonl kept) and delete
while IFS=$'\t' read -r cls size key <&3; do
  [ "$cls" = needs-fetch ] || continue
  limit_reached && break
  make_key_tmp
  if fetch_object "$key" "$KEY_TMP/raw.jsonl" &&
     zstd -q "-$ZSTD_LEVEL" -f -o "$KEY_TMP/raw.jsonl.zst" -- "$KEY_TMP/raw.jsonl" &&
     upload_object "$KEY_TMP/raw.jsonl.zst" "$key.zst"; then
    process_verified "$key" "$size"
  else
    PROCESSED=$((PROCESSED + 1)); SKIPPED=$((SKIPPED + 1))
    echo "SKIP (fetch/compress/upload failed): $key" >&2
    drop_key_tmp
  fi
done 3< "$PLAN"

echo "deleted=$DELETED skipped=$SKIPPED remaining=$((TOTAL_KEYS - PROCESSED))"
echo "await-uploader keys are left for the new uploader; re-run this tool after it has uploaded their .zst."
