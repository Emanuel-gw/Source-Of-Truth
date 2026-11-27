#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_DIR="$DIR/data/test-bulk.lmdb/"
T_HEX="$DIR/data/test-t.hex"
L_HEX="$DIR/data/test-l.hex"

# Force-compile and clean any old test dir via Lisp
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(asdf:load-system :source-of-truth :force t)' \
  --eval "(when (probe-file \"$DB_DIR\") (uiop:delete-directory-tree (uiop:ensure-directory-pathname \"$DB_DIR\") :validate t))"

(lbzip2 -dc -n 4 "$DIR/data/latest-truthy.nt.bz2" 2>/dev/null || true) \
  | python3 "$DIR/scripts/extract-wikidata-hex.py" "$T_HEX" "$L_HEX" 100000

sbcl --noinform --non-interactive \
  --eval '(require :asdf)' \
  --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
  --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
  --eval '(in-package #:sot)' \
  --eval "(open-kb \"$DB_DIR\" :nosync t)" \
  --eval '(register :relation (quote subclass-of) :transitive t :lazy t)' \
  --eval '(register :relation (quote located-in) :transitive t :lazy t)' \
  --eval '(bulk-init-wikidata-predicates)' \
  --eval '(close-kb)'

LC_ALL=C sort -u "$T_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :spo)' \
      --eval '(close-kb)'

LC_ALL=C sort -k2,2 -k3,3 -k1,1 -u "$T_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :pos)' \
      --eval '(close-kb)'

LC_ALL=C sort -k3,3 -k1,1 -k2,2 -u "$T_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :nosync t)" \
      --eval '(bulk-append-hex-index *standard-input* :osp)' \
      --eval '(close-kb)'

LC_ALL=C sort -t $'\t' -k1,1 -u "$L_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :nosync t)" \
      --eval '(bulk-append-labels-i2l *standard-input*)' \
      --eval '(close-kb)'

LC_ALL=C sort -t $'\t' -k2,2 -k1,1 -u "$L_HEX" \
  | sbcl --noinform --non-interactive \
      --eval '(require :asdf)' \
      --eval "(asdf:load-asd (truename \"$DIR/source-of-truth.asd\"))" \
      --eval '(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))' \
      --eval '(in-package #:sot)' \
      --eval "(open-kb \"$DB_DIR\" :nosync t)" \
      --eval '(bulk-append-labels-l2i *standard-input*)' \
      --eval '(close-kb)'

printf 'status\nask belgium capital ?c\nquit\n' | bash "$DIR/sot" "$DB_DIR"
du -sh "$DB_DIR"

# Cleanup test artifacts
sbcl --noinform --non-interactive \
  --eval '(require :uiop)' \
  --eval "(when (probe-file \"$DB_DIR\") (uiop:delete-directory-tree (uiop:ensure-directory-pathname \"$DB_DIR\") :validate t))" \
  --eval "(when (probe-file \"$T_HEX\") (delete-file \"$T_HEX\"))" \
  --eval "(when (probe-file \"$L_HEX\") (delete-file \"$L_HEX\"))"
