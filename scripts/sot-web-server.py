#!/usr/bin/env python3
"""
scripts/sot-web-server.py

Zero-dependency Read-Only HTTP API + Web Chat UI server for Source of Truth.

Security invariants:
  - Raw Lisp evaluation (anything starting with '(') is STRICTLY DISABLED.
  - Only read-only research modes are allowed over HTTP:
      smart (q), ask, online/verify, find, inspect, explain, status, conflicts.
  - Write verbs (tell, forget, assign, rule, resolve, save, load) are blocked.

Usage:
  python3 scripts/sot-web-server.py
  python3 scripts/sot-web-server.py --host 0.0.0.0 --port 8090 --db data/wikidata-full.lmdb/
"""

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WEB_INDEX = os.path.join(ROOT_DIR, "web", "index.html")
DEFAULT_DB = os.environ.get("SOT_DB_PATH", os.path.join(ROOT_DIR, "data", "wikidata-full.lmdb/"))
LLM_PORT = int(os.environ.get("SOT_LLM_PORT", "8089"))

# Strict allowlist mapping HTTP API modes -> safe read-only sot shell verbs
ALLOWED_MODES = {
    "smart":    "q",
    "ask":      "ask",
    "online":   "online",
    "verify":   "online",
    "define":   "define",
    "about":    "define",
    "lookup":   "lookup",
    "passages": "passages",
    "find":     "find",
    "inspect":  "inspect",
    "explain":  "explain",
}


class SotWorker:
    """Thread-safe persistent SBCL worker keeping LMDB memory-mapped (<1 ms).
    Enforces :read-only t and :allow-eval nil inside Common Lisp itself."""

    def __init__(self, db_path: str):
        self.db_path = db_path
        self.lock = threading.Lock()
        self.proc = None
        self._start()

    def _start(self):
        env = os.environ.copy()
        env["SOT_ROOT_DIR"] = ROOT_DIR
        env["SOT_WORKER_DB"] = self.db_path
        self.proc = subprocess.Popen(
            [
                "sbcl", "--noinform", "--disable-debugger",
                "--eval", "(require :asdf)",
                "--eval", '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))',
                "--eval", "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))",
                "--eval", '(sot:worker-loop :kb-path (uiop:getenv "SOT_WORKER_DB") :allow-eval nil :read-only t)',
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
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("SBCL worker exited prematurely during startup.")
            if line.strip() == "<<<SOT_READY>>>":
                break

    def run(self, cmd: str) -> str:
        clean = cmd.replace("\n", " ").replace("\r", " ").strip()
        with self.lock:
            if self.proc is None or self.proc.poll() is not None:
                self._start()
            try:
                self.proc.stdin.write(clean + "\n")
                self.proc.stdin.flush()
            except BrokenPipeError:
                self._start()
                self.proc.stdin.write(clean + "\n")
                self.proc.stdin.flush()
            lines = []
            while True:
                line = self.proc.stdout.readline()
                if not line:
                    raise RuntimeError("SBCL worker crashed while handling request.")
                if line.strip() == "<<<SOT_END>>>":
                    break
                lines.append(line)
            return "".join(lines).strip()

    def close(self):
        if self.proc and self.proc.poll() is None:
            try:
                with self.lock:
                    self.proc.stdin.write("quit\n")
                    self.proc.stdin.flush()
                self.proc.wait(timeout=5)
            except Exception:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except Exception:
                    self.proc.kill()


def llm_online() -> bool:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{LLM_PORT}/health", timeout=1.5) as r:
            return r.status == 200
    except Exception:
        return False


def auto_warm_llm():
    runner_bin = os.path.join(ROOT_DIR, "runner", "bin", "llama-server")
    start_sh = os.path.join(ROOT_DIR, "runner", "start-runner.sh")
    if os.path.exists(runner_bin) and os.path.exists(start_sh) and not llm_online():
        with open(os.path.join(ROOT_DIR, "runner", "llama-server.log"), "ab") as log_f:
            subprocess.Popen(["bash", start_sh], stdout=log_f, stderr=log_f, start_new_session=True)


def make_handler(worker: SotWorker, allow_model_switch: bool = False):
    class SotHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            sys.stderr.write(f"[HTTP] {self.address_string()} - {fmt % args}\n")

        def send_json(self, status: int, obj: dict):
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path in ("/", "/index.html"):
                with open(WEB_INDEX, "rb") as f:
                    body = f.read()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif self.path == "/api/status":
                status_text = worker.run("status")
                self.send_json(200, {
                    "ok": True,
                    "llm_online": llm_online(),
                    "status": status_text,
                })
            elif self.path == "/api/conflicts":
                out = worker.run("conflicts")
                self.send_json(200, {"ok": True, "output": out})
            elif self.path == "/api/passages":
                out = worker.run("passages")
                self.send_json(200, {"ok": True, "output": out})
            elif self.path == "/api/models":
                try:
                    out = subprocess.check_output(
                        ["python3", os.path.join(ROOT_DIR, "scripts", "model-manager.py"), "list", "--json"],
                        text=True, timeout=5,
                    )
                    d = json.loads(out)
                    d["can_switch"] = allow_model_switch
                    self.send_json(200, d)
                except Exception as e:
                    self.send_json(500, {"ok": False, "error": str(e)})
            else:
                self.send_json(404, {"ok": False, "error": "Not found"})

        def do_POST(self):
            if self.path == "/api/model":
                if not allow_model_switch:
                    self.send_json(403, {"ok": False, "error": "Model switching over HTTP is disabled on non-loopback hosts (pass --allow-model-switch to enable)."})
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if length <= 0 or length > 4096:
                        raise ValueError("Invalid body size")
                    data = json.loads(self.rfile.read(length).decode("utf-8"))
                    target = str(data.get("model", "")).strip()
                    if not target:
                        raise ValueError("Missing model name")
                except Exception:
                    self.send_json(400, {"ok": False, "error": "Invalid JSON body"})
                    return
                try:
                    out = subprocess.check_output(
                        ["python3", os.path.join(ROOT_DIR, "scripts", "model-manager.py"), "switch", target, "--json"],
                        text=True, timeout=90,
                    )
                    res = json.loads(out)
                    self.send_json(200 if res.get("ok") else 400, res)
                except Exception as e:
                    self.send_json(500, {"ok": False, "error": str(e)})
                return
            if self.path not in ("/api/query", "/api/query/stream"):
                self.send_json(404, {"ok": False, "error": "Not found"})
                return
            is_stream = (self.path == "/api/query/stream")
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self.send_json(400, {"ok": False, "error": "Invalid Content-Length"})
                return
            if length <= 0 or length > 65536:
                self.send_json(413 if length > 65536 else 400, {"ok": False, "error": "Invalid body size"})
                return
            try:
                raw = self.rfile.read(length).decode("utf-8")
                data = json.loads(raw)
                if not isinstance(data, dict):
                    raise ValueError("JSON body must be an object")
            except Exception:
                self.send_json(400, {"ok": False, "error": "Invalid JSON body"})
                return

            mode = str(data.get("mode", "smart")).strip().lower()
            text = str(data.get("input", "")).strip()

            if not text:
                self.send_json(400, {"ok": False, "error": "Empty input"})
                return
            # Strict security: disable raw Lisp eval and non-allowlisted verbs!
            if text.startswith("(") or mode not in ALLOWED_MODES:
                self.send_json(403, {
                    "ok": False,
                    "error": f"Forbidden mode or raw Lisp eval disabled (allowed modes: {sorted(ALLOWED_MODES.keys())}).",
                })
                return
            # Tokenize on whitespace & punctuation to block 'apply'/'save' bypasses
            toks = [t for t in re.split(r"[\s(),;.]+", text.lower()) if t]
            if mode in ("online", "verify", "define", "about") and toks and toks[-1] in ("apply", "save"):
                self.send_json(403, {
                    "ok": False,
                    "error": "Write modifiers ('apply'/'save') are disabled on this read-only HTTP server.",
                })
                return

            verb = ALLOWED_MODES[mode]
            t0 = time.perf_counter()

            if not is_stream:
                try:
                    output = worker.run(f"{verb} {text}")
                except Exception as e:
                    self.send_json(500, {"ok": False, "error": str(e)})
                    return
                elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
                self.send_json(200, {
                    "ok": True,
                    "mode": mode,
                    "input": text,
                    "output": output,
                    "elapsed_ms": elapsed_ms,
                })
                return

            # SSE streaming path (/api/query/stream)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            def sse_send(obj: dict):
                try:
                    chunk = f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode("utf-8")
                    self.wfile.write(chunk)
                    self.wfile.flush()
                except Exception:
                    pass

            # Local-only modes run immediately through SBCL worker
            if mode not in ("smart", "online", "verify", "define", "about"):
                try:
                    output = worker.run(f"{verb} {text}")
                    sse_send({"type": "local", "mode": mode, "output": output,
                              "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1)})
                except Exception as e:
                    sse_send({"type": "error", "error": str(e)})
                return

            # For smart/define/about: check local LMDB & local passages FIRST (<1ms)
            if mode in ("smart", "define", "about"):
                if mode in ("define", "about"):
                    loc = worker.run(f"lookup {text}")
                    if loc and not loc.startswith("No local verified passages"):
                        sse_send({"type": "local", "mode": mode, "output": loc,
                                  "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1)})
                        return
                else:
                    sse_send({"type": "status", "message": "Routing query (local LMDB / Passages / Online)..."})
                    try:
                        tr_out = subprocess.check_output(
                            ["python3", os.path.join(ROOT_DIR, "scripts", "translate-query.py"), text],
                            cwd=ROOT_DIR, text=True, timeout=60,
                        ).strip()
                    except Exception:
                        tr_out = ""
                    intent_m = re.search(r":INTENT\s+:(\w+)", tr_out)
                    subj_main_m = re.search(r':MAIN-SUBJECT\s+"((?:\\.|[^"\\])*)"', tr_out)
                    topic_m = re.search(r':TOPIC\s+"((?:\\.|[^"\\])*)"', tr_out)
                    subj_m = re.search(r':SUBJECT\s+"((?:\\.|[^"\\])*)"', tr_out)
                    pred_m = re.search(r':PREDICATE\s+"((?:\\.|[^"\\])*)"', tr_out)
                    obj_m = re.search(r':OBJECT\s+"((?:\\.|[^"\\])*)"', tr_out)
                    at_m = re.search(r":AT\s+(\d+)", tr_out)
                    intent = intent_m.group(1) if intent_m else "FACT"
                    main_subj = subj_main_m.group(1) if subj_main_m else (topic_m.group(1) if topic_m else text)
                    topic = topic_m.group(1) if topic_m else text
                    pred = pred_m.group(1) if pred_m else "UNKNOWN"
                    if intent != "EXPLAIN" and pred != "UNKNOWN" and subj_m and obj_m:
                        q_cmd = f"ask {subj_m.group(1)} {pred} {obj_m.group(1)}"
                        if at_m:
                            q_cmd += f" at {at_m.group(1)}"
                        loc = worker.run(q_cmd)
                        if loc and loc.strip().upper() != "NIL":
                            out_txt = f"[Router] Intent={intent} -> ({subj_m.group(1)} {pred} {obj_m.group(1)})\n[Local Source of Truth] Verified locally:\n{loc}"
                            sse_send({"type": "local", "mode": mode, "output": out_txt,
                                      "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1)})
                            return
                    # Check local Verified Passages using the extracted main_subject!
                    loc_p = worker.run(f"lookup {main_subj}")
                    if loc_p and not loc_p.startswith("No local verified passages"):
                        sse_send({"type": "local", "mode": mode, "output": loc_p,
                                  "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1)})
                        return

            # Stream live from scripts/verify-claim.py --stream without blocking SotWorker.lock!
            vproc = subprocess.Popen(
                ["python3", os.path.join(ROOT_DIR, "scripts", "verify-claim.py"), "--stream", text],
                cwd=ROOT_DIR,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                bufsize=1,
            )
            try:
                for line in vproc.stdout:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        evt = json.loads(line)
                        if evt.get("type") == "done":
                            evt["elapsed_ms"] = round((time.perf_counter() - t0) * 1000, 1)
                        sse_send(evt)
                    except Exception:
                        continue
            finally:
                if vproc.poll() is None:
                    vproc.terminate()
                try:
                    vproc.wait(timeout=3)
                except Exception:
                    vproc.kill()

    return SotHandler


def main():
    parser = argparse.ArgumentParser(description="Source of Truth Read-Only HTTP API & Web Chat UI")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (use 0.0.0.0 for LAN access)")
    parser.add_argument("--port", type=int, default=8090, help="HTTP port (default: 8090)")
    parser.add_argument("--db", default=DEFAULT_DB, help="Path to LMDB database directory")
    parser.add_argument("--model", default=None, help="GGUF model filename/substring to switch llama-server to on startup")
    parser.add_argument("--allow-model-switch", action="store_true", help="Allow switching LLM models over HTTP on non-loopback hosts")
    args = parser.parse_args()

    if args.model:
        subprocess.run(["python3", os.path.join(ROOT_DIR, "scripts", "model-manager.py"), "switch", args.model], check=False)
    else:
        auto_warm_llm()
    allow_switch = bool(args.allow_model_switch or args.host in ("127.0.0.1", "localhost"))
    print(f"Loading Source of Truth LMDB: {args.db} ...", flush=True)
    worker = SotWorker(args.db)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(worker, allow_model_switch=allow_switch))
    server.daemon_threads = True

    def _handle_sigterm(_signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _handle_sigterm)
    print(f"Source of Truth Web UI & API ready at http://{args.host}:{args.port}/", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down cleanly...", flush=True)
    finally:
        server.server_close()
        worker.close()


if __name__ == "__main__":
    main()
