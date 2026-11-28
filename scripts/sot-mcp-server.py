#!/usr/bin/env python3
"""
scripts/sot-mcp-server.py

Zero-dependency MCP (Model Context Protocol) stdio JSON-RPC 2.0 server
connecting any LLM client (Claude Desktop, Antigravity, Cursor, Ollama, etc.)
to a persistent SBCL + 64-bit LMDB Source of Truth worker (< 1 ms lookups).

Usage:
  python3 scripts/sot-mcp-server.py [path/to/db.lmdb/]

Or via environment variable:
  SOT_DB_PATH=data/wikidata-full.lmdb/ python3 scripts/sot-mcp-server.py
"""

import json
import os
import subprocess
import sys

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_DB = os.environ.get("SOT_DB_PATH", os.path.join(ROOT_DIR, "data", "wikidata-full.lmdb/"))

PREDICATE_GUIDE = (
    "Named predicates: is-a, subclass-of (lazy transitive), located-in (lazy transitive), "
    "country, capital, continent, orbits, citizen-of, occupation, birthplace, author, "
    "part-of, has-part, atomic-number, element-symbol. "
    "All other Wikidata properties use P<number> (e.g. P57 director, P161 cast, P166 award, P69 educated-at)."
)

TOOLS = [
    {
        "name": "sot_find",
        "description": (
            "Disambiguate a human name (e.g. 'albert-einstein', 'mercury', 'paris') into "
            "canonical Wikidata Q-IDs with their types. Call this first when a name may be ambiguous."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Entity label to look up (use hyphens for spaces, e.g. 'albert-einstein')."}
            },
            "required": ["name"],
        },
    },
    {
        "name": "sot_ask",
        "description": (
            "Query the Source of Truth for yes/no truth or matching ?variables. "
            + PREDICATE_GUIDE
            + " Examples: 'Q937 birthplace ?city', 'france capital ?c', 'Q2 orbits ?star', 'Q937 P166 ?award'."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "Triple query with optional ?variables and 'and' joins."},
                "at": {"type": "integer", "description": "Optional year/timestamp for historical temporal queries (e.g. 1990)."},
            },
            "required": ["query"],
        },
    },
    {
        "name": "sot_explain",
        "description": "Return the provenance proof tree, source trust score, and temporal bounds for a fact.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "fact": {"type": "string", "description": "Concrete triple to explain (e.g. 'paris located-in earth' or 'Q31 capital Q239')."},
                "at": {"type": "integer", "description": "Optional year/timestamp for historical explanations."},
            },
            "required": ["fact"],
        },
    },
    {
        "name": "sot_inspect",
        "description": "Inspect facts known about an entity (Q-ID or label) with auto-hydrated English labels for Q<N> and P<N>.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entity": {"type": "string", "description": "Canonical Q-ID (preferred, e.g. 'Q937') or label."}
            },
            "required": ["entity"],
        },
    },
    {
        "name": "sot_tell",
        "description": (
            "Assert a new fact into the Source of Truth with provenance (defaults to source='llm', trust=30). "
            "Automatically flags contradictions against higher-trust facts."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "fact": {"type": "string", "description": "Concrete triple 'S P O' (e.g. 'eiffel-tower located-in Q90')."},
                "source": {"type": "string", "description": "Source tag (default: 'llm')."},
                "from_year": {"type": "integer", "description": "Optional start year of validity."},
                "to_year": {"type": "integer", "description": "Optional exclusive end year of validity."},
            },
            "required": ["fact"],
        },
    },
    {
        "name": "sot_forget",
        "description": "Retract a fact and cascade-retract dependent derived beliefs via Truth Maintenance.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "fact": {"type": "string", "description": "Concrete triple 'S P O' to retract."}
            },
            "required": ["fact"],
        },
    },
    {
        "name": "sot_conflicts",
        "description": "List all currently flagged contradictions with their source trust scores.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "sot_status",
        "description": "Show database statistics (belief count, label count, active rules, relations, trust scores).",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "sot_verify",
        "description": (
            "Invoke the stateless, zero-memory Local Research Agent (Dolphin 3B + trusted_sources.txt) "
            "to fact-check a claim against live trusted sources. Set apply=true to update LMDB with the verdict."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "claim": {"type": "string", "description": "Claim or triple to verify (e.g. 'pluto is-a planet')."},
                "apply": {"type": "boolean", "description": "If true and claim is a triple, apply the verified update to LMDB."},
            },
            "required": ["claim"],
        },
    },
]


class SotWorker:
    def __init__(self, db_path: str):
        self.db_path = db_path
        env = os.environ.copy()
        env["SOT_ROOT_DIR"] = ROOT_DIR
        env["SOT_WORKER_DB"] = db_path
        self.proc = subprocess.Popen(
            [
                "sbcl", "--noinform", "--disable-debugger",
                "--eval", "(require :asdf)",
                "--eval", '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))',
                "--eval", "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))",
                "--eval", '(sot:worker-loop :kb-path (uiop:getenv "SOT_WORKER_DB") :allow-eval nil)',
                "--eval", "(sb-ext:exit)",
            ],
            cwd=ROOT_DIR,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=sys.stderr,
            text=True,
            bufsize=1,
        )
        # Wait for SBCL worker ready marker
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("SBCL worker exited prematurely during startup.")
            if line.strip() == "<<<SOT_READY>>>":
                break

    def run(self, cmd: str) -> str:
        clean_cmd = cmd.replace("\n", " ").replace("\r", " ").strip()
        self.proc.stdin.write(clean_cmd + "\n")
        self.proc.stdin.flush()
        lines = []
        while True:
            line = self.proc.stdout.readline()
            if not line:
                break
            if line.strip() == "<<<SOT_END>>>":
                break
            lines.append(line)
        return "".join(lines).strip()

    def close(self):
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.stdin.write("quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=5)
            except Exception:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except Exception:
                    self.proc.kill()


def dispatch_tool(worker: SotWorker, name: str, args: dict) -> str:
    if name == "sot_find":
        return worker.run(f"find {args['name']}")
    if name == "sot_ask":
        q = args["query"]
        if args.get("at") is not None:
            q = f"{q} at {int(args['at'])}"
        return worker.run(f"ask {q}")
    if name == "sot_explain":
        f = args["fact"]
        if args.get("at") is not None:
            f = f"{f} at {int(args['at'])}"
        return worker.run(f"explain {f}")
    if name == "sot_inspect":
        return worker.run(f"inspect {args['entity']}")
    if name == "sot_tell":
        src = str(args.get("source") or "llm").strip() or "llm"
        parts = ["tell", str(args["fact"]), "source", src]
        if args.get("from_year") is not None:
            parts += ["from", str(int(args["from_year"]))]
        if args.get("to_year") is not None:
            parts += ["to", str(int(args["to_year"]))]
        return worker.run(" ".join(parts))
    if name == "sot_forget":
        return worker.run(f"forget {args['fact']}")
    if name == "sot_conflicts":
        return worker.run("conflicts")
    if name == "sot_status":
        return worker.run("status")
    if name == "sot_verify":
        claim = str(args["claim"]).strip()
        if not args.get("apply"):
            # Strip any accidental trailing apply/save when apply=False
            while claim.lower().rstrip(".").endswith((" apply", " save")):
                claim = claim.rsplit(None, 1)[0].strip()
        suffix = " apply" if args.get("apply") else ""
        return worker.run(f"verify {claim}{suffix}")
    raise ValueError(f"Unknown tool: {name}")


def send_json(obj: dict):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main():
    db_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_DB
    worker = SotWorker(db_path)
    try:
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                msg = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if not isinstance(msg, dict):
                continue

            req_id = msg.get("id")
            method = msg.get("method")
            params = msg.get("params")
            if not isinstance(params, dict):
                params = {}

            if method == "initialize":
                send_json({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": "2024-11-05",
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "source-of-truth", "version": "4.0.0"},
                    },
                })
            elif method == "notifications/initialized":
                continue
            elif method == "tools/list":
                send_json({"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}})
            elif method == "tools/call":
                tool_name = params.get("name", "")
                tool_args = params.get("arguments") or {}
                try:
                    text = dispatch_tool(worker, tool_name, tool_args)
                    send_json({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "content": [{"type": "text", "text": text or "(empty)"}],
                            "isError": False,
                        },
                    })
                except Exception as e:
                    send_json({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "content": [{"type": "text", "text": f"Error: {e}"}],
                            "isError": True,
                        },
                    })
            elif req_id is not None:
                send_json({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Method not found: {method}"},
                })
    finally:
        worker.close()


if __name__ == "__main__":
    main()
