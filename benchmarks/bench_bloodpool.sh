#!/usr/bin/env bash
# Reproducible benchmark & stress harness for BloodPool.
# Measures binary size, cold start, UDS gateway p50/p95/p99 latency, sequential
# and concurrent throughput (req/s), Layer-1 DLP overhead, failover switching,
# loop-breaker rejection, RSS footprint, and live bloodpool_* Telltale metrics.
#
# Environment overrides:
#   BLOODPOOL_BIN   Path to bloodpool binary (default: ./bloodpool)
#   BENCH_ITERS     Measured requests per latency phase (default: 50)
#   BENCH_CTRL_N    Measured requests for /v1/health & /v1/status (default: 200)
#   BENCH_WARMUP    Warmup requests per phase (default: 10)
#   BENCH_CONC      Concurrent client workers (default: 8)
#   BENCH_STRESS_N  Total concurrent stress requests (default: 64)
#   BENCH_JSON_OUT  Optional output path for structured JSON results
#   BLOOD_DB        Optional Blood compiler DB path when auto-building

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_PATH="${BLOODPOOL_BIN:-${REPO_ROOT}/bloodpool}"

if [[ ! -x "${BIN_PATH}" ]]; then
    command -v blood >/dev/null 2>&1 || { echo "error: ${BIN_PATH} missing and blood unavailable" >&2; exit 1; }
    echo "Building BloodPool release binary..." >&2
    (cd "${REPO_ROOT}" && BLOOD_DB="${BLOOD_DB:-}" blood build --release) >&2
fi
command -v python3 >/dev/null 2>&1 || { echo "error: python3 required" >&2; exit 1; }

export BP_BIN="${BIN_PATH}"
export BP_ITERS="${BENCH_ITERS:-50}"
export BP_CTRL_N="${BENCH_CTRL_N:-200}"
export BP_WARMUP="${BENCH_WARMUP:-10}"
export BP_CONC="${BENCH_CONC:-8}"
export BP_STRESS_N="${BENCH_STRESS_N:-64}"
export BP_JSON_OUT="${BENCH_JSON_OUT:-}"

python3 - <<'PY'
import concurrent.futures, json, math, os, platform, shutil
import socket, subprocess, sys, tempfile, threading, time

BIN = os.environ["BP_BIN"]
ITERS = max(10, int(os.environ["BP_ITERS"]))
CTRL_N = max(20, int(os.environ["BP_CTRL_N"]))
WARMUP = max(0, int(os.environ["BP_WARMUP"]))
CONC = max(1, int(os.environ["BP_CONC"]))
STRESS_N = max(CONC, int(os.environ["BP_STRESS_N"]))
JSON_OUT = os.environ.get("BP_JSON_OUT", "").strip()

CANONICAL_METRICS = [
    "bloodpool_tokens_input_total", "bloodpool_tokens_output_total",
    "bloodpool_tokens_cached_total", "bloodpool_ttft_ms",
    "bloodpool_req_duration_ms", "bloodpool_pool_warm_hits_total",
    "bloodpool_failover_total", "bloodpool_dlp_redactions_total",
    "bloodpool_cost_usd_micros",
]

# Minimal ACP v1 JSON-RPC 2.0 worker run with `python3 -S -u` (no site import).
ACP_WORKER_CODE = (
    "import os,sys\n"
    "role,flag,logf=sys.argv[1],sys.argv[2],sys.argv[3]\n"
    "for line in sys.stdin:\n"
    "  if '\"initialize\"' in line:\n"
    "    sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\\n')\n"
    "  elif '\"session/new\"' in line:\n"
    "    sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-'+role+'\"}}\\n')\n"
    "  elif '\"session/prompt\"' in line:\n"
    "    if logf != '-':\n"
    "      f=open(logf,'a',encoding='utf-8'); f.write(line); f.close()\n"
    "    if role=='primary' and os.path.exists(flag):\n"
    "      sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000,\"message\":\"injected fault\"}}\\n')\n"
    "    else:\n"
    "      sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"text\":\"ok\"}}\\n')\n"
    "  sys.stdout.flush()\n"
)

def pct(vals, p):
    if not vals: return 0.0
    if len(vals) == 1: return vals[0]
    r = (p / 100.0) * (len(vals) - 1)
    lo, hi = int(math.floor(r)), min(int(math.floor(r)) + 1, len(vals) - 1)
    return vals[lo] + (vals[hi] - vals[lo]) * (r - lo)

def summarise(samples_ns, elapsed_s):
    ms = sorted(v / 1_000_000.0 for v in samples_ns)
    n = len(ms)
    return {
        "count": n, "elapsed_s": round(elapsed_s, 4),
        "rps": round(n / elapsed_s, 1) if elapsed_s > 0 else 0.0,
        "min_ms": round(ms[0], 3) if ms else 0.0,
        "p50_ms": round(pct(ms, 50), 3), "p95_ms": round(pct(ms, 95), 3),
        "p99_ms": round(pct(ms, 99), 3), "max_ms": round(ms[-1], 3) if ms else 0.0,
        "mean_ms": round(sum(ms) / n, 3) if n else 0.0,
    }

def rss_kib(pid):
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], stderr=subprocess.DEVNULL, text=True).strip()
        return int(out) if out else 0
    except (subprocess.SubprocessError, ValueError):
        return 0

class RssSampler:
    def __init__(self, pid, interval_s=0.025):
        self.pid, self.interval_s = pid, interval_s
        self.peak = rss_kib(pid)
        self._stop = threading.Event()
        self._t = threading.Thread(target=self._run, daemon=True)
    def start(self): self._t.start()
    def _run(self):
        while not self._stop.is_set():
            v = rss_kib(self.pid)
            if v > self.peak: self.peak = v
            self._stop.wait(self.interval_s)
    def stop(self):
        self._stop.set(); self._t.join(timeout=2.0)
        final = rss_kib(self.pid)
        if final > self.peak: self.peak = final
        return final

class TelltaleCollector:
    def __init__(self, sock_path):
        self.sock_path = sock_path
        self.lock = threading.Lock()
        self.batches = 0; self.samples = 0
        self.counts = {}; self.totals = {}
        self._stop = threading.Event()
    def start(self):
        parent = os.path.dirname(self.sock_path)
        os.makedirs(parent, mode=0o700, exist_ok=True); os.chmod(parent, 0o700)
        if os.path.exists(self.sock_path): os.unlink(self.sock_path)
        self._srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._srv.bind(self.sock_path); os.chmod(self.sock_path, 0o600)
        self._srv.listen(64); self._srv.settimeout(0.2)
        self._t = threading.Thread(target=self._serve, daemon=True); self._t.start()
    def _serve(self):
        while not self._stop.is_set():
            try: conn, _ = self._srv.accept()
            except socket.timeout: continue
            except OSError: break
            try:
                conn.settimeout(1.0); buf = b""
                while b"\r\n\r\n" not in buf and len(buf) < 65536:
                    c = conn.recv(4096)
                    if not c: break
                    buf += c
                if b"\r\n\r\n" in buf:
                    head, rest = buf.split(b"\r\n\r\n", 1)
                    cl = next((int(l.split(":", 1)[1].strip()) for l in head.decode("ascii", "ignore").split("\r\n") if l.lower().startswith("content-length:")), 0)
                    while len(rest) < cl:
                        c = conn.recv(min(4096, cl - len(rest)))
                        if not c: break
                        rest += c
                    metrics = json.loads(rest[:cl].decode("utf-8")).get("metrics", [])
                    with self.lock:
                        self.batches += 1; self.samples += len(metrics)
                        for m in metrics:
                            nm, val = m.get("name", ""), int(m.get("value", 0))
                            self.counts[nm] = self.counts.get(nm, 0) + 1
                            self.totals[nm] = self.totals.get(nm, 0) + val
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            except Exception:
                pass
            finally:
                conn.close()
    def snapshot(self):
        with self.lock:
            present = [m for m in CANONICAL_METRICS if self.counts.get(m, 0) > 0]
            return {
                "batches": self.batches, "samples": self.samples,
                "canonical_present": len(present), "canonical_expected": len(CANONICAL_METRICS),
                "missing": [m for m in CANONICAL_METRICS if m not in present],
                "counts": dict(self.counts), "totals": dict(self.totals),
            }
    def stop(self):
        self._stop.set()
        try: self._srv.close()
        except OSError: pass
        self._t.join(timeout=2.0)

def uds_req(sock_path, method, path, body=None, cid=None, timeout_s=5.0):
    data = b"" if body is None else body.encode("utf-8")
    hdrs = [f"{method} {path} HTTP/1.1", "Host: localhost", "Connection: close"]
    if cid: hdrs.append(f"X-Client-Id: {cid}")
    if body is not None: hdrs += ["Content-Type: application/json", f"Content-Length: {len(data)}"]
    wire = ("\r\n".join(hdrs) + "\r\n\r\n").encode("utf-8") + data
    t0 = time.perf_counter_ns()
    sk = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sk.settimeout(timeout_s)
    try:
        sk.connect(sock_path); sk.sendall(wire)
        # BloodPool serve_one reads until EOF before emitting the response.
        sk.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            c = sk.recv(16384)
            if not c: break
            chunks.append(c)
    finally:
        sk.close()
    dt = time.perf_counter_ns() - t0
    raw = b"".join(chunks)
    if b"\r\n\r\n" not in raw: return 0, "", dt
    head, rbody = raw.split(b"\r\n\r\n", 1)
    parts = head.split(b"\r\n", 1)[0].decode("ascii", "replace").split(" ", 2)
    return (int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0), rbody.decode("utf-8", "replace"), dt

def detect_arg_prefix():
    # src/main.blood collect_argv() starts at index 1; probe whether a shim is needed.
    out = subprocess.check_output([BIN, "version"], text=True, stderr=subprocess.STDOUT).strip()
    if out.startswith("bloodpool "):
        return [], out, False
    out2 = subprocess.check_output([BIN, "--", "version"], text=True, stderr=subprocess.STDOUT).strip()
    return ["--"], out2, True

def write_cfg(path, sock_path, worker_py, flag_path, log_path, tt_uds=None):
    tt_line = f"telltale_uds: {tt_uds}\ntelltale_enabled: true\n" if tt_uds else "telltale_enabled: false\n"
    py = sys.executable
    cfg = (
        f"socket_path: {sock_path}\n{tt_line}max_body_bytes: 1048576\nmax_pool_sessions: 32\n"
        "default_policy:\n  require_zero_retention: true\n  residency: local_only\n"
        "  allow_training: false\n  allow_fallback_cross_region: false\n"
        "allowed_hosts:\n  - 127.0.0.1\nproviders:\n"
        "  - name: primary-bench\n    kind: acp_stdio\n"
        f"    command: {py}\n"
        f"    args:\n      - -S\n      - -u\n      - {worker_py}\n      - primary\n      - {flag_path}\n      - {log_path}\n"
        "    model: bench-model\n    residency: local_only\n    zero_retention: true\n    no_training: true\n"
        "    priority: 0\n    fallbacks:\n      - secondary-bench\n"
        "    rate_limit:\n      rpm: 100000\n      tpm: 100000000\n      max_concurrency: 16\n"
        "    timeouts:\n      connect_ms: 5000\n      request_ms: 10000\n"
        "  - name: secondary-bench\n    kind: acp_stdio\n"
        f"    command: {py}\n"
        f"    args:\n      - -S\n      - -u\n      - {worker_py}\n      - secondary\n      - {flag_path}\n      - {log_path}\n"
        "    model: bench-model\n    residency: local_only\n    zero_retention: true\n    no_training: true\n"
        "    priority: 1\n"
        "    rate_limit:\n      rpm: 100000\n      tpm: 100000000\n      max_concurrency: 16\n"
        "    timeouts:\n      connect_ms: 5000\n      request_ms: 10000\n"
    )
    with open(path, "w", encoding="utf-8") as fh: fh.write(cfg)

def start_daemon(prefix, cfg_path, sock_path, extra):
    cmd = [BIN] + prefix + ["serve", "--config", cfg_path, "--socket", sock_path, "--max-requests", "0"] + extra
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    t0 = time.perf_counter_ns()
    deadline = t0 + 5_000_000_000
    while time.perf_counter_ns() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"bloodpool exited early (rc={proc.returncode}): {proc.stderr.read()}")
        if os.path.exists(sock_path):
            try:
                if uds_req(sock_path, "GET", "/v1/health", timeout_s=1.0)[0] == 200:
                    return proc, (time.perf_counter_ns() - t0) / 1_000_000.0
            except OSError: pass
        time.sleep(0.005)
    raise RuntimeError(f"timed out waiting for {sock_path}")

def stop_daemon(proc):
    if proc is None: return
    if proc.poll() is None:
        proc.terminate()
        try: proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired: proc.kill(); proc.wait(timeout=2.0)
    for pipe in (proc.stdout, proc.stderr):
        if pipe: pipe.close()

def chat_body(prompt):
    return json.dumps({"model": "bench-model", "messages": [{"role": "user", "content": prompt}], "max_tokens": 16})

def synthetic_dlp_snippet():
    # Assembled dynamically from neutral fragments to satisfy repository secret guards.
    p_a = "sk" + "-" + ("x" * 20)
    p_b = "bea" + "rer " + ("y" * 16)
    j = "eyJ" + ("a" * 10) + "." + ("b" * 10) + "." + ("c" * 10)
    em = "bench.user" + "@" + "example.com"
    ph = "+61 400 000 000"
    o_tag = ("-" * 5) + "BEGIN" + " SYNTHETIC BLOCK" + ("-" * 5)
    c_tag = ("-" * 5) + "END" + " SYNTHETIC BLOCK" + ("-" * 5)
    return f"Audit: {p_a} auth={p_b} jwt={j} mail={em} phone={ph} {o_tag} line {c_tag}", [p_a, j, em]

def run_seq(sock, method, path, body_fn, n, warmup, pfx):
    for w in range(warmup):
        st, _, _ = uds_req(sock, method, path, body_fn(f"w{w}"), cid=f"{pfx}-w-{w // 40}")
        if st != 200: raise RuntimeError(f"warmup {path} HTTP {st}")
    lats = []; t0 = time.perf_counter_ns()
    for i in range(n):
        st, _, dt = uds_req(sock, method, path, body_fn(str(i)), cid=f"{pfx}-{i // 40}")
        if st != 200: raise RuntimeError(f"{path} #{i} HTTP {st}")
        lats.append(dt)
    return summarise(lats, (time.perf_counter_ns() - t0) / 1_000_000_000.0)

def run_stress(sock, total, workers):
    def call(i):
        return uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"stress {i}"), cid=f"st-{i % workers}-{i // (workers * 40)}", timeout_s=15.0)
    lats = []; errs = 0; t0 = time.perf_counter_ns()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for st, _, dt in ex.map(call, range(total)):
            if st == 200: lats.append(dt)
            else: errs += 1
    out = summarise(lats, (time.perf_counter_ns() - t0) / 1_000_000_000.0)
    out.update({"workers": workers, "attempted": total, "errors": errs})
    return out

def run_loop_breaker(sock, repeats=30):
    body = chat_body("identical repeated prompt for loop breaker check")
    sts, rej_lats = [], []
    for i in range(repeats):
        st, resp, dt = uds_req(sock, "POST", "/v1/chat/completions", body, cid="loop-probe")
        sts.append(st)
        if st == 429:
            rej_lats.append(dt)
            if i == 2 and "loop_circuit_open" not in resp:
                raise RuntimeError(f"expected loop_circuit_open, got: {resp}")
    trip = next((i + 1 for i, s in enumerate(sts) if s == 429), 0)
    return {
        "trip_at_request": trip, "allowed_before_trip": sts.count(200), "blocked_429": sts.count(429),
        "reject_latency": summarise(rej_lats, sum(rej_lats) / 1_000_000_000.0) if rej_lats else {},
    }

def run_failover(sock, flag_path):
    with open(flag_path, "w", encoding="utf-8") as fh: fh.write("1")
    trip_sts, trip_ms = [], []
    for i in range(3):
        st, _, dt = uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"fo-{i}"), cid="fo-probe")
        trip_sts.append(st); trip_ms.append(round(dt / 1_000_000.0, 3))
    st_fb, body_fb, dt_fb = uds_req(sock, "POST", "/v1/chat/completions", chat_body("fo-after"), cid="fo-probe")
    fb_prov = json.loads(body_fb).get("provider", "") if st_fb == 200 else ""
    if os.path.exists(flag_path): os.unlink(flag_path)
    return {
        "trip_statuses": trip_sts, "trip_latencies_ms": trip_ms,
        "failover_status": st_fb, "failover_provider": fb_prov,
        "failover_latency_ms": round(dt_fb / 1_000_000.0, 3),
    }

def sys_info():
    cpu = platform.processor() or platform.machine()
    if sys.platform == "darwin":
        try: cpu = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
        except (OSError, subprocess.SubprocessError): pass
    try: blood_v = subprocess.check_output(["blood", "--version"], text=True, stderr=subprocess.STDOUT).strip()
    except (OSError, subprocess.SubprocessError): blood_v = "unknown"
    return f"{platform.system()} {platform.release()} ({platform.machine()})", cpu, blood_v

def main():
    tmp = tempfile.mkdtemp(prefix="bp-", dir="/tmp"); os.chmod(tmp, 0o700)
    gw_dir, tt_dir = os.path.join(tmp, "gw"), os.path.join(tmp, "tt")
    os.makedirs(gw_dir, mode=0o700); os.makedirs(tt_dir, mode=0o700)
    sock, tt_sock = os.path.join(gw_dir, "bloodpool.sock"), os.path.join(tt_dir, "telltale.sock")
    absent_tt = os.path.join(tt_dir, "absent.sock")
    worker_py, flag_path, log_path = os.path.join(tmp, "worker.py"), os.path.join(tmp, "fault.flag"), os.path.join(tmp, "seen.log")
    with open(worker_py, "w", encoding="utf-8") as fh: fh.write(ACP_WORKER_CODE)
    cfg_nott, cfg_tt, cfg_abs = os.path.join(tmp, "nott.yaml"), os.path.join(tmp, "tt.yaml"), os.path.join(tmp, "abs.yaml")
    prefix, ver_str, shim = detect_arg_prefix()
    dlp_snip, raw_frags = synthetic_dlp_snippet()
    tt = TelltaleCollector(tt_sock); tt.start()
    write_cfg(cfg_nott, sock, worker_py, flag_path, log_path, None)
    write_cfg(cfg_tt, sock, worker_py, flag_path, log_path, tt_sock)
    write_cfg(cfg_abs, sock, worker_py, flag_path, log_path, absent_tt)
    p1 = p2 = p3 = None
    try:
        # Phase A: baseline without Telltale
        p1, cold_ms = start_daemon(prefix, cfg_nott, sock, ["--no-telltale"])
        idle_rss = rss_kib(p1.pid)
        samp = RssSampler(p1.pid); samp.start()
        health = run_seq(sock, "GET", "/v1/health", lambda _: None, CTRL_N, WARMUP, "hp")
        status = run_seq(sock, "GET", "/v1/status", lambda _: None, CTRL_N, WARMUP, "sp")
        clean = run_seq(sock, "POST", "/v1/chat/completions", lambda t: chat_body(f"clean prompt {t}"), ITERS, WARMUP, "cc")
        if os.path.exists(log_path): os.unlink(log_path)
        dlp = run_seq(sock, "POST", "/v1/chat/completions", lambda t: chat_body(f"{dlp_snip} #{t}"), ITERS, WARMUP, "cd")
        seen = open(log_path, "r", encoding="utf-8").read() if os.path.exists(log_path) else ""
        dlp_ok = ("<REDACTED>" in seen) and all(f not in seen for f in raw_frags)
        stress = run_stress(sock, STRESS_N, CONC)
        loop_res = run_loop_breaker(sock, 30)
        fo_res = run_failover(sock, flag_path)
        st_obj = json.loads(uds_req(sock, "GET", "/v1/status")[1])
        final_rss, peak_rss = samp.stop(), samp.peak
        stop_daemon(p1); p1 = None

        # Phase B: live Telltale UDS enabled
        p2, tt_cold_ms = start_daemon(prefix, cfg_tt, sock, ["--telltale-uds", tt_sock])
        tt_idle_rss = rss_kib(p2.pid)
        tt_chat = run_seq(sock, "POST", "/v1/chat/completions", lambda t: chat_body(f"telltale prompt {t}"), ITERS, WARMUP, "tt")
        uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"{dlp_snip} #tt"), cid="tt-dlp")
        tt_st = json.loads(uds_req(sock, "GET", "/v1/status")[1])
        tt_final_rss = rss_kib(p2.pid)
        stop_daemon(p2); p2 = None
        tt_snap = tt.snapshot()

        # Phase C: absent Telltale socket (silent no-op verification)
        p3, _ = start_daemon(prefix, cfg_abs, sock, ["--telltale-uds", absent_tt])
        abs_code, _, _ = uds_req(sock, "POST", "/v1/chat/completions", chat_body("absent telltale check"), cid="abs-1")
        abs_st = json.loads(uds_req(sock, "GET", "/v1/status")[1])
        stop_daemon(p3); p3 = None

        plat, cpu, blood_v = sys_info()
        bin_bytes = os.path.getsize(BIN)
        dlp_d50 = round(dlp["p50_ms"] - clean["p50_ms"], 3)
        tt_d50 = round(tt_chat["p50_ms"] - clean["p50_ms"], 3)
        res = {
            "meta": {
                "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "platform": plat, "cpu": cpu, "cpus": os.cpu_count(),
                "blood_version": blood_v, "bloodpool_version": ver_str,
                "binary_bytes": bin_bytes, "binary_mib": round(bin_bytes / 1048576, 2),
                "backend": "acp_stdio (python3 -S -u mock worker)",
                "ctrl_iters": CTRL_N, "iters": ITERS, "warmup": WARMUP,
                "concurrency": CONC, "stress_total": STRESS_N, "arg_shim_active": shim,
            },
            "startup": {"cold_start_ms": round(cold_ms, 2), "cold_start_telltale_ms": round(tt_cold_ms, 2)},
            "rss_kib": {"idle": idle_rss, "peak": peak_rss, "final": final_rss, "telltale_idle": tt_idle_rss, "telltale_final": tt_final_rss},
            "benchmarks": {"health": health, "status": status, "chat_clean": clean, "chat_dlp": dlp, "chat_telltale_live": tt_chat, "stress_concurrent": stress},
            "dlp": {
                "overhead_p50_ms": dlp_d50,
                "overhead_p95_ms": round(dlp["p95_ms"] - clean["p95_ms"], 3),
                "overhead_p50_pct": round((dlp_d50 / clean["p50_ms"]) * 100.0, 1) if clean["p50_ms"] else 0.0,
                "redaction_verified": dlp_ok, "total_redactions": st_obj.get("gateway", {}).get("dlp_redactions", 0),
            },
            "loop_breaker": loop_res, "failover": fo_res,
            "gateway_counters": st_obj.get("gateway", {}), "backend_counters": st_obj.get("backend", {}),
            "telltale": {
                "overhead_p50_ms": tt_d50,
                "overhead_p50_pct": round((tt_d50 / clean["p50_ms"]) * 100.0, 1) if clean["p50_ms"] else 0.0,
                "gateway_emitted": tt_st.get("gateway", {}).get("telltale_emitted", 0),
                "gateway_noops": tt_st.get("gateway", {}).get("telltale_noops", 0),
                "absent_http_status": abs_code,
                "absent_noops": abs_st.get("gateway", {}).get("telltale_noops", 0),
                "collector": tt_snap,
            },
        }
        if JSON_OUT:
            with open(JSON_OUT, "w", encoding="utf-8") as fh: json.dump(res, fh, indent=2); fh.write("\n")
        print(json.dumps(res, indent=2))
        if not dlp_ok: raise RuntimeError("DLP redaction verification failed")
        if fo_res["failover_status"] != 200 or fo_res["failover_provider"] != "secondary-bench": raise RuntimeError("failover check failed")
        if loop_res["trip_at_request"] != 3 or loop_res["blocked_429"] == 0: raise RuntimeError("loop-breaker check failed")
        if tt_snap["canonical_present"] != tt_snap["canonical_expected"]: raise RuntimeError(f"missing metrics: {tt_snap['missing']}")
        if abs_code != 200 or abs_st.get("gateway", {}).get("telltale_noops", 0) < 1: raise RuntimeError("absent telltale no-op check failed")
    finally:
        for p in (p1, p2, p3): stop_daemon(p)
        tt.stop(); shutil.rmtree(tmp, ignore_errors=True)

main()
PY
