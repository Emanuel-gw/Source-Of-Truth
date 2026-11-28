#!/usr/bin/env python3
"""
scripts/passage-vectors.py

V4 Hybrid Semantic Vector Engine for Source of Truth Verified Passages.

Supports two automatic tiers in a single lightweight SQLite index
(data/passage-vectors.sqlite):
  - Tier A (Neural Dense Embeddings): If a dedicated local llama-server
    --embeddings is running on SOT_EMBED_PORT (default 8092), stores L2-normalized
    dense float32 vectors and ranks by cosine similarity.
  - Tier B (Built-in Zero-Dependency Hybrid Semantic Vectors): Always active
    (zero extra RAM/models!). Builds L2-normalized sparse vectors combining
    stemmed words + 3/4-character subword n-grams (matching morphology,
    plurals, hyphens, and technical compounds like "silicon dangling bond" <->
    "unpaired Si surface bonds / passivation").

CLI:
  python3 scripts/passage-vectors.py upsert <slug> <title> <text>
  python3 scripts/passage-vectors.py batch-upsert          # reads JSON list on stdin
  python3 scripts/passage-vectors.py delete <slug>
  python3 scripts/passage-vectors.py search [--sexp] [--limit 5] <query>
  python3 scripts/passage-vectors.py status
"""

import array
import json
import math
import os
import re
import sqlite3
import sys
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_VEC_DB = os.environ.get(
    "SOT_VECTOR_DB", os.path.join(ROOT_DIR, "data", "passage-vectors.sqlite")
)
EMBED_PORT = int(os.environ.get("SOT_EMBED_PORT", "8092"))
EMBED_BASE = f"http://127.0.0.1:{EMBED_PORT}"

STOPWORDS = {
    "a", "an", "the", "is", "are", "was", "were", "be", "been", "being",
    "of", "in", "on", "at", "to", "for", "with", "by", "from", "as", "into",
    "and", "or", "not", "but", "if", "that", "this", "these", "those", "it",
    "its", "what", "who", "where", "when", "why", "how", "do", "does", "did",
    "can", "could", "will", "would", "explain", "define", "about", "mean",
}


def get_conn(db_path: str = DEFAULT_VEC_DB) -> sqlite3.Connection:
    os.makedirs(os.path.dirname(os.path.abspath(db_path)), exist_ok=True)
    conn = sqlite3.connect(db_path, timeout=10)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS passage_vectors (
            slug TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            sparse_json TEXT NOT NULL,
            dense_blob BLOB,
            dense_dim INTEGER DEFAULT 0
        )
        """
    )
    return conn


def simple_stem(word: str) -> str:
    """Lightweight suffix stemmer for English scientific/academic vocabulary."""
    if len(word) <= 4:
        return word
    for suf in ("ation", "ition", "ments", "ment", "ness", "ings", "ing", "ies", "ied", "ers", "ed", "es", "s"):
        if word.endswith(suf) and len(word) - len(suf) >= 3:
            if suf == "ies":
                return word[:-3] + "y"
            return word[:-len(suf)]
    return word


def build_sparse_vector(title: str, text: str) -> dict[str, float]:
    """Build L2-normalized hybrid feature vector:
    - Stemmed words (weight 2.5 in title, 1.0 in text)
    - Word bigrams (weight 1.5)
    - Character 4-grams of content words (weight 0.45, catches morphology & compounds)
    """
    vec: dict[str, float] = {}

    def add_features(s: str, boost: float):
        words = [w for w in re.findall(r"[a-z0-9]+", (s or "").lower()) if len(w) >= 2 and w not in STOPWORDS]
        stems = [simple_stem(w) for w in words]
        for st in stems:
            key = f"w:{st}"
            vec[key] = vec.get(key, 0.0) + boost
            if len(st) >= 4:
                padded = f"<{st}>"
                for i in range(len(padded) - 3):
                    ng = f"c:{padded[i:i+4]}"
                    vec[ng] = vec.get(ng, 0.0) + (0.45 * boost)
        for i in range(len(stems) - 1):
            bg = f"b:{stems[i]}_{stems[i+1]}"
            vec[bg] = vec.get(bg, 0.0) + (1.4 * boost)

    add_features(title, 2.2)
    add_features(text, 1.0)
    norm = math.sqrt(sum(v * v for v in vec.values()))
    if norm > 0:
        for k in vec:
            vec[k] = round(vec[k] / norm, 5)
    return vec


def try_neural_embedding(text: str) -> list[float] | None:
    """Call local llama-server --embeddings on SOT_EMBED_PORT if running."""
    payload = json.dumps({"input": text[:1500]}).encode("utf-8")
    req = urllib.request.Request(
        f"{EMBED_BASE}/v1/embeddings",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        emb = data["data"][0]["embedding"]
        if isinstance(emb, list) and emb:
            norm = math.sqrt(sum(float(x) * float(x) for x in emb))
            if norm > 0:
                return [float(x) / norm for x in emb]
    except Exception:
        return None
    return None


def pack_dense(vec: list[float] | None) -> tuple[bytes | None, int]:
    if not vec:
        return None, 0
    arr = array.array("f", vec)
    return arr.tobytes(), len(vec)


def unpack_dense(blob: bytes | None) -> array.array | None:
    if not blob:
        return None
    arr = array.array("f")
    arr.frombytes(blob)
    return arr


def upsert_one(conn: sqlite3.Connection, slug: str, title: str, text: str):
    sparse = build_sparse_vector(title, text)
    dense = try_neural_embedding(f"{title}. {text}")
    blob, dim = pack_dense(dense)
    conn.execute(
        """
        INSERT INTO passage_vectors (slug, title, sparse_json, dense_blob, dense_dim)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(slug) DO UPDATE SET
            title=excluded.title,
            sparse_json=excluded.sparse_json,
            dense_blob=excluded.dense_blob,
            dense_dim=excluded.dense_dim
        """,
        (slug, title, json.dumps(sparse, separators=(",", ":")), blob, dim),
    )


def search_vectors(conn: sqlite3.Connection, query: str, limit: int = 5) -> list[tuple[str, float]]:
    q_sparse = build_sparse_vector(query, query)
    q_dense = try_neural_embedding(query)
    if not q_sparse and not q_dense:
        return []

    scored: list[tuple[str, float]] = []
    for slug, _title, sparse_json, dense_blob, dense_dim in conn.execute(
        "SELECT slug, title, sparse_json, dense_blob, dense_dim FROM passage_vectors"
    ):
        s_score = 0.0
        if q_sparse:
            d_sparse = json.loads(sparse_json)
            if len(q_sparse) <= len(d_sparse):
                s_score = sum(v * d_sparse.get(k, 0.0) for k, v in q_sparse.items())
            else:
                s_score = sum(v * q_sparse.get(k, 0.0) for k, v in d_sparse.items())

        d_score = 0.0
        if q_dense and dense_blob and dense_dim == len(q_dense):
            d_arr = unpack_dense(dense_blob)
            if d_arr is not None:
                d_score = sum(a * b for a, b in zip(q_dense, d_arr))
                final = 0.65 * d_score + 0.35 * s_score
            else:
                final = s_score
        else:
            final = s_score

        if final >= 0.14:
            scored.append((slug, round(final, 4)))

    scored.sort(key=lambda x: -x[1])
    return scored[:limit]


def to_lisp_str(s: str) -> str:
    escaped = (s or "").replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
    return f'"{escaped}"'


def main():
    args = sys.argv[1:]
    if not args:
        print("Usage: passage-vectors.py <upsert|batch-upsert|delete|search|status> ...", file=sys.stderr)
        sys.exit(1)

    cmd = args[0]
    conn = get_conn()
    try:
        if cmd == "upsert" and len(args) >= 4:
            upsert_one(conn, args[1], args[2], " ".join(args[3:]))
            conn.commit()
        elif cmd == "batch-upsert":
            items = json.loads(sys.stdin.read() or "[]")
            for item in items:
                upsert_one(conn, item["slug"], item.get("title", ""), item.get("text", ""))
            conn.commit()
            print(json.dumps({"indexed": len(items)}))
        elif cmd == "delete" and len(args) >= 2:
            conn.execute("DELETE FROM passage_vectors WHERE slug = ?", (args[1],))
            conn.commit()
        elif cmd == "search":
            sexp = "--sexp" in args
            limit = 5
            q_parts = []
            i = 1
            while i < len(args):
                if args[i] == "--sexp":
                    i += 1
                elif args[i] == "--limit" and i + 1 < len(args):
                    limit = int(args[i + 1])
                    i += 2
                else:
                    q_parts.append(args[i])
                    i += 1
            query = " ".join(q_parts).strip()
            hits = search_vectors(conn, query, limit=limit)
            if sexp:
                items = " ".join(f"({to_lisp_str(slug)} . {int(round(score * 100))})" for slug, score in hits)
                print(f"({items})")
            else:
                print(json.dumps([{"slug": s, "score": sc} for s, sc in hits]))
        elif cmd == "status":
            total = conn.execute("SELECT COUNT(*) FROM passage_vectors").fetchone()[0]
            neural = conn.execute("SELECT COUNT(*) FROM passage_vectors WHERE dense_dim > 0").fetchone()[0]
            print(json.dumps({"total_vectors": total, "neural_vectors": neural, "db": DEFAULT_VEC_DB}))
        else:
            sys.exit(1)
    finally:
        conn.close()


if __name__ == "__main__":
    main()
