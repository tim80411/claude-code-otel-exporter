#!/usr/bin/env bash
# Upload Claude Code transcripts to Object Storage, zstd-compressed.
# Builds a local mirror (<mirror>/<rel>.jsonl.zst) and syncs only the mirror.
# Usage: upload-jsonl.sh [--dry-run] [--no-sync]
set -euo pipefail

SOURCE_DIR="${SOURCE_DIR:-$HOME/.claude/projects}"
MIRROR_DIR="${MIRROR_DIR:-$HOME/Library/Caches/claude-jsonl-zst}"
ZSTD_LEVEL="${ZSTD_LEVEL:-19}"
BUCKET="${BUCKET:-s3://claude-code-jsonl/projects/}"
PROFILE="${PROFILE:-oci}"
ENDPOINT="${ENDPOINT:-https://axhmpfnlwpld.compat.objectstorage.ap-singapore-1.oraclecloud.com}"
MIN_AGE=60

DRY_RUN=0
NO_SYNC=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-sync) NO_SYNC=1 ;;
    *) echo "Unknown argument: $arg (usage: $0 [--dry-run] [--no-sync])" >&2; exit 2 ;;
  esac
done

ts() { date +%Y-%m-%dT%H:%M:%S%z; }

if ! command -v zstd >/dev/null 2>&1; then
  echo "[$(ts)] ERROR: zstd not found on PATH ($PATH). Install it with: brew install zstd" >&2
  exit 1
fi

echo "[$(ts)] Starting JSONL sync to S3..."

scanned=0
recompressed=0
pruned=0
failed=0
TMP_CUR=""
trap 'if [ -n "$TMP_CUR" ]; then rm -f -- "$TMP_CUR"; fi' EXIT

mkdir -p "$MIRROR_DIR"
# Leftover temp files from an interrupted run.
find "$MIRROR_DIR" -type f -name '*.jsonl.zst.tmp.*' -exec rm -f {} + 2>/dev/null || true

# Stamp file mtime to an epoch (BSD touch -t, local time).
stamp() { touch -t "$(date -r "$2" +%Y%m%d%H%M.%S)" -- "$1"; }

# Recompress one file. Args: src dst. Returns non-zero on failure.
compress_one() {
  local src="$1" dst="$2" m0 s0 now m1 s1 tmp stampts
  m0=$(stat -f %m -- "$src") || return 1
  s0=$(stat -f %z -- "$src") || return 1
  now=$(date +%s)
  mkdir -p -- "$(dirname -- "$dst")" || return 1
  tmp="$dst.tmp.$$"
  TMP_CUR="$tmp"
  if ! zstd -q "-$ZSTD_LEVEL" -f -o "$tmp" -- "$src"; then
    rm -f -- "$tmp"; TMP_CUR=""; return 1
  fi
  m1=$(stat -f %m -- "$src" 2>/dev/null || echo -1)
  s1=$(stat -f %z -- "$src" 2>/dev/null || echo -1)
  if [ $((now - m0)) -ge "$MIN_AGE" ] && [ "$m0" = "$m1" ] && [ "$s0" = "$s1" ]; then
    stampts=$m0
  else
    stampts=$((m0 - 1))   # never equals the source mtime -> recompress next run
  fi
  stamp "$tmp" "$stampts" || { rm -f -- "$tmp"; TMP_CUR=""; return 1; }
  mv -f -- "$tmp" "$dst" || { rm -f -- "$tmp"; TMP_CUR=""; return 1; }
  TMP_CUR=""
}

while IFS= read -r -d '' src; do
  rel="${src#"$SOURCE_DIR"/}"
  case "$rel" in */memory/*) continue ;; esac
  scanned=$((scanned + 1))
  dst="$MIRROR_DIR/$rel.zst"
  smtime=$(stat -f %m -- "$src" 2>/dev/null) || { echo "WARN: cannot stat $rel, skipping" >&2; failed=$((failed + 1)); continue; }
  if [ -f "$dst" ] && [ "$(stat -f %m -- "$dst")" = "$smtime" ]; then
    continue
  fi
  if compress_one "$src" "$dst"; then
    recompressed=$((recompressed + 1))
  else
    echo "WARN: failed to compress $rel, skipping" >&2
    failed=$((failed + 1))
  fi
done < <(find "$SOURCE_DIR" -type f -name '*.jsonl' -print0)

# Prune mirror files whose source is gone (or is now excluded).
while IFS= read -r -d '' z; do
  rel="${z#"$MIRROR_DIR"/}"
  rel="${rel%.zst}"
  skip=0
  case "$rel" in */memory/*) skip=1 ;; esac
  if [ "$skip" = 1 ] || [ ! -f "$SOURCE_DIR/$rel" ]; then
    rm -f -- "$z"
    pruned=$((pruned + 1))
  fi
done < <(find "$MIRROR_DIR" -type f -name '*.jsonl.zst' -print0)
find "$MIRROR_DIR" -mindepth 1 -type d -empty -delete 2>/dev/null || true

echo "[$(ts)] Mirror: scanned=$scanned recompressed=$recompressed pruned=$pruned failed=$failed"

if [ "$NO_SYNC" = 1 ]; then
  echo "[$(ts)] --no-sync: skipping upload."
else
  sync_args=(--profile "$PROFILE" --endpoint-url "$ENDPOINT" --exclude "*" --include "*.jsonl.zst")
  if [ "$DRY_RUN" = 1 ]; then sync_args+=(--dryrun); fi
  aws s3 sync "$MIRROR_DIR" "$BUCKET" "${sync_args[@]}"
fi

echo "[$(ts)] Sync complete."
