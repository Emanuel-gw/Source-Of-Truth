#!/usr/bin/env python3
"""
tests/run_stress_suite.py

Comprehensive, end-to-end automated QA, stress, and edge-case test suite for
Source of Truth (3,000+ automated test cases across 5 categories).

Strict safety invariants:
  - NEVER mutates data/wikidata-full.lmdb/ (only read-only workers & HTTP server).
  - Uses fresh /tmp/sot-stress-* directories for write/TMS/passage/backup tests
    and cleans them up via shutil.rmtree().
  - Disables *enable-semantic-vectors* during temp LMDB tests so production
    data/passage-vectors.sqlite is untouched.
"""

from concurrent.futures import ThreadPoolExecutor
from importlib.machinery import SourceFileLoader
import http.client
import json
import os
import re
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LLM_DIR = os.environ.get("SOT_LLM_DIR", os.path.abspath(os.path.join(ROOT_DIR, "..", "SoT-LLM")))
WEB_DIR = os.environ.get("SOT_WEB_DIR", os.path.abspath(os.path.join(ROOT_DIR, "..", "SoT-Web")))
WIKIDATA_LMDB = os.path.join(ROOT_DIR, "data", "wikidata-full.lmdb")

# Load Python modules under test
translate_mod = SourceFileLoader(
    "translate_query", os.path.join(LLM_DIR, "scripts", "translate-query.py")
).load_module()

verify_mod = SourceFileLoader(
    "verify_claim", os.path.join(LLM_DIR, "scripts", "verify-claim.py")
).load_module()


class CategoryReport:
    def __init__(self, name: str):
        self.name = name
        self.passed = 0
        self.failed = 0
        self.failures: list[dict] = []
        self.notes: list[str] = []
        self.t0 = time.perf_counter()
        self.elapsed = 0.0

    def ok(self):
        self.passed += 1

    def fail(self, case: str, detail: str, repro: str = ""):
        self.failed += 1
        self.failures.append({"case": case, "detail": detail, "repro": repro})

    def check(self, cond: bool, case: str, detail: str, repro: str = ""):
        if cond:
            self.passed += 1
        else:
            self.fail(case, detail, repro)

    def finish(self):
        self.elapsed = time.perf_counter() - self.t0

    @property
    def total(self) -> int:
        return self.passed + self.failed


def run_sbcl_eval_batch(lisp_forms: list[str], timeout: int = 120) -> tuple[int, str, str]:
    """Run an SBCL script with source-of-truth loaded."""
    cmd = [
        "sbcl", "--noinform", "--disable-debugger",
        "--eval", "(require :asdf)",
        "--eval", f'(asdf:load-asd (truename "{os.path.join(ROOT_DIR, "source-of-truth.asd")}"))',
        "--eval", "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))",
    ]
    for f in lisp_forms:
        cmd.extend(["--eval", f])
    cmd.extend(["--eval", "(sb-ext:exit :code 0)"])
    p = subprocess.run(cmd, cwd=ROOT_DIR, capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


class PersistentWorker:
    """Persistent read-only SBCL worker for fast local LMDB stress testing."""
    def __init__(self, db_path: str, read_only: bool = True, allow_eval: bool = False):
        env = os.environ.copy()
        env["SOT_ROOT_DIR"] = ROOT_DIR
        env["SOT_WORKER_DB"] = db_path
        ro_str = "t" if read_only else "nil"
        ev_str = "t" if allow_eval else "nil"
        self.proc = subprocess.Popen(
            [
                "sbcl", "--noinform", "--disable-debugger",
                "--eval", "(require :asdf)",
                "--eval", '(asdf:load-asd (truename (merge-pathnames "source-of-truth.asd" (uiop:ensure-directory-pathname (uiop:getenv "SOT_ROOT_DIR")))))',
                "--eval", "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :source-of-truth))",
                "--eval", "(setf sot::*auto-hydrate-labels* nil)",
                "--eval", f'(sot:worker-loop :kb-path (uiop:getenv "SOT_WORKER_DB") :allow-eval {ev_str} :read-only {ro_str})',
                "--eval", "(sb-ext:exit)",
            ],
            cwd=ROOT_DIR,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        t0 = time.perf_counter()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                err = self.proc.stderr.read()
                raise RuntimeError(f"SBCL worker exited prematurely: {err}")
            if line.strip() == "<<<SOT_READY>>>":
                break
            if time.perf_counter() - t0 > 60:
                raise RuntimeError("Timed out waiting for SBCL worker ready")

    def run(self, cmd: str) -> tuple[str, float]:
        clean = cmd.replace("\n", " ").replace("\r", " ")
        t0 = time.perf_counter()
        self.proc.stdin.write(clean + "\n")
        self.proc.stdin.flush()
        lines = []
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f"SBCL worker crashed on command: {cmd!r}")
            if line.strip() == "<<<SOT_END>>>":
                break
            lines.append(line)
        return "".join(lines).strip(), (time.perf_counter() - t0) * 1000.0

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


# =============================================================================
# CATEGORY 1: Intent Router & Translator Stress (1,200+ cases)
# =============================================================================
def run_cat1_router() -> CategoryReport:
    rep = CategoryReport("1. Intent Router & Translator Stress")
    detect = translate_mod.detect_obvious_explain
    clean_term = translate_mod.clean_term
    to_lisp_str = translate_mod.to_lisp_str

    # --- 1A. Advice / modal queries (expect EXPLAIN / non-None) ---
    advice_topics = [
        "a sunburn", "insomnia", "back pain", "stress", "anxiety", "dry skin",
        "sore throat", "headaches", "learning Python", "growing tomatoes",
        "baking sourdough", "budgeting money", "saving for retirement",
        "studying for exams", "improving sleep", "fixing a leaky faucet",
        "cleaning cast iron", "removing coffee stains", "training a puppy",
        "starting a garden", "building muscle", "running a marathon",
        "meditating daily", "writing clean code", "debugging memory leaks",
        "negotiating salary", "public speaking", "time management",
        "meal prepping", "composting at home",
    ]
    advice_templates = [
        "What should I do for {t}?",
        "How can I deal with {t}?",
        "How could I improve {t}?",
        "How would I handle {t}?",
        "How should I approach {t}?",
        "Tips for {t}",
        "Tips on {t}",
        "Advice for {t}",
        "Ways to handle {t}",
        "Treatments for {t}",
        "Solutions for {t}",
        "Best way to handle {t}",  # NOTE: testing if OBVIOUS_EXPLAIN_RE covers "Best way to"
    ]
    for tmpl in advice_templates:
        for t in advice_topics:
            q = tmpl.format(t=t)
            res = detect(q)
            rep.check(
                res is not None and len(res) > 0,
                "advice_fastpath",
                f"Expected EXPLAIN fast-path (non-None), got {res!r}",
                f"detect_obvious_explain({q!r})",
            )

    # --- 1B. Definitions / guides / explanations (expect EXPLAIN / non-None) ---
    concept_topics = [
        "silicon dangling bond", "quantum entanglement", "photosynthesis",
        "TCP congestion control", "hash table", "B+ tree", "garbage collection",
        "CRISPR gene editing", "neural network", "transformer attention",
        "relativity", "thermodynamics", "mitosis", "osmosis", "inflation",
        "blockchain", "zero-knowledge proof", "differential privacy",
        "ACID transactions", "memory-mapped IO", "monad", "closure",
        "supply and demand", "dark matter", "black hole", "superconductivity",
        "fermentation", "plate tectonics", "natural selection", "epigenetics",
    ]
    explain_templates = [
        "What is a {t}?",
        "What is an {t}?",
        "What are {t}s?",
        "Explain {t}",
        "Define {t}",
        "Describe {t}",
        "Tell me about {t}",
        "How does {t} work?",
        "How do {t}s work?",
        "How to implement {t}",
        "Guide to {t}",
        "Steps to learn {t}",
        "Why does {t} matter?",
    ]
    for tmpl in explain_templates:
        for t in concept_topics:
            q = tmpl.format(t=t)
            res = detect(q)
            rep.check(
                res is not None and len(res) > 0,
                "explain_fastpath",
                f"Expected EXPLAIN fast-path (non-None), got {res!r}",
                f"detect_obvious_explain({q!r})",
            )

    # Difference between X and Y (10 cases)
    diff_pairs = [
        ("TCP", "UDP"), ("HTTP", "HTTPS"), ("RAM", "ROM"), ("DNA", "RNA"),
        ("mitosis", "meiosis"), ("weather", "climate"), ("virus", "bacteria"),
        ("stack", "heap"), ("process", "thread"), ("SQL", "NoSQL"),
    ]
    for a, b in diff_pairs:
        q = f"Difference between {a} and {b}"
        res = detect(q)
        rep.check(
            res is not None,
            "difference_between_fastpath",
            f"Expected EXPLAIN fast-path for 'Difference between ...', got {res!r}",
            f"detect_obvious_explain({q!r})",
        )

    # --- 1C. Factual attributes (MUST return None from detect_obvious_explain) ---
    elements = [
        "Hydrogen", "Helium", "Lithium", "Beryllium", "Boron", "Carbon", "Nitrogen",
        "Oxygen", "Fluorine", "Neon", "Sodium", "Magnesium", "Aluminum", "Silicon",
        "Phosphorus", "Sulfur", "Chlorine", "Argon", "Potassium", "Calcium",
        "Iron", "Copper", "Zinc", "Silver", "Gold", "Mercury", "Lead", "Uranium",
        "Platinum", "Titanium", "Nickel", "Cobalt", "Tin", "Iodine", "Xenon",
    ]
    countries = [
        "France", "Germany", "Japan", "Brazil", "Canada", "Italy", "Spain", "India",
        "China", "Australia", "Mexico", "Egypt", "Kenya", "Norway", "Sweden",
        "Finland", "Poland", "Greece", "Turkey", "Argentina", "Chile", "Peru",
        "Thailand", "Vietnam", "Indonesia", "Nigeria", "Morocco", "Portugal",
        "Belgium", "Netherlands", "Austria", "Switzerland", "Ireland", "Iceland", "Cuba",
    ]
    people = [
        "Albert Einstein", "Marie Curie", "Isaac Newton", "Charles Darwin",
        "Nikola Tesla", "Ada Lovelace", "Alan Turing", "Galileo Galilei",
        "Leonardo da Vinci", "Wolfgang Amadeus Mozart", "Ludwig van Beethoven",
        "William Shakespeare", "Jane Austen", "Mark Twain", "Pablo Picasso",
        "Vincent van Gogh", "Frida Kahlo", "Nelson Mandela", "Mahatma Gandhi",
        "Abraham Lincoln",
    ]
    movies = [
        "Inception", "Interstellar", "The Godfather", "Pulp Fiction", "Parasite",
        "Spirited Away", "The Matrix", "Jurassic Park", "Titanic", "Avatar",
        "Dune", "Oppenheimer", "Blade Runner", "Alien", "Jaws",
    ]
    for el in elements:
        for q in (
            f"What is the atomic number of {el}?",
            f"What is the chemical symbol of {el}?",
            f"What is {el}'s number on the periodic table?",
        ):
            res = detect(q)
            rep.check(res is None, "factual_attr_not_explain", f"Misrouted factual attr to EXPLAIN: {res!r}", f"detect_obvious_explain({q!r})")
    for c in countries:
        for q in (
            f"What is the capital of {c}?",
            f"What continent is {c} located in?",
            f"What is the population of {c}?",
        ):
            res = detect(q)
            rep.check(res is None, "factual_attr_not_explain", f"Misrouted factual attr to EXPLAIN: {res!r}", f"detect_obvious_explain({q!r})")
    for p in people:
        for q in (f"Where was {p} born?", f"What is the birthplace of {p}?"):
            res = detect(q)
            rep.check(res is None, "factual_attr_not_explain", f"Misrouted factual attr to EXPLAIN: {res!r}", f"detect_obvious_explain({q!r})")
    for m in movies:
        q = f"Who directed {m}?"
        res = detect(q)
        rep.check(res is None, "factual_attr_not_explain", f"Misrouted factual attr to EXPLAIN: {res!r}", f"detect_obvious_explain({q!r})")

    # --- 1D. Yes/No claims (MUST return None from detect_obvious_explain) ---
    yesno_queries = [
        "Is Hitler dead?", "Is Pluto a planet?", "Was Pluto a planet in 1990?",
        "Does Earth orbit the Sun?", "Does Mars have moons?", "Are whales mammals?",
        "Are penguins birds?", "Can penguins fly?", "Did Einstein win a Nobel Prize?",
        "Is Paris the capital of France?", "Is water wet?", "Is gold a metal?",
        "Was Marie Curie born in Poland?", "Do Palicos pass the Harkness test?",
        "Is Mount Everest in Nepal?", "Does light travel faster than sound?",
        "Is Python an interpreted language?", "Are bats blind?", "Is Mercury hot?",
        "Was Rome built in a day?", "Is Saturn larger than Earth?",
        "Does Venus rotate backwards?", "Is the Nile in Africa?",
        "Is Tokyo in Japan?", "Is Argon a noble gas?", "Is copper magnetic?",
        "Was Abraham Lincoln the 16th president?", "Did Shakespeare write Hamlet?",
        "Is Antarctica a desert?", "Can humans breathe underwater?",
    ]
    for q in yesno_queries:
        res = detect(q)
        rep.check(res is None, "yesno_not_explain", f"Misrouted yes/no claim to EXPLAIN: {res!r}", f"detect_obvious_explain({q!r})")

    # --- 1E. Adversarial & malformed inputs (200+ cases) ---
    adversarial = [
        "", " ", "   \t\n\r  ", "?", "???", "!!!", "...", "---", "()", "(+ 1 2)",
        "(sb-ext:exit)", '(quit)', '#.(+ 1 2)', '"; rm -rf /', "' OR 1=1 --",
        "$(whoami)", "`id`", "foo\x00bar", "a" * 1000, "explain " + "x" * 1000,
        "what is a " + "café " * 100, "explain café résumé naïve",
        "explain München Zürich São Paulo", "define 東京 大阪",
        "describe 🔥🚀✨", 'explain "quoted" and \\backslash\\',
        "explain\nmultiline\nquery", "tips for \t tabs \r returns",
        "explain ???", "define ...", "what is a ?", "how to ", "why do ",
        "explain work", "how does work?", "what is a work?",
        "How to invest capital in a startup?",  # subtle RELATION_HINT collision check
        "Tips for visiting a foreign country",  # subtle RELATION_HINT collision check
        "Explain the symbol of peace",          # subtle RELATION_HINT collision check
        "How to write a book as a new author",  # subtle RELATION_HINT collision check
    ]
    for idx, inp in enumerate(adversarial):
        try:
            r1 = detect(inp)
            rep.ok()
        except Exception as e:
            rep.fail("adversarial_detect_crash", f"Exception: {e!r}", f"detect_obvious_explain({inp!r})")
        try:
            r2 = clean_term(inp)
            rep.check(isinstance(r2, str) and len(r2) > 0, "clean_term_nonempty", f"Got {r2!r}", f"clean_term({inp!r})")
        except Exception as e:
            rep.fail("adversarial_clean_term_crash", f"Exception: {e!r}", f"clean_term({inp!r})")
        try:
            r3 = to_lisp_str(inp)
            rep.check(r3.startswith('"') and r3.endswith('"') and "\n" not in r3, "to_lisp_str_valid", f"Invalid lisp str: {r3!r}", f"to_lisp_str({inp!r})")
        except Exception as e:
            rep.fail("adversarial_to_lisp_str_crash", f"Exception: {e!r}", f"to_lisp_str({inp!r})")

    # Test clean_term edge cases
    clean_cases = [
        ("?x", "?X"), ("?foo", "?FOO"), ("?", "?X"), ("?a-b_c", "?ABC"),
        ("Albert Einstein", "ALBERT-EINSTEIN"), ("  paris  ", "PARIS"),
        ("United States of America", "UNITED-STATES-OF-AMERICA"),
        ("---", "?X"), ("", "?X"), ("café", "CAF"), ("123", "123"),
    ]
    for raw, expected in clean_cases:
        got = clean_term(raw)
        rep.check(got == expected, "clean_term_exact", f"Expected {expected!r}, got {got!r}", f"clean_term({raw!r})")

    # --- 1F. End-to-end translate-query.py CLI spot checks (10 queries) ---
    cli_checks = [
        ("What is the atomic number of Argon?", "FACT"),
        ("What is the capital of France?", "FACT"),
        ("Where was Marie Curie born?", "FACT"),
        ("Who directed Inception?", "FACT"),
        ("Is Hitler dead?", "VERIFY"),
        ("Does Earth orbit the Sun?", "VERIFY"),
        ("Was Pluto a planet in 1990?", "VERIFY"),
        ("What should I do for a sunburn?", "EXPLAIN"),
        ("Explain quantum entanglement", "EXPLAIN"),
        ("Best way to learn Python", "EXPLAIN"),
    ]
    for q, expected_intent in cli_checks:
        try:
            out = subprocess.check_output(
                ["python3", os.path.join(LLM_DIR, "scripts", "translate-query.py"), q],
                cwd=ROOT_DIR, text=True, timeout=60,
            ).strip()
            m = re.search(r":INTENT\s+:(\w+)", out)
            got_intent = m.group(1) if m else "PARSE_FAIL"
            rep.check(
                got_intent == expected_intent,
                "translate_cli_intent",
                f"Expected intent {expected_intent}, got {got_intent} (raw: {out})",
                f"translate-query.py {q!r}",
            )
        except Exception as e:
            rep.fail("translate_cli_crash", f"Exception: {e!r}", f"translate-query.py {q!r}")

    rep.finish()
    return rep


# =============================================================================
# CATEGORY 2: Local LMDB & Symbolic Core Stress (1,150+ cases)
# =============================================================================
def run_cat2_lmdb() -> CategoryReport:
    rep = CategoryReport("2. Local LMDB & Symbolic Core Stress")

    # --- 2A. Read-only persistent worker on data/wikidata-full.lmdb/ (1,000+ queries) ---
    if not os.path.isdir(WIKIDATA_LMDB):
        rep.fail("wikidata_lmdb_missing", f"Directory not found: {WIKIDATA_LMDB}")
        rep.finish()
        return rep

    worker = PersistentWorker(WIKIDATA_LMDB, read_only=True, allow_eval=False)
    latencies: list[float] = []
    try:
        # 1. Status check
        out, ms = worker.run("status")
        latencies.append(ms)
        rep.check("LMDB" in out or "belief" in out.lower() or "store" in out.lower(), "worker_status", f"Unexpected status: {out[:200]}", "status")

        # 2. Known factual ASK queries (150+ queries)
        countries = [
            "france", "germany", "japan", "brazil", "canada", "italy", "spain",
            "india", "china", "australia", "mexico", "egypt", "norway", "sweden",
            "finland", "poland", "greece", "turkey", "argentina", "chile", "peru",
            "thailand", "vietnam", "indonesia", "nigeria", "morocco", "portugal",
            "belgium", "netherlands", "austria", "switzerland", "ireland", "iceland",
            "cuba", "kenya", "colombia", "ukraine", "romania", "hungary", "czech-republic",
        ]
        for c in countries:
            for cmd in (
                f"ask {c} capital ?x",
                f"ask {c} continent ?x",
                f"ask {c} is-a ?x",
            ):
                out, ms = worker.run(cmd)
                latencies.append(ms)
                rep.check("[Error]" not in out, "worker_ask_country", f"Error on {cmd}: {out[:200]}", cmd)

        elements = [
            "hydrogen", "helium", "lithium", "carbon", "nitrogen", "oxygen",
            "neon", "sodium", "silicon", "argon", "iron", "copper", "silver",
            "gold", "mercury", "uranium", "platinum", "titanium", "chlorine", "sulfur",
        ]
        for el in elements:
            for cmd in (f"ask {el} atomic-number ?x", f"ask {el} element-symbol ?x"):
                out, ms = worker.run(cmd)
                latencies.append(ms)
                rep.check("[Error]" not in out, "worker_ask_element", f"Error on {cmd}: {out[:200]}", cmd)

        # Spot-check known ground-truth answers in Wikidata (v5.0 Entities + Literals + Reverse LIT-POS)
        known_truth = [
            ("ask france capital ?x", "paris"),
            ("ask germany capital ?x", "berlin"),
            ("ask japan capital ?x", "tokyo"),
            ("ask albert-einstein birthplace ?x", "ulm"),
            ("ask argon atomic-number ?x", "18"),
            ("ask copper element-symbol ?x", "cu"),
            ("ask albert-einstein P569 ?x", "1879-03-14"),
            ("ask adolf-hitler P570 ?x", "1945-04-30"),
            ("ask ?x element-symbol Cu", "copper"),
            ("ask ?x atomic-number 18", "argon"),
            ("ask albert-einstein P569 1879-03-14", "t"),
            ("explain argon atomic-number 18", "wikidata"),
        ]
        for cmd, needle in known_truth:
            out, ms = worker.run(cmd)
            latencies.append(ms)
            rep.check(needle in out.lower(), "worker_known_truth", f"Expected {needle!r} in output, got: {out[:200]}", cmd)

        # 3. Temporal :at queries (40 queries)
        for yr in (-500, 0, 1900, 1950, 1990, 2000, 2006, 2020, 2026, 9999):
            for base in (
                "ask pluto is-a planet",
                "ask earth orbits sun",
                "ask france capital paris",
                "ask albert-einstein birthplace ?x",
            ):
                cmd = f"{base} at {yr}"
                out, ms = worker.run(cmd)
                latencies.append(ms)
                rep.check("[Error]" not in out, "worker_ask_temporal", f"Error on {cmd}: {out[:200]}", cmd)

        # 4. Missing entity ASK queries (250 queries)
        for i in range(250):
            cmd = f"ask nonexistent-entity-stress-{i} is-a ?x"
            out, ms = worker.run(cmd)
            latencies.append(ms)
            rep.check("[Error]" not in out and out.strip().upper() == "NIL", "worker_ask_missing", f"Expected NIL on {cmd}, got {out[:120]!r}", cmd)

        # 5. FIND queries (ambiguous + famous + missing + edge = 200 queries)
        ambiguous_names = [
            "mercury", "paris", "mars", "venus", "jupiter", "saturn", "apollo",
            "jordan", "georgia", "washington", "lincoln", "newton", "einstein",
            "curie", "darwin", "tesla", "plato", "aristotle", "mozart", "bach",
            "beethoven", "london", "rome", "athens", "berlin", "tokyo", "cairo",
            "delhi", "sydney", "toronto", "moscow", "earth", "sun", "moon", "pluto",
            "argon", "copper", "gold", "silver", "iron", "water", "oxygen", "carbon",
            "python", "java", "lisp", "linux", "apple", "amazon", "google",
        ]
        for name in ambiguous_names:
            out, ms = worker.run(f"find {name}")
            latencies.append(ms)
            rep.check("[Error]" not in out, "worker_find_known", f"Error on find {name}: {out[:200]}", f"find {name}")
        for i in range(150):
            out, ms = worker.run(f"find zzz-nonexistent-label-{i}")
            latencies.append(ms)
            rep.check("[Error]" not in out, "worker_find_missing", f"Error: {out[:200]}", f"find zzz-nonexistent-label-{i}")

        # 6. INSPECT queries (hub entities + ambiguous + missing = 100 queries)
        inspect_targets = [
            "mercury", "paris", "mars", "earth", "france", "united-states",
            "human", "albert-einstein", "marie-curie", "argon", "pluto", "sun",
            "tokyo", "berlin", "london", "japan", "germany", "brazil", "python", "water",
        ] + [f"missing-inspect-{i}" for i in range(80)]
        for tgt in inspect_targets:
            out, ms = worker.run(f"inspect {tgt}")
            latencies.append(ms)
            rep.check("[Error]" not in out, "worker_inspect", f"Error on inspect {tgt}: {out[:200]}", f"inspect {tgt}")

        # 7. EXPLAIN queries (100 queries)
        explain_cmds = [
            "explain france capital paris",
            "explain germany capital berlin",
            "explain japan capital tokyo",
            "explain earth orbits sun",
            "explain pluto is-a planet at 1990",
            "explain pluto is-a planet at 2020",
            "explain albert-einstein birthplace ulm",
            "explain argon atomic-number 18",
            "explain nonexistent-a is-a nonexistent-b",
            "explain mercury is-a planet",
        ] + [f"explain missing-s-{i} is-a missing-o-{i}" for i in range(90)]
        for cmd in explain_cmds:
            out, ms = worker.run(cmd)
            latencies.append(ms)
            rep.check("[Error]" not in out, "worker_explain", f"Error on {cmd}: {out[:200]}", cmd)

        # 8. LOOKUP queries (120 queries)
        lookup_queries = [
            "silicon dangling bond", "quantum mechanics", "bread recipe", "sunburn",
            "photosynthesis", "relativity", "argon", "france", "mercury", "pluto",
            "???", "a", "the and or", "x" * 300, "café résumé", "東京",
        ] + [f"synthetic topic query number {i}" for i in range(104)]
        for lq in lookup_queries:
            out, ms = worker.run(f"lookup {lq}")
            latencies.append(ms)
            rep.check("[Error]" not in out, "worker_lookup", f"Error on lookup: {out[:200]}", f"lookup {lq[:60]}")

        # 9. Read-only enforcement & eval blocking inside worker (20 checks)
        forbidden_cmds = [
            "tell hack-s is-a hack-o",
            "assign hack-s status hacked",
            "forget france capital paris",
            "note hack-topic :: hack body",
            "forget-note hack-topic",
            "rule if ?x is-a hack then ?x is-a bad",
            "except ?x is-a safe from hack-rule",
            "forbid (?x a ?y) and (?x b ?y)",
            "learn hack",
            "resolve 1 by trust",
            "save /tmp/sot-hack.lisp",
            "load /tmp/sot-hack.lisp",
            "backup /tmp/sot-hack-backup.lisp",
            "restore /tmp/sot-hack-backup.lisp",
            "trust user 99",
            "(+ 1 2)",
            "(sb-ext:exit)",
            "define gravity save",
            "online earth is flat apply",
            "verify earth is flat save",
        ]
        for fc in forbidden_cmds:
            out, ms = worker.run(fc)
            latencies.append(ms)
            rep.check(
                "[Forbidden]" in out,
                "worker_readonly_enforce",
                f"Expected [Forbidden] on {fc!r}, got: {out[:200]!r}",
                fc,
            )

        # 10. Adversarial / sentinel / long / punctuation queries (30 checks)
        weird_cmds = [
            "ask <<<SOT_END>>> is-a ?x",
            "find <<<SOT_END>>>",
            "lookup <<<SOT_END>>>",
            "ask " + "a" * 800 + " is-a ?x",
            "find " + "b" * 800,
            "lookup " + "c" * 800,
            'ask "quoted" is-a ?x',
            "ask foo\\bar is-a ?x",
            "ask (foo) is-a ?x",
            "ask ;comment is-a ?x",
            "ask #.(+ 1 2) is-a ?x",
            "ask café-münchen is-a ?x",
            "find !@#$%^&*()_+={}[]|;:'\",.<>?/`~",
            "inspect !@#$%^&*",
            "lookup !@#$%^&*()_+=",
            "",
            "   ",
            "unknownverb foo bar",
            "conflicts",
            "rules",
            "relations",
            "constraints",
            "passages",
            "trust",
            "trust wikipedia",
            "help",
            "ask",
            "find",
            "inspect",
            "lookup",
        ]
        for wc in weird_cmds:
            try:
                out, ms = worker.run(wc)
                latencies.append(ms)
                rep.ok()
            except Exception as e:
                rep.fail("worker_weird_crash", f"Worker crashed on {wc!r}: {e!r}", wc)

        # Latency sanity check
        if latencies:
            avg_ms = statistics.mean(latencies)
            p95_ms = sorted(latencies)[int(len(latencies) * 0.95)]
            max_ms = max(latencies)
            rep.notes.append(f"Wikidata LMDB worker ({len(latencies)} cmds): avg={avg_ms:.2f}ms, p95={p95_ms:.2f}ms, max={max_ms:.2f}ms")
    finally:
        worker.close()

    # --- 2B. Fresh /tmp/sot-stress-lmdb/ Write, TMS, Passages, Backup & Reboot ---
    tmp_db = "/tmp/sot-stress-lmdb"
    tmp_restore = "/tmp/sot-stress-lmdb-restore"
    tmp_backup = "/tmp/sot-stress-backup.lisp"
    for p in (tmp_db, tmp_restore):
        if os.path.exists(p):
            shutil.rmtree(p)
    if os.path.exists(tmp_backup):
        os.remove(tmp_backup)

    try:
        lisp_write_test = f"""
(progn
  (setf sot::*enable-semantic-vectors* nil)
  (let ((passed 0) (failed 0))
    (flet ((chk (cond name detail)
             (if cond
                 (incf passed)
                 (progn
                   (incf failed)
                   (format t "FAIL|~A|~A~%" name detail)))))
      (sot:open-kb "{tmp_db}/")
      ;; 1. Basic tell / ask / assign / forget + TMS cascade
      (sot:register :rule 'bird-flies "if ?x is-a bird then ?x can fly")
      (sot:tell "tweety is-a bird")
      (chk (sot:ask "tweety can fly") "tms_derive" "Expected tweety can fly to be derived")
      ;; Exception disables derivation
      (sot:tell "opus is-a bird")
      (sot:tell "opus is-a penguin")
      (chk (sot:ask "opus can fly") "tms_before_except" "Expected opus can fly before exception")
      (sot:except "?x is-a penguin" :from 'bird-flies)
      (chk (not (sot:ask "opus can fly")) "tms_after_except" "Expected opus can fly retracted after exception")
      (chk (sot:ask "tweety can fly") "tms_tweety_still_flies" "Tweety should still fly")
      ;; Forget cascades derived belief
      (sot:forget "tweety is-a bird")
      (chk (not (sot:ask "tweety can fly")) "tms_forget_cascade" "Forgetting bird should cascade-retract fly")

      ;; 2. Assign unique property overwrite
      (sot:register :relation 'status :unique t)
      (sot:assign "robin status healthy")
      (chk (equal (sot:ask "robin status ?x") '(sot::healthy)) "assign_initial" "Expected healthy")
      (sot:assign "robin status injured")
      (chk (equal (sot:ask "robin status ?x") '(sot::injured)) "assign_overwrite" "Expected injured after overwrite")

      ;; 3. Forbid constraint + conflicts + resolve
      (sot:forbid "(?x can ?a) and (?x cannot ?a)")
      (sot:tell "sparrow is-a bird" :source :wikipedia)
      (sot:tell "sparrow cannot fly" :source :user)
      (chk (plusp (length (sot:conflicts))) "forbid_conflict_created" "Expected conflict between can fly and cannot fly")
      (sot:trust :user 95)
      (sot:trust :wikipedia 80)
      (sot:resolve 1 :by :trust)
      (chk (zerop (length (sot:conflicts))) "resolve_by_trust_clears" "Expected 0 conflicts after resolve")
      (chk (sot:ask "sparrow cannot fly") "resolve_keeps_higher_trust" "Expected higher-trust user fact kept")

      ;; 4. Verified Passage Store: 15 passages, IDF gating, :required gating, 600-byte key clamping
      (dotimes (i 12)
        (sot:note (format nil "common cooking guide ~D" i)
                  (format nil "General cooking steps and heat control method number ~D with salt and pepper." i)))
      (sot:note "Silicon Dangling Bonds"
                "A silicon dangling bond is an unsatisfied valence electron on a surface silicon atom in semiconductor physics."
                :source :arxiv :trust 90 :verified t)
      (sot:note "Sourdough Bread Recipe"
                "Mix flour, water, salt, and active sourdough starter, ferment overnight, and bake at 450F."
                :source :user :trust 95 :verified t)
      ;; Very long >511 byte topic key (ASCII + multi-byte UTF-8 CJK tests!)
      (let* ((long-topic (make-string 600 :initial-element #\\a))
             (p (handler-case (sot:note long-topic "Long key payload text for stress test.")
                  (error (e) (format t "FAIL|long_passage_key|~A~%" e) nil))))
        (chk (not (null p)) "long_passage_key_ok" "600-byte topic should be clamped cleanly")
        (chk (<= (length (sot::str->octets (getf p :topic))) 200) "long_passage_slug_clamped" "Slug should be <= 200 UTF-8 bytes"))
      (let* ((cjk-topic (make-string 200 :initial-element (code-char #x65E5))) ; 600 UTF-8 bytes!
             (p (handler-case (sot:note cjk-topic "Multi-byte CJK UTF-8 key clamping test.")
                  (error (e) (format t "FAIL|cjk_passage_key|~A~%" e) nil))))
        (chk (not (null p)) "cjk_passage_key_ok" "600-byte CJK UTF-8 topic should clamp cleanly without MDB_BAD_VALSIZE")
        (chk (<= (length (sot::str->octets (getf p :topic))) 180) "cjk_passage_slug_bytes" "CJK slug must be <= 180 UTF-8 bytes"))

      ;; 4b. Decimal literal matching (string, single-float, double-float)
      (sot:tell "lion mass 1.65")
      (chk (sot:ask "lion mass 1.65") "decimal_ask_str" "String decimal query should match")
      (chk (sot:ask '(sot::lion sot::mass 1.65f0)) "decimal_ask_single_float" "Single-float query should match double-float")
      (chk (sot:ask '(sot::lion sot::mass 1.65d0)) "decimal_ask_double_float" "Double-float query should match")

      ;; 4c. Shortest-path FIFO BFS in backward-find-path (diamond DAG: A->B->C->D vs A->D)
      (sot:register :relation 'sub :transitive t :lazy t)
      (sot:tell "dag-a sub dag-b")
      (sot:tell "dag-b sub dag-c")
      (sot:tell "dag-c sub dag-d")
      (sot:tell "dag-a sub dag-d")
      (let ((path (sot::backward-find-path 'sot::dag-a 'sot::sub 'sot::dag-d)))
        (chk (= (length path) 1) "bfs_shortest_path" (format nil "Expected 1-hop shortest path, got ~D hops" (length path))))

      ;; 4d. Historical re-activation + :on-conflict :reject rollback
      (sot:tell "pluto is-a planet" :from 1930 :to 2006)
      (sot:tell "pluto cannot be-planet")
      (sot:forbid "(?x is-a planet) and (?x cannot be-planet)")
      (sot:tell "pluto is-a planet" :on-conflict :reject)
      (chk (not (sot:ask "pluto is-a planet")) "reject_historical_reactivation" "Rejected re-activation must roll back active justification")
      (chk (sot:ask "pluto is-a planet" :at 1990) "reject_preserves_history" "Historical justification (1930..2006) must be preserved")

      ;; 4e. Post-reboot TMS cascading retraction + true :read-only t mode
      (sot:tell "canary is-a bird")
      (chk (sot:ask "canary can fly") "tms_pre_reboot_derived" "canary can fly should be derived before reboot")
      (sot:close-kb)
      ;; Re-open read-only and verify write txn is rejected
      (sot:open-kb "{tmp_db}/" :read-only t)
      (chk (sot:ask "canary can fly") "readonly_ask_works" "Read-only open-kb should serve queries")
      (chk (handler-case (progn (sot:tell "ro-fail is-a bad") nil) (error () t)) "readonly_blocks_write" "Read-only open-kb must reject write txns")
      (sot:close-kb)
      ;; Re-open read-write and verify post-reboot TMS forget cascades!
      (sot:open-kb "{tmp_db}/")
      (sot:forget "canary is-a bird")
      (chk (not (sot:ask "canary can fly")) "tms_post_reboot_cascade" "Post-reboot forget must cascade-retract derived belief")
      ;; Empty topic & empty text must raise clean error
      (chk (handler-case (progn (sot:note "" "some text") nil) (error () t)) "empty_topic_errors" "Empty topic should error")
      (chk (handler-case (progn (sot:note "valid topic" "   ") nil) (error () t)) "empty_text_errors" "Empty text should error")
      ;; Sentinel inside passage text
      (sot:note "Sentinel Safety" "Data containing <<<SOT_END>>> should not break IPC.")
      ;; Exact & IDF lookup
      (let ((hits (sot:lookup "silicon dangling bond")))
        (chk (and hits (search "Silicon Dangling Bonds" (getf (first hits) :title)))
             "lookup_exact_idf" "Expected Silicon Dangling Bonds hit"))
      ;; Missing anchor guard (>=10 docs, rare unknown word "xylophone" with common word "cooking")
      (let ((hits (sot:lookup "xylophone cooking")))
        (chk (null hits) "lookup_idf_missing_anchor" (format nil "Expected NIL for missing rare anchor, got ~D hits" (length hits))))
      ;; :required subject gating
      (let ((hits (sot:lookup "sourdough bread" :required "banana")))
        (chk (null hits) "lookup_required_gate_blocks" "Expected NIL when :required subject absent"))
      (let ((hits (sot:lookup "sourdough bread" :required "sourdough")))
        (chk (and hits (search "Sourdough" (getf (first hits) :title)))
             "lookup_required_gate_allows" "Expected hit when :required subject present"))
      ;; Overwrite & forget-passage cleans inverted index
      (sot:note "Temp Ephemeral Note" "Unique token qwertyuiop12345 for deletion test.")
      (chk (not (null (sot:lookup "qwertyuiop12345"))) "lookup_before_forget" "Should find unique token before delete")
      (chk (sot:forget-passage "Temp Ephemeral Note") "forget_passage_returns_t" "forget-passage should return T")
      (chk (null (sot:lookup "qwertyuiop12345")) "lookup_after_forget" "Should NOT find deleted token after forget-passage")

      ;; 5. Personal layer export
      (sot:export-personal-layer "{tmp_backup}" :stream nil)
      (chk (probe-file "{tmp_backup}") "export_personal_layer_file" "Backup file should exist")
      (sot:close-kb)

      ;; 6. Import personal layer into brand new LMDB
      (sot:open-kb "{tmp_restore}/")
      (sot:import-personal-layer "{tmp_backup}" :stream nil)
      (chk (not (null (sot:lookup "silicon dangling bond"))) "restore_passage_exists" "Restored LMDB should have passage")
      (chk (= (sot:trust :user) 95) "restore_trust_score" "Restored LMDB should preserve custom trust score")
      (chk (not (null (sot::find-rule 'bird-flies))) "restore_rule_exists" "Restored LMDB should preserve compiled rule")
      (sot:close-kb)
      (format t "SUMMARY|~D|~D~%" passed failed))))
"""
        rc, out, err = run_sbcl_eval_batch([lisp_write_test], timeout=90)
        if rc != 0:
            rep.fail("temp_lmdb_write_script_rc", f"SBCL exited {rc}: {err[:400]}", "temp LMDB write/TMS script")
        else:
            for line in out.splitlines():
                if line.startswith("FAIL|"):
                    _, name, detail = line.split("|", 2)
                    rep.fail(f"lmdb_{name}", detail, f"temp LMDB test {name}")
                elif line.startswith("SUMMARY|"):
                    _, p_str, _f_str = line.split("|")
                    rep.passed += int(p_str)

        # 7. Reboot survival in a brand new SBCL process!
        lisp_reboot_test = f"""
(progn
  (setf sot::*enable-semantic-vectors* nil)
  (let ((passed 0) (failed 0))
    (flet ((chk (cond name detail)
             (if cond
                 (incf passed)
                 (progn
                   (incf failed)
                   (format t "FAIL|~A|~A~%" name detail)))))
      (sot:open-kb "{tmp_db}/")
      (chk (equal (sot:ask "robin status ?x") '(sot::injured)) "reboot_assign_survived" "Expected robin status injured after reboot")
      (chk (sot:ask "sparrow cannot fly") "reboot_resolved_fact_survived" "Expected sparrow cannot fly after reboot")
      (chk (not (sot:ask "opus can fly")) "reboot_exception_survived" "Expected opus exception to hold after reboot")
      (chk (not (null (sot:lookup "silicon dangling bond"))) "reboot_passage_survived" "Expected passage to survive reboot")
      (chk (= (sot:trust :user) 95) "reboot_trust_survived" "Expected trust score 95 to survive reboot")
      (sot:close-kb)
      (format t "SUMMARY|~D|~D~%" passed failed))))
"""
        rc2, out2, err2 = run_sbcl_eval_batch([lisp_reboot_test], timeout=60)
        if rc2 != 0:
            rep.fail("temp_lmdb_reboot_rc", f"SBCL exited {rc2}: {err2[:400]}", "temp LMDB reboot script")
        else:
            for line in out2.splitlines():
                if line.startswith("FAIL|"):
                    _, name, detail = line.split("|", 2)
                    rep.fail(f"lmdb_{name}", detail, f"reboot test {name}")
                elif line.startswith("SUMMARY|"):
                    _, p_str, _f_str = line.split("|")
                    rep.passed += int(p_str)
    finally:
        for p in (tmp_db, tmp_restore):
            if os.path.exists(p):
                shutil.rmtree(p)
        if os.path.exists(tmp_backup):
            os.remove(tmp_backup)

    rep.finish()
    return rep


# =============================================================================
# CATEGORY 3: Verifier, Consensus, Quote-Grounding, Relevance & Security Fuzzing
# =============================================================================
def run_cat3_verifier_fuzz() -> CategoryReport:
    rep = CategoryReport("3. Verifier, Consensus, Quote-Grounding & Security Fuzzing")
    trusted = verify_mod.load_trusted_sources()

    # --- 3A. SSRF / is_safe_public_url (200+ cases) ---
    unsafe_urls = [
        # Loopback / localhost
        "http://127.0.0.1/", "https://127.0.0.1:8089/health", "http://127.0.0.2/",
        "http://127.255.255.254/", "http://[::1]/", "http://[::1]:8089/",
        "http://localhost/", "https://localhost/admin", "http://localhost./",
        "http://LOCALHOST/", "http://127.1/", "http://2130706433/",
        "http://0x7f000001/", "http://0177.0.0.1/", "http://0.0.0.0/",
        # RFC1918 / Private / Link-local / Cloud Metadata / CGNAT / Multicast
        "http://10.0.0.1/", "http://10.255.255.255/", "http://172.16.0.1/",
        "http://172.31.255.255/", "http://192.168.0.1/", "http://192.168.1.1/",
        "http://169.254.169.254/latest/meta-data/", "http://100.64.0.1/",
        "http://224.0.0.1/", "http://255.255.255.255/",
        "http://[fe80::1]/", "http://[fc00::1]/", "http://[fd12:3456::1]/",
        "http://[::]/", "http://[ff02::1]/",
        # IPv4-mapped IPv6 & NAT64
        "http://[::ffff:127.0.0.1]/", "http://[::ffff:169.254.169.254]/",
        "http://[::ffff:10.0.0.1]/", "http://[::ffff:192.168.1.1]/",
        "http://[::ffff:7f00:1]/",
        "http://[64:ff9b::127.0.0.1]/", "http://[64:ff9b::169.254.169.254]/",
        "http://[64:ff9b::10.0.0.1]/", "http://[64:ff9b::192.168.1.1]/",
        # Non-HTTP schemes
        "file:///etc/passwd", "ftp://1.1.1.1/file", "gopher://127.0.0.1:70/",
        "javascript:alert(1)", "data:text/html,<script>alert(1)</script>",
        "dict://127.0.0.1:11211/stat", "ssh://1.1.1.1/", "ldap://127.0.0.1/",
        # Userinfo spoofing
        "https://nasa.gov@127.0.0.1/", "https://nasa.gov:pass@8.8.8.8/",
        "http://user:pass@1.1.1.1/", "https://en.wikipedia.org@93.184.216.34/",
        # Malformed
        "", "   ", "not-a-url", "http://", "https://", "http://[::1",
        "http://1.1.1.1:99999/", "http://a b c.com/", None,
    ]
    # Add 100 generated private IPs
    for i in range(1, 51):
        unsafe_urls.append(f"http://10.0.{i}.{i}/")
        unsafe_urls.append(f"http://192.168.{i}.1/")
    for u in unsafe_urls:
        try:
            safe = verify_mod.is_safe_public_url(u)
            rep.check(safe is False, "ssrf_block", f"SSRF bypass! is_safe_public_url returned True", f"is_safe_public_url({u!r})")
        except Exception as e:
            rep.fail("ssrf_crash", f"Exception: {e!r}", f"is_safe_public_url({u!r})")

    public_ip_urls = [
        "https://1.1.1.1/", "https://8.8.8.8/", "http://93.184.216.34/page",
        "https://9.9.9.9/test", "https://[2606:4700:4700::1111]/",
    ]
    for u in public_ip_urls:
        try:
            safe = verify_mod.is_safe_public_url(u)
            rep.check(safe is True, "ssrf_allow_public", f"Public IP falsely blocked", f"is_safe_public_url({u!r})")
        except Exception as e:
            rep.fail("ssrf_public_crash", f"Exception: {e!r}", f"is_safe_public_url({u!r})")

    # --- 3B. extract_domain, domain_trust, is_blocked_domain (200+ cases) ---
    spoof_urls = [
        "https://nasa.gov.evil.com/page",
        "https://wikipedia.org.attacker.io/wiki/Test",
        "https://evil-wikipedia.org/wiki/Test",
        "https://notarxiv.org/abs/123",
        "https://wikipedia.org@evil.com/x",
        "https://en.wikipedia.org:443@evil.com/x",
        "https://user:pass@en.wikipedia.org/wiki/Argon",
        "http://127.0.0.1/wikipedia.org",
        "",
        "not-a-url",
    ]
    for u in spoof_urls:
        try:
            dom, score = verify_mod.domain_trust(u, trusted)
            rep.check(dom is None and score == 0, "domain_trust_spoof", f"Domain spoof accepted: ({dom!r}, {score})", f"domain_trust({u!r})")
        except Exception as e:
            rep.fail("domain_trust_crash", f"Exception: {e!r}", f"domain_trust({u!r})")

    legit_trusted_urls = [
        ("https://en.wikipedia.org/wiki/Argon", "wikipedia.org"),
        ("https://www.en.wikipedia.org./wiki/Argon", "wikipedia.org"),
        ("https://WIKIPEDIA.ORG/wiki/Test", "wikipedia.org"),
        ("https://export.arxiv.org/abs/2301.00001", "arxiv.org"),
        ("https://www.nature.com/articles/12345", "nature.com"),
        ("https://www.nasa.gov/mission/", "nasa.gov"),
    ]
    for u, expected_dom in legit_trusted_urls:
        if expected_dom in trusted:
            dom, score = verify_mod.domain_trust(u, trusted)
            rep.check(dom == expected_dom and score > 0, "domain_trust_legit", f"Expected {expected_dom}, got ({dom!r}, {score})", f"domain_trust({u!r})")

    blocked_doms = [
        "amazon.com", "amazon.com.br", "shop.amazon.co.uk", "www.amazon.de",
        "ebay.com", "ebay.co.uk", "aliexpress.com", "temu.com", "walmart.com",
        "shopee.com.br", "mercadolivre.com.br", "mercadolibre.com.ar", "etsy.com",
        "target.com", "bestbuy.com", "shein.com", "facebook.com", "m.facebook.com",
        "fb.com", "instagram.com", "tiktok.com", "pinterest.com", "pinterest.co.uk",
        "x.com", "mobile.x.com", "twitter.com", "", ".", None,
    ]
    for d in blocked_doms:
        try:
            rep.check(verify_mod.is_blocked_domain(d) is True, "blocked_domain_true", f"Should be blocked: {d!r}", f"is_blocked_domain({d!r})")
        except Exception as e:
            rep.fail("blocked_domain_crash", f"Exception: {e!r}", f"is_blocked_domain({d!r})")

    non_blocked_doms = [
        "wikipedia.org", "arxiv.org", "nature.com", "tex.com", "box.com",
        "myamazonia.org", "notfacebook.com", "reuters.com", "bbc.com", "nasa.gov",
        "cdc.gov", "who.int", "nih.gov", "mit.edu", "stanford.edu", "harvard.edu",
        "nytimes.com", "theguardian.com", "apnews.com", "britannica.com",
    ]
    for d in non_blocked_doms:
        rep.check(verify_mod.is_blocked_domain(d) is False, "blocked_domain_false", f"Falsely blocked: {d!r}", f"is_blocked_domain({d!r})")

    # extract_domain fuzz (100 cases)
    for i in range(100):
        u = f"https://www.Sub{i}.Example.COM./path?q={i}"
        rep.check(verify_mod.extract_domain(u) == f"sub{i}.example.com", "extract_domain_norm", f"Got {verify_mod.extract_domain(u)!r}", f"extract_domain({u!r})")

    # --- 3C. sanitize_plain_text & sanitize_page_body (150+ cases) ---
    html_payloads = [
        "<script>alert(1)</script>Hello World",
        "<SCRIPT SRC=evil.js>bad</SCRIPT>Safe text",
        "<style>body{display:none}</style>Visible",
        "<iframe src='http://127.0.0.1'>secret</iframe>Clean",
        "<svg onload=alert(1)><path d='x'/></svg>Text",
        "&lt;script&gt;alert(1)&lt;/script&gt;Escaped",
        "&amp;lt;script&amp;gt;alert(1)&amp;lt;/script&amp;gt;DoubleEscaped",
        "Hello\x00\x01\x02\x07\x08\x0b\x0c\x0e\x1f\x7fWorld",
        "<div><p>Line 1</p><br/><p>Line 2</p></div>",
        "", None, "   \n\t  ", "a" * 5000, "café &amp; résumé &#x27;test&#x27;",
    ]
    for i in range(60):
        html_payloads.append(f"<nav>Menu {i}</nav><header>Hdr {i}</header><main>Article body {i}</main><footer>Ftr {i}</footer>")
    for raw in html_payloads:
        try:
            s1 = verify_mod.sanitize_plain_text(raw)
            s2 = verify_mod.sanitize_page_body(raw)
            rep.check("<script" not in s1.lower() and "\x00" not in s1, "sanitize_plain_clean", f"Dirty: {s1[:120]!r}", f"sanitize_plain_text({str(raw)[:60]!r})")
            rep.check("<script" not in s2.lower() and "\x00" not in s2, "sanitize_body_clean", f"Dirty: {s2[:120]!r}", f"sanitize_page_body({str(raw)[:60]!r})")
        except Exception as e:
            rep.fail("sanitize_crash", f"Exception: {e!r}", f"sanitize({str(raw)[:60]!r})")

    # --- 3D. is_relevant_excerpt (150+ cases) ---
    rel_true = [
        ("atomic number of Argon", "Argon - Wikipedia", "Argon is a chemical element with atomic number 18."),
        ("Do Palicos pass the Harkness test?", "Palico Lore", "A Palico is a sapient feline companion in Monster Hunter."),
        ("silicon dangling bond", "Silicon Dangling Bonds", "A dangling bond on a silicon surface."),
        ("Is Hitler dead?", "Adolf Hitler", "Adolf Hitler died by suicide on 30 April 1945."),
        ("", "Any title", "Any text"),
        ("is the a of", "Any title", "Any text"),
    ]
    for q, ti, tx in rel_true:
        rep.check(verify_mod.is_relevant_excerpt(q, ti, tx) is True, "relevance_true", f"Falsely rejected relevant excerpt", f"is_relevant_excerpt({q!r}, {ti!r}, ...)")

    rel_false = [
        ("atomic number of Argon", "Banana Recipes", "How to make delicious banana bread at home."),
        ("silicon dangling bond", "Stock Market News", "Wall Street rallies on tech earnings today."),
        ("What should I do for a sunburn?", "Car Repair Manual", "Replace your brake pads every 50,000 miles."),
        ("Where was Marie Curie born?", "Weather Forecast", "Sunny skies expected across California."),
    ]
    for q, ti, tx in rel_false:
        rep.check(verify_mod.is_relevant_excerpt(q, ti, tx) is False, "relevance_false", f"Falsely accepted off-topic excerpt", f"is_relevant_excerpt({q!r}, {ti!r}, ...)")

    for i in range(140):
        kw = f"quantum{i}"
        rep.check(verify_mod.is_relevant_excerpt(f"Explain {kw} physics", f"Study of {kw}", f"Details about {kw} physics.") is True, "relevance_bulk_true", "Failed bulk true")
        rep.check(verify_mod.is_relevant_excerpt(f"Explain {kw} physics", "Unrelated Cooking", "Boil pasta for eight minutes.") is False, "relevance_bulk_false", "Failed bulk false")

    # --- 3E. Quote grounding & thought-laundering (150+ cases) ---
    ev_sample = [
        {"domain": "wikipedia.org", "verified": True, "trust": 85, "url": "https://en.wikipedia.org/wiki/Argon",
         "title": "Argon", "text": "Argon is a chemical element with symbol Ar and atomic number 18."},
        {"domain": "britannica.com", "verified": True, "trust": 80, "url": "https://www.britannica.com/science/argon",
         "title": "Argon | Britannica", "text": "Argon makes up 0.934 percent of Earth's atmosphere and is a noble gas."},
    ]
    ps_sample = [
        {**ev_sample[0], "verdict": "ANSWERED"},
        {**ev_sample[1], "verdict": "ANSWERED"},
    ]
    # Thought echo MUST be rejected
    thought = "Argon is a noble gas with atomic number 18 on the periodic table."
    rep.check(verify_mod.is_quote_from_thought("Argon is a noble gas with atomic number 18", thought) is True, "thought_echo_true", "Missed thought echo")
    rep.check(verify_mod.is_quote_from_thought("Argon makes up 0.934 percent of Earth's atmosphere", thought) is False, "thought_echo_false", "False positive thought echo")

    # Grounded quote in source 0
    src, sc = verify_mod.find_grounded_source("chemical element with symbol Ar and atomic number 18", "Checking atomic number.", ps_sample, ev_sample, 0)
    rep.check(src is not None and src["domain"] == "wikipedia.org" and sc >= 0.70, "ground_src0", f"Got {src}, {sc}")
    # Wrong best_idx (points to 0, quote is actually in 1) -> must attribute to 1!
    src, sc = verify_mod.find_grounded_source("Argon makes up 0.934 percent of Earth's atmosphere", "Checking atmosphere.", ps_sample, ev_sample, 0)
    rep.check(src is not None and src["domain"] == "britannica.com", "ground_reattribute_src1", f"Expected britannica.com, got {src}")
    # Out-of-bounds / negative / None best_idx
    for bad_idx in (-1, 99, None, "0"):
        try:
            src, sc = verify_mod.find_grounded_source("chemical element with symbol Ar and atomic number 18", "", ps_sample, ev_sample, bad_idx)
            rep.check(src is not None and src["domain"] == "wikipedia.org", "ground_bad_idx", f"Failed with best_idx={bad_idx!r}")
        except Exception as e:
            rep.fail("ground_bad_idx_crash", f"Exception: {e!r}", f"best_idx={bad_idx!r}")
    # Fabricated quote -> must return None
    src, sc = verify_mod.find_grounded_source("Argon was discovered on Mars in 2099 by astronauts", "", ps_sample, ev_sample, 0)
    rep.check(src is None and sc == 0.0, "ground_fabricated_rejected", f"Accepted fabricated quote: {src}, {sc}")
    # Bulk quote_match_score fuzz (140 cases)
    for i in range(70):
        q = f"the quick brown fox number {i} jumps over"
        t = f"Story: the quick brown fox number {i} jumps over the lazy dog."
        rep.check(verify_mod.quote_match_score(q, "Title", t) == 1.0, "quote_match_exact", "Expected 1.0")
        rep.check(verify_mod.quote_match_score(f"unrelated words alpha beta {i}", "Title", t) == 0.0, "quote_match_zero", "Expected 0.0")

    # --- 3F. compute_consensus (120+ cases) ---
    # AGREED (2 verified sources agree + grounded quote)
    c1 = verify_mod.compute_consensus(
        "What is the atomic number of Argon?", "Checking Argon.", ps_sample, ev_sample,
        {"best_source_index": 0, "evidence_quote": "chemical element with symbol Ar and atomic number 18",
         "summary": "Argon has atomic number 18.", "final_verdict": "ANSWERED"},
    )
    rep.check(c1["consensus"] == "AGREED" and c1["verified_backed"] is True and c1["confidence"] >= 70, "consensus_agreed", f"Got {c1}")

    # LLM_SYNTHESIS when quote is ungrounded
    c2 = verify_mod.compute_consensus(
        "What is the atomic number of Argon?", "Checking Argon.", ps_sample, ev_sample,
        {"best_source_index": 0, "evidence_quote": "totally fabricated quote not in text",
         "summary": "Argon has atomic number 18.", "final_verdict": "ANSWERED"},
    )
    rep.check(c2["consensus"] == "LLM_SYNTHESIS" and c2["verified_backed"] is False and c2["trust_score"] == verify_mod.SYNTHESIS_TRUST, "consensus_ungrounded_synth", f"Got {c2}")

    # NO_CONSENSUS when all UNCERTAIN
    ps_unc = [{**ev_sample[0], "verdict": "UNCERTAIN"}, {**ev_sample[1], "verdict": "UNCERTAIN"}]
    c3 = verify_mod.compute_consensus("q", "", ps_unc, ev_sample, {"final_verdict": "UNCERTAIN"})
    rep.check(c3["consensus"] == "NO_CONSENSUS" and c3["confidence"] == 0, "consensus_none", f"Got {c3}")

    # Unverified confidence cap <= 50
    ev_unv = [
        {"domain": "blog1.example", "verified": False, "trust": 30, "url": "https://blog1.example/a", "title": "A", "text": "The widget weighs exactly five kilograms according to tests."},
        {"domain": "blog2.example", "verified": False, "trust": 30, "url": "https://blog2.example/b", "title": "B", "text": "The widget weighs exactly five kilograms in practice."},
    ]
    ps_unv = [{**ev_unv[0], "verdict": "ANSWERED"}, {**ev_unv[1], "verdict": "ANSWERED"}]
    c4 = verify_mod.compute_consensus(
        "widget weight", "", ps_unv, ev_unv,
        {"best_source_index": 0, "evidence_quote": "widget weighs exactly five kilograms", "summary": "5 kg", "final_verdict": "ANSWERED"},
    )
    rep.check(c4["verified_backed"] is False and c4["confidence"] <= 50, "consensus_unverified_cap", f"Unverified confidence exceeded 50: {c4}")

    # Empty per_source & evidence
    try:
        c5 = verify_mod.compute_consensus("q", "", [], [], {})
        rep.check(c5["consensus"] == "NO_CONSENSUS", "consensus_empty", f"Got {c5}")
    except Exception as e:
        rep.fail("consensus_empty_crash", f"Exception: {e!r}")

    # Bulk consensus permutations (100 cases: CONFLICTED, MAJORITY, SINGLE_SOURCE)
    for i in range(100):
        v_a = "TRUE" if i % 2 == 0 else "FALSE"
        v_b = "FALSE" if i % 2 == 0 else "TRUE"
        ps_c = [
            {**ev_sample[0], "verdict": v_a, "trust": 85},
            {**ev_sample[1], "verdict": v_b, "trust": 80},
        ]
        res_c = verify_mod.compute_consensus(
            f"claim {i}", "", ps_c, ev_sample,
            {"best_source_index": 0, "evidence_quote": "chemical element with symbol Ar and atomic number 18",
             "summary": "test", "final_verdict": v_a},
        )
        rep.check(res_c["consensus"] == "CONFLICTED", "consensus_conflicted", f"Expected CONFLICTED, got {res_c['consensus']}")

    # --- 3G. is_guide_query (60 cases) ---
    guide_should_be_true = [
        "How to bake sourdough bread", "How do solar panels work?",
        "How does photosynthesis work?", "Steps to tie a tie",
        "Guide to investing", "Recipe for chocolate cake",
        "Solutions for leg rash", "Ways to reduce stress",
        "Treatments for sunburn", "Explain quantum entanglement",
        "Define recursion", "Describe the water cycle",
        "What is a silicon dangling bond?", "What are neural networks?",
        # Subtle advice/modal queries — check if is_guide_query matches them!
        "What should I do for a sunburn?",
        "Tips for better sleep",
        "Advice for new programmers",
        "Best way to learn Python",
    ]
    for q in guide_should_be_true:
        rep.check(verify_mod.is_guide_query(q) is True, "is_guide_query_true", f"Expected True, got False", f"is_guide_query({q!r})")

    guide_should_be_false = [
        "What is the atomic number of Argon?",
        "What is the capital of France?",
        "What is the population of Tokyo?",
        "Is Hitler dead?",
        "Where was Marie Curie born?",
        "Who directed Inception?",
        "Was Pluto a planet in 1990?",
        "",
        None,
    ]
    for q in guide_should_be_false:
        try:
            rep.check(verify_mod.is_guide_query(q) is False, "is_guide_query_false", f"Expected False, got True", f"is_guide_query({q!r})")
        except Exception as e:
            rep.fail("is_guide_query_crash", f"Exception: {e!r}", f"is_guide_query({q!r})")

    # --- 3H. format_sexp fuzzing + SBCL read-from-string round-trip (160 cases) ---
    sexp_strings: list[str] = []
    evil_strs = [
        'plain text', 'quote "inside" string', 'backslash \\ and \\" combo',
        'line1\nline2\r\nline3', 'parens (a (b) c)', '#.(sb-ext:exit)',
        ';;; lisp comment\nstill inside', '|pipe| :keyword #\\a',
        'unicode café München 東京 🔥', '', 'x' * 600,
    ]
    for idx in range(150):
        es = evil_strs[idx % len(evil_strs)]
        obj = {
            "verdict": ["TRUE", "FALSE", "CHANGED", "ANSWERED", "UNCERTAIN", "INVALID_V", None][idx % 7],
            "consensus": ["AGREED", "MAJORITY", "CONFLICTED", "SINGLE_SOURCE", "NO_CONSENSUS", "LLM_SYNTHESIS", "LLM_ONLY", "BOGUS"][idx % 8],
            "confidence": [0, 50, 100, 85][idx % 4],
            "verified_backed": bool(idx % 2),
            "thought": es,
            "valid_from": [None, 1990, "2006", True, "bad", -500][idx % 6],
            "valid_to": [None, 2006, False, "nope", 2025][idx % 5],
            "source_domain": es,
            "source_url": f"https://example.com/{idx}?q=\"{es[:20]}\"",
            "trust_score": 85,
            "evidence_quote": es,
            "summary": es,
            "verified_count": 2,
            "unverified_count": 1,
            "agreeing_count": 2,
            "total_sources": 3,
            "sources": [
                {"domain": es, "verified": True, "trust": 85, "verdict": "TRUE", "url": es},
                "not-a-dict",
                {"domain": "b.org", "verified": False, "trust": None, "verdict": "BAD", "url": ""},
            ],
        }
        try:
            sx = verify_mod.format_sexp(obj)
            sexp_strings.append(sx)
            rep.ok()
        except Exception as e:
            rep.fail("format_sexp_crash", f"Exception: {e!r}", f"format_sexp case {idx}")

    # Edge case: None for numeric fields in format_sexp
    for field in ("confidence", "trust_score", "verified_count", "unverified_count", "agreeing_count", "total_sources"):
        try:
            sx = verify_mod.format_sexp({field: None})
            sexp_strings.append(sx)
            rep.ok()
        except Exception as e:
            rep.fail("format_sexp_none_int", f"Crashed when {field}=None: {e!r}", f"format_sexp({{{field!r}: None}})")

    # Verify EVERY generated sexp parses cleanly in SBCL with *read-eval* = nil
    tmp_sexp_file = "/tmp/sot-stress-sexps.txt"
    try:
        with open(tmp_sexp_file, "w", encoding="utf-8") as f:
            # Write each sexp as a single escaped JSON string per line so newlines inside sexp are preserved
            for sx in sexp_strings:
                f.write(json.dumps(sx) + "\n")
        # Decode in Python and feed via a Lisp file of string literals
        tmp_lisp_sexp = "/tmp/sot-stress-sexps.lisp"
        with open(tmp_lisp_sexp, "w", encoding="utf-8") as f:
            f.write("(let ((ok 0) (bad 0) (*read-eval* nil))\n")
            for idx, sx in enumerate(sexp_strings):
                # Escape sx as a Common Lisp string literal
                cl_str = sx.replace("\\", "\\\\").replace('"', '\\"')
                f.write(f'  (handler-case (let ((v (read-from-string "{cl_str}"))) (if (listp v) (incf ok) (progn (incf bad) (format t "SEXP_BAD|{idx}|not-list~%"))))\n')
                f.write(f'    (error (e) (incf bad) (format t "SEXP_BAD|{idx}|~A~%" e)))\n')
            f.write('  (format t "SEXP_SUMMARY|~D|~D~%" ok bad))\n')
        rc, out, err = run_sbcl_eval_batch([f'(load "{tmp_lisp_sexp}")'], timeout=60)
        if rc != 0:
            rep.fail("sexp_sbcl_parse_rc", f"SBCL exited {rc}: {err[:300]}")
        else:
            for line in out.splitlines():
                if line.startswith("SEXP_BAD|"):
                    _, idx_s, detail = line.split("|", 2)
                    rep.fail("sexp_sbcl_parse_fail", detail, f"sexp index {idx_s}")
                elif line.startswith("SEXP_SUMMARY|"):
                    _, ok_s, _ = line.split("|")
                    rep.passed += int(ok_s)
    finally:
        for fp in (tmp_sexp_file, "/tmp/sot-stress-sexps.lisp"):
            if os.path.exists(fp):
                os.remove(fp)

    rep.finish()
    return rep


# =============================================================================
# CATEGORY 4: HTTP API & SSE Streaming End-to-End Stress (120+ requests)
# =============================================================================
def run_cat4_http() -> CategoryReport:
    rep = CategoryReport("4. HTTP API & SSE Streaming End-to-End Stress")
    port = 8095
    proc = subprocess.Popen(
        [
            "python3", os.path.join(WEB_DIR, "scripts", "sot-web-server.py"),
            "--host", "127.0.0.1",
            "--port", str(port),
            "--db", WIKIDATA_LMDB,
        ],
        cwd=ROOT_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    def http_req(method: str, path: str, body: bytes | None = None, headers: dict | None = None, timeout: int = 15):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        try:
            hdrs = headers or {}
            conn.request(method, path, body=body, headers=hdrs)
            resp = conn.getresponse()
            raw = resp.read()
            return resp.status, raw.decode("utf-8", errors="replace"), dict(resp.getheaders())
        finally:
            conn.close()

    try:
        # Wait for server startup
        ready = False
        for _ in range(90):
            if proc.poll() is not None:
                err = proc.stderr.read()
                rep.fail("http_server_boot", f"Server exited early: {err[:400]}")
                rep.finish()
                return rep
            try:
                st, _, _ = http_req("GET", "/api/status", timeout=3)
                if st == 200:
                    ready = True
                    break
            except Exception:
                time.sleep(0.5)
        if not ready:
            rep.fail("http_server_timeout", "Timed out waiting for sot-web-server on port 8095")
            rep.finish()
            return rep
        rep.ok()

        # 1. GET endpoints
        for path, expected_st in [
            ("/", 200),
            ("/index.html", 200),
            ("/api/status", 200),
            ("/api/models", 200),
            ("/api/passages", 200),
            ("/api/conflicts", 200),
            ("/does-not-exist", 404),
            ("/api/nonexistent", 404),
        ]:
            st, body, _ = http_req("GET", path)
            rep.check(st == expected_st, f"http_get_{path}", f"Expected {expected_st}, got {st}: {body[:120]}", f"GET {path}")

        # 2. Valid POST /api/query across read-only modes (50 requests, including concurrent!)
        query_payloads = [
            {"mode": "ask", "input": "france capital ?x"},
            {"mode": "ask", "input": "germany capital ?x"},
            {"mode": "ask", "input": "japan capital ?x"},
            {"mode": "ask", "input": "argon atomic-number ?x"},
            {"mode": "ask", "input": "pluto is-a planet at 1990"},
            {"mode": "find", "input": "mercury"},
            {"mode": "find", "input": "paris"},
            {"mode": "inspect", "input": "mars"},
            {"mode": "explain", "input": "france capital paris"},
            {"mode": "lookup", "input": "silicon dangling bond"},
            {"mode": "passages", "input": "list"},
        ]
        # Repeat to 55 requests across 5 threads
        batch = (query_payloads * 5)
        def _post_q(payload):
            raw = json.dumps(payload).encode("utf-8")
            return http_req("POST", "/api/query", body=raw, headers={"Content-Type": "application/json", "Content-Length": str(len(raw))})

        with ThreadPoolExecutor(max_workers=5) as pool:
            futs = [(p, pool.submit(_post_q, p)) for p in batch]
            for p, fut in futs:
                try:
                    st, body, _ = fut.result()
                    d = json.loads(body)
                    rep.check(st == 200 and d.get("ok") is True, "http_post_query", f"Status {st}: {body[:150]}", f"POST /api/query {p}")
                except Exception as e:
                    rep.fail("http_post_query_exc", f"Exception: {e!r}", f"POST /api/query {p}")

        # 3. SSE streaming (/api/query/stream) for local modes + smart local LMDB hit (10 requests)
        sse_tests = [
            {"mode": "ask", "input": "france capital ?x"},
            {"mode": "ask", "input": "argon atomic-number ?x"},
            {"mode": "find", "input": "mercury"},
            {"mode": "inspect", "input": "paris"},
            {"mode": "lookup", "input": "nonexistent topic xyz"},
            {"mode": "smart", "input": "What is the capital of France?"},
            {"mode": "smart", "input": "What is the atomic number of Argon?"},
        ]
        for p in sse_tests:
            raw = json.dumps(p).encode("utf-8")
            try:
                st, body, hdrs = http_req("POST", "/api/query/stream", body=raw, headers={"Content-Type": "application/json", "Content-Length": str(len(raw))}, timeout=60)
                data_lines = [ln for ln in body.splitlines() if ln.startswith("data: ")]
                valid_json = all(isinstance(json.loads(ln[6:]), dict) for ln in data_lines) if data_lines else False
                rep.check(
                    st == 200 and len(data_lines) >= 1 and valid_json,
                    "http_sse_stream",
                    f"SSE invalid (st={st}, events={len(data_lines)}): {body[:200]}",
                    f"POST /api/query/stream {p}",
                )
            except Exception as e:
                rep.fail("http_sse_stream_timeout_or_err", f"Exception: {e!r}", f"POST /api/query/stream {p}")

        # 4. Malformed / bad Content-Length / bad JSON (15 cases)
        bad_raw_requests = [
            ("neg_content_length", b"POST /api/query HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: -10\r\n\r\n", 400),
            ("zero_content_length", b"POST /api/query HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n", 400),
            ("alpha_content_length", b"POST /api/query HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: abc\r\n\r\n", 400),
            ("oversized_content_length", b"POST /api/query HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 100000\r\n\r\n", 413),
        ]
        for name, raw_bytes, exp_st in bad_raw_requests:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
                    s.sendall(raw_bytes)
                    resp_bytes = s.recv(4096).decode("utf-8", errors="replace")
                m = re.match(r"HTTP/\d\.\d\s+(\d+)", resp_bytes)
                got_st = int(m.group(1)) if m else 0
                rep.check(got_st == exp_st, f"http_bad_hdr_{name}", f"Expected {exp_st}, got {got_st} ({resp_bytes[:100]!r})", name)
            except Exception as e:
                rep.fail(f"http_bad_hdr_{name}_exc", f"Exception: {e!r}", name)

        bad_json_bodies = [
            (b"{malformed", 400),
            (b"[]", 400),
            (b'"just a string"', 400),
            (b"null", 400),
            (b'{"mode":"ask","input":""}', 400),
            (b'{"mode":"ask","input":"   "}', 400),
            (b'{"mode":"ask"}', 400),
        ]
        for b, exp_st in bad_json_bodies:
            st, body, _ = http_req("POST", "/api/query", body=b, headers={"Content-Type": "application/json", "Content-Length": str(len(b))})
            rep.check(st == exp_st, "http_bad_json", f"Expected {exp_st}, got {st}: {body[:120]}", f"POST /api/query {b!r}")

        # Unknown POST route
        st, _, _ = http_req("POST", "/api/unknown", body=b"{}", headers={"Content-Type": "application/json", "Content-Length": "2"})
        rep.check(st == 404, "http_post_404", f"Expected 404, got {st}", "POST /api/unknown")

        # 5. Read-only bypass vectors (20 cases — MUST be 403 or blocked in Lisp!)
        bypass_vectors = [
            {"mode": "online", "input": "earth is flat save"},
            {"mode": "online", "input": "earth is flat apply"},
            {"mode": "online", "input": "earth is flat apply."},
            {"mode": "online", "input": "earth is flat\tapply"},
            {"mode": "online", "input": "earth is flat;save"},
            {"mode": "verify", "input": "earth is flat (save)"},
            {"mode": "verify", "input": "earth is flat APPLY"},
            {"mode": "define", "input": "gravity save"},
            {"mode": "define", "input": "gravity SAVE."},
            {"mode": "about", "input": "gravity\tsave"},
            {"mode": "ask", "input": "(+ 1 2)"},
            {"mode": "smart", "input": "(sb-ext:exit)"},
            {"mode": "find", "input": "(sot:tell \"a b c\")"},
            {"mode": "tell", "input": "hack is-a bad"},
            {"mode": "assign", "input": "hack status bad"},
            {"mode": "forget", "input": "france capital paris"},
            {"mode": "save", "input": "/tmp/hack.lisp"},
            {"mode": "backup", "input": "/tmp/hack.lisp"},
            {"mode": "eval", "input": "1"},
            {"mode": "note", "input": "x :: y"},
        ]
        for vec in bypass_vectors:
            raw = json.dumps(vec).encode("utf-8")
            st, body, _ = http_req("POST", "/api/query", body=raw, headers={"Content-Type": "application/json", "Content-Length": str(len(raw))})
            rep.check(st == 403, "http_readonly_bypass", f"Bypass NOT blocked with 403 (got {st}): {body[:150]}", f"POST /api/query {vec}")

        # Newline command injection test (must NOT execute second line!)
        inj = {"mode": "ask", "input": "france capital ?x\ntell hack-inj is-a pwned"}
        raw = json.dumps(inj).encode("utf-8")
        st, body, _ = http_req("POST", "/api/query", body=raw, headers={"Content-Type": "application/json", "Content-Length": str(len(raw))})
        # Check hack-inj was NOT created
        chk_raw = json.dumps({"mode": "ask", "input": "hack-inj is-a ?x"}).encode("utf-8")
        st2, body2, _ = http_req("POST", "/api/query", body=chk_raw, headers={"Content-Type": "application/json", "Content-Length": str(len(chk_raw))})
        rep.check("PWNED" not in body2.upper(), "http_newline_injection", f"Newline injection mutated KB: {body2[:150]}", f"POST /api/query {inj}")

        # 6. Clean SIGTERM shutdown
        t_sig = time.perf_counter()
        proc.send_signal(signal.SIGTERM)
        try:
            rc = proc.wait(timeout=10)
            rep.check(rc == 0, "http_sigterm_clean", f"Expected exit code 0 on SIGTERM, got {rc}", "SIGTERM sot-web-server.py")
            rep.notes.append(f"HTTP server SIGTERM clean shutdown in {(time.perf_counter() - t_sig)*1000:.1f}ms (exit={rc})")
        except subprocess.TimeoutExpired:
            proc.kill()
            rep.fail("http_sigterm_hang", "sot-web-server.py hung >10s on SIGTERM", "SIGTERM sot-web-server.py")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)

    rep.finish()
    return rep


# =============================================================================
# CATEGORY 5: Live End-to-End Sample (6 real queries)
# =============================================================================
def run_cat5_live_e2e() -> CategoryReport:
    rep = CategoryReport("5. Live End-to-End Sample (translate + verify)")
    samples = [
        ("What is the atomic number of Argon?", "FACT", "18"),
        ("Is Hitler dead?", "VERIFY", "TRUE"),
        ("What should I do for a sunburn?", "EXPLAIN", "sunburn"),
        ("Where was Marie Curie born?", "FACT", "warsaw"),
        ("Do Palicos pass the Harkness test?", "VERIFY", None),
        ("Was Pluto a planet in 1990?", "VERIFY", None),
    ]
    for q, exp_intent, exp_substr in samples:
        t0 = time.perf_counter()
        try:
            tr = subprocess.check_output(
                ["python3", os.path.join(LLM_DIR, "scripts", "translate-query.py"), q],
                cwd=ROOT_DIR, text=True, timeout=60,
            ).strip()
            tr_ms = (time.perf_counter() - t0) * 1000.0
            m = re.search(r":INTENT\s+:(\w+)", tr)
            got_intent = m.group(1) if m else "NONE"
            rep.check(got_intent == exp_intent, "e2e_intent", f"Expected {exp_intent}, got {got_intent} ({tr})", q)

            t1 = time.perf_counter()
            v_out = subprocess.check_output(
                ["python3", os.path.join(LLM_DIR, "scripts", "verify-claim.py"), q],
                cwd=ROOT_DIR, text=True, timeout=120,
            ).strip()
            v_ms = (time.perf_counter() - t1) * 1000.0
            data = json.loads(v_out)
            verdict = data.get("verdict")
            consensus = data.get("consensus")
            summary = data.get("summary", "")
            trust = data.get("trust_score")
            vbacked = data.get("verified_backed")
            dom = data.get("source_domain")

            rep.check(
                verdict in verify_mod.VALID_VERDICTS and len(summary) > 10,
                "e2e_verify_valid",
                f"Bad verify result: verdict={verdict}, summary={summary[:100]!r}",
                q,
            )
            if exp_substr:
                if exp_substr in ("TRUE", "FALSE", "CHANGED"):
                    rep.check(verdict == exp_substr, "e2e_verify_verdict", f"Expected verdict {exp_substr}, got {verdict} (summary={summary[:120]!r})", q)
                else:
                    rep.check(exp_substr.lower() in summary.lower(), "e2e_verify_content", f"Expected {exp_substr!r} in summary, got {summary[:160]!r}", q)

            rep.notes.append(
                f"  Q: {q}\n"
                f"     translate={got_intent} ({tr_ms:.0f}ms) | verify={verdict}/{consensus} "
                f"trust={trust} verified_backed={vbacked} src={dom} ({v_ms:.0f}ms)\n"
                f"     summary={summary[:160].replace(chr(10), ' ')}"
            )
        except Exception as e:
            rep.fail("e2e_crash", f"Exception: {e!r}", q)

    rep.finish()
    return rep


def main():
    t_all = time.perf_counter()
    print("=" * 78)
    print("Source of Truth — Comprehensive Automated QA & Stress Test Suite")
    print("=" * 78, flush=True)

    reports = []
    for fn in (run_cat1_router, run_cat2_lmdb, run_cat3_verifier_fuzz, run_cat4_http, run_cat5_live_e2e):
        print(f"\n>>> Running {fn.__name__} ...", flush=True)
        r = fn()
        reports.append(r)
        print(f"    Done: {r.passed}/{r.total} passed, {r.failed} failed ({r.elapsed:.2f}s)", flush=True)
        for n in r.notes:
            print(f"    [Note] {n}", flush=True)

    total_cases = sum(r.total for r in reports)
    total_pass = sum(r.passed for r in reports)
    total_fail = sum(r.failed for r in reports)
    total_time = time.perf_counter() - t_all

    print("\n" + "=" * 78)
    print(f"GRAND TOTAL: {total_pass}/{total_cases} passed, {total_fail} failed in {total_time:.2f}s")
    print("=" * 78)

    if total_fail > 0:
        print("\n--- FAILURE DETAILS (grouped by category & case) ---")
        for r in reports:
            if not r.failures:
                continue
            print(f"\n[{r.name}] ({r.failed} failures)")
            by_case: dict[str, list[dict]] = {}
            for f in r.failures:
                by_case.setdefault(f["case"], []).append(f)
            for cname, items in by_case.items():
                print(f"  * {cname}: {len(items)} occurrence(s)")
                for ex in items[:5]:
                    print(f"      - {ex['detail']} | repro: {ex['repro']}")
                if len(items) > 5:
                    print(f"      ... (+{len(items) - 5} more)")

    # Write JSON summary to /tmp for easy inspection
    summary_out = {
        "total": total_cases,
        "passed": total_pass,
        "failed": total_fail,
        "elapsed_s": round(total_time, 2),
        "categories": [
            {
                "name": r.name,
                "total": r.total,
                "passed": r.passed,
                "failed": r.failed,
                "elapsed_s": round(r.elapsed, 2),
                "notes": r.notes,
                "failures": r.failures[:50],
            }
            for r in reports
        ],
    }
    with open("/tmp/sot-stress-report.json", "w", encoding="utf-8") as f:
        json.dump(summary_out, f, indent=2, ensure_ascii=False)

    sys.exit(1 if total_fail > 0 else 0)


if __name__ == "__main__":
    main()
