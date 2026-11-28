#!/usr/bin/env python3
"""
scripts/model-manager.py

List installed local GGUF models in runner/models/, query the currently active
model on llama-server (127.0.0.1:8089), and switch models on the fly.

Usage:
  python3 scripts/model-manager.py list [--json]
  python3 scripts/model-manager.py current
  python3 scripts/model-manager.py switch <filename-or-substring-or-index>
"""

import json
import os
import signal
import subprocess
import sys
import time
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODELS_DIR = os.path.join(ROOT_DIR, "runner", "models")
ACTIVE_FILE = os.path.join(ROOT_DIR, "runner", ".active-model")
PID_FILE = os.path.join(ROOT_DIR, "runner", ".llama-server.pid")
START_SCRIPT = os.path.join(ROOT_DIR, "runner", "start-runner.sh")
LLM_PORT = int(os.environ.get("SOT_LLM_PORT", "8089"))
LLM_BASE = f"http://127.0.0.1:{LLM_PORT}"


def list_models() -> list[dict]:
    if not os.path.isdir(MODELS_DIR):
        return []
    out = []
    for fn in sorted(os.listdir(MODELS_DIR)):
        if fn.lower().endswith(".gguf"):
            full = os.path.join(MODELS_DIR, fn)
            size_gb = round(os.path.getsize(full) / (1024 ** 3), 2)
            out.append({"name": fn, "path": full, "size_gb": size_gb})
    return out


def llm_healthy() -> bool:
    try:
        with urllib.request.urlopen(f"{LLM_BASE}/health", timeout=1.5) as r:
            return r.status == 200
    except Exception:
        return False


def get_active_model() -> str:
    # 1. Try querying live llama-server /props
    try:
        with urllib.request.urlopen(f"{LLM_BASE}/props", timeout=1.5) as r:
            d = json.loads(r.read().decode("utf-8"))
        mp = d.get("model_path") or ""
        if mp:
            return os.path.basename(mp)
    except Exception:
        pass
    # 2. Fallback to recorded active model file
    if os.path.exists(ACTIVE_FILE):
        try:
            with open(ACTIVE_FILE, "r", encoding="utf-8") as f:
                val = f.read().strip()
                if val:
                    return os.path.basename(val)
        except Exception:
            pass
    # 3. Fallback to first installed model
    models = list_models()
    return models[0]["name"] if models else ""


def resolve_model(query: str) -> dict | None:
    models = list_models()
    if not models:
        return None
    q = query.strip()
    if q.isdigit():
        idx = int(q) - 1
        if 0 <= idx < len(models):
            return models[idx]
    # Exact match
    for m in models:
        if m["name"].lower() == q.lower() or m["path"] == q:
            return m
    # Substring match (e.g. "8b" or "3b")
    ql = q.lower()
    for m in models:
        if ql in m["name"].lower():
            return m
    return None


def stop_existing_llama():
    # Stop tracked PID if present
    if os.path.exists(PID_FILE):
        try:
            with open(PID_FILE, "r", encoding="utf-8") as f:
                pid = int(f.read().strip())
            os.kill(pid, signal.SIGTERM)
            for _ in range(20):
                try:
                    os.kill(pid, 0)
                    time.sleep(0.2)
                except ProcessLookupError:
                    break
        except Exception:
            pass
    # Also stop any llama-server bound to our runner binary
    try:
        subprocess.run(
            ["pkill", "-f", os.path.join(ROOT_DIR, "runner", "bin", "llama-server")],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
        )
    except Exception:
        pass
    for _ in range(25):
        if not llm_healthy():
            break
        time.sleep(0.2)


def switch_model(query: str) -> dict:
    target = resolve_model(query)
    if not target:
        return {"ok": False, "error": f"Model not found matching {query!r}. Available: {[m['name'] for m in list_models()]}"}
    stop_existing_llama()
    log_path = os.path.join(ROOT_DIR, "runner", "llama-server.log")
    with open(log_path, "ab") as log_f:
        proc = subprocess.Popen(
            ["bash", START_SCRIPT, target["path"]],
            stdout=log_f,
            stderr=log_f,
            start_new_session=True,
        )
    with open(PID_FILE, "w", encoding="utf-8") as f:
        f.write(str(proc.pid))
    with open(ACTIVE_FILE, "w", encoding="utf-8") as f:
        f.write(target["name"])
    # Wait up to 60s for 7B/8B model load
    for _ in range(120):
        if llm_healthy():
            return {"ok": True, "active": target["name"], "size_gb": target["size_gb"], "pid": proc.pid}
        if proc.poll() is not None:
            return {"ok": False, "error": f"llama-server exited early; check {log_path}"}
        time.sleep(0.5)
    return {"ok": False, "error": f"Timed out waiting for {target['name']} to load on {LLM_BASE}"}


def main():
    args = sys.argv[1:]
    if not args or args[0] == "list":
        models = list_models()
        active = get_active_model()
        online = llm_healthy()
        if "--json" in args:
            print(json.dumps({"ok": True, "active": active, "online": online, "models": models}))
        else:
            print(f"Local LLM server ({LLM_BASE}): {'ONLINE' if online else 'OFFLINE'}")
            for i, m in enumerate(models, 1):
                mark = " *ACTIVE*" if m["name"] == active else ""
                print(f"  {i}. {m['name']} ({m['size_gb']} GB){mark}")
    elif args[0] == "current":
        print(get_active_model())
    elif args[0] == "switch" and len(args) >= 2:
        json_mode = "--json" in args
        clean_args = [a for a in args[1:] if a != "--json"]
        res = switch_model(" ".join(clean_args))
        if json_mode:
            print(json.dumps(res))
        elif res["ok"]:
            print(f"[Model] Switched local llama-server to {res['active']} ({res['size_gb']} GB) — ONLINE.")
        else:
            print(f"[Model Error] {res['error']}", file=sys.stderr)
            sys.exit(1)
    else:
        print("Usage: model-manager.py <list|current|switch <name|index>> [--json]", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
