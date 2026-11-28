#!/usr/bin/env bash
# =============================================================================
# scripts/backup-sot.sh
#
# Personal Layer Backup & Restore for Source of Truth (V4).
# Exports/imports ONLY your personal layer (Verified Passages, Personal Library
# chunks, Rules, Relations, FORBID Constraints, Trust Scores, and Suppressions)
# into a tiny portable .lisp file (kilobytes instead of the 92 GB Wikidata DB).
#
# Usage:
#   bash scripts/backup-sot.sh export [backups/sot-personal.lisp]
#   bash scripts/backup-sot.sh restore <backup-file.lisp>
# =============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_PATH="${SOT_DB_PATH:-$ROOT_DIR/data/wikidata-full.lmdb/}"
ACTION="${1:-}"
TARGET="${2:-}"

if [ "$ACTION" != "export" ] && [ "$ACTION" != "restore" ]; then
  echo "Usage:"
  echo "  bash scripts/backup-sot.sh export [backups/sot-personal-YYYYMMDD.lisp]"
  echo "  bash scripts/backup-sot.sh restore <backup-file.lisp>"
  exit 1
fi

if [ "$ACTION" = "export" ]; then
  mkdir -p "$ROOT_DIR/backups"
  if [ -z "$TARGET" ]; then
    TARGET="$ROOT_DIR/backups/sot-personal-$(date +%Y%m%d-%H%M%S).lisp"
  fi
  export SOT_ROOT_DIR="$ROOT_DIR"
  export SOT_BACKUP_DB="$DB_PATH"
  export SOT_BACKUP_FILE="$TARGET"
  sbcl --noinform --disable-debugger \
    --eval '(require :asdf)' \
    --eval '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))' \
    --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
    --eval '(sot:open-kb (uiop:getenv "SOT_BACKUP_DB"))' \
    --eval '(sot:export-personal-layer (uiop:getenv "SOT_BACKUP_FILE"))' \
    --eval '(sot:close-kb)' \
    --eval '(sb-ext:exit)'
  ls -lh "$TARGET"
else
  if [ -z "$TARGET" ] || [ ! -f "$TARGET" ]; then
    echo "[Backup] Error: restore file not found: $TARGET" >&2
    exit 1
  fi
  export SOT_ROOT_DIR="$ROOT_DIR"
  export SOT_BACKUP_DB="$DB_PATH"
  export SOT_BACKUP_FILE="$TARGET"
  sbcl --noinform --disable-debugger \
    --eval '(require :asdf)' \
    --eval '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))' \
    --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
    --eval '(sot:open-kb (uiop:getenv "SOT_BACKUP_DB"))' \
    --eval '(sot:import-personal-layer (uiop:getenv "SOT_BACKUP_FILE"))' \
    --eval '(sot:close-kb)' \
    --eval '(sb-ext:exit)'
fi
