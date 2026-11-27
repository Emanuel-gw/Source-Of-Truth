# Personal Library (`library/`)

Drop your own textbooks, research papers, Markdown notes, or plain-text files here (`.pdf`, `.md`, `.txt`, `.rst`, `.org`), then run inside `./sot`:

```text
sot> ingest
```

Or specify a custom file, source name, trust score, and optional LLM triple extraction:

```text
sot> ingest library/semiconductors.pdf source my-textbook trust 98
sot> ingest library/notes.md trust 95 triples
```

Every section/page is chunked and indexed into your **LMDB Verified Passage Store** with exact `file://` + page/section provenance so `q`, `define`, and `lookup` answer from your own library in `< 1 ms` offline.

*(Note: `library/*.pdf` is gitignored so personal textbooks stay local and out of Git.)*
