#!/usr/bin/env bash
# Live multi-provider 3-tier cascade failover, DLP hygiene, Telltale emission,
# and hardened 0700 UDS load benchmark for BloodPool.
#
# Note: Blood 0.0.26 `http.Client.Live` rejects loopback HTTP mock upstreams
# (`RequestError.Insecure` on http://127.0.0.1 and `RequestError.PrivateAddress`
# on https://127.0.0.1). Consequently, live local multi-tier benchmarking uses
# 3-tier `acp_stdio` workers, while HTTP 429 rate-limit/quota failover and
# `std.crypto.Secret` wipe semantics are verified deterministically via
# `http.Client.Stub` in `src/server/load_failover_tests.blood`.
#
# Environment overrides:
#   BLOODPOOL_BIN   Path to bloodpool binary (default: ./bloodpool)
#   BENCH_ITERS     Baseline sequential requests (default: 40)
#   BENCH_CONC      Concurrent UDS client workers (default: 8)
#   BENCH_STRESS_N  Total concurrent stress requests (default: 64)
#   BENCH_JSON_OUT  Optional path to write structured JSON results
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
export BP_ITERS="${BENCH_ITERS:-40}"
export BP_CONC="${BENCH_CONC:-8}"
export BP_STRESS_N="${BENCH_STRESS_N:-64}"
export BP_JSON_OUT="${BENCH_JSON_OUT:-}"

python3 - <<'PY'
import concurrent.futures, json, math, os, shutil, socket, stat
import subprocess, sys, tempfile, threading, time

BIN = os.environ["BP_BIN"]
ITERS = max(10, int(os.environ["BP_ITERS"]))
CONC = max(1, int(os.environ["BP_CONC"]))
STRESS_N = max(CONC, int(os.environ["BP_STRESS_N"]))
JSON_OUT = os.environ.get("BP_JSON_OUT", "").strip()

# Minimal 3-tier ACP v1 JSON-RPC 2.0 worker run via `python3 -S -u`.
ACP_WORKER = (
    "import os,sys\n"
    "role,flag,logf=sys.argv[1],sys.argv[2],sys.argv[3]\n"
    "for line in sys.stdin:\n"
    "  if '\"initialize\"' in line:\n"
    "    sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\\n')\n"
    "  elif '\"session/new\"' in line:\n"
    "    sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"s-'+role+'\"}}\\n')\n"
    "  elif '\"session/prompt\"' in line:\n"
    "    if logf != '-':\n"
    "      with open(logf,'a',encoding='utf-8') as f: f.write(line)\n"
    "    if flag != 'none' and os.path.exists(flag):\n"
    "      sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000,\"message\":\"rate limited\"}}\\n')\n"
    "    else:\n"
    "      sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"text\":\"ok:'+role+'\"}}\\n')\n"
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
    }

def rss_kib(pid):
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], stderr=subprocess.DEVNULL, text=True).strip()
        return int(out) if out else 0
    except (subprocess.SubprocessError, ValueError):
        return 0

class TelltaleCollector:
    def __init__(self, sock_path):
        self.sock_path = sock_path
        self.lock = threading.Lock()
        self.batches = 0
        self.totals = {}
        self.payloads = []
        self._stop = threading.Event()
    def start(self):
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
                    txt = rest[:cl].decode("utf-8", "replace")
                    metrics = json.loads(txt).get("metrics", [])
                    with self.lock:
                        self.batches += 1
                        if len(self.payloads) < 64: self.payloads.append(txt)
                        for m in metrics:
                            nm, val = m.get("name", ""), int(m.get("value", 0))
                            self.totals[nm] = self.totals.get(nm, 0) + val
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            except Exception:
                pass
            finally:
                conn.close()
    def snapshot(self):
        with self.lock:
            return {"batches": self.batches, "totals": dict(self.totals), "payloads": list(self.payloads)}
    def stop(self):
        self._stop.set()
        try: self._srv.close()
        except OSError: pass
        self._t.join(timeout=2.0)

def uds_req(sock_path, method, path, body=None, cid=None, timeout_s=10.0):
    data = b"" if body is None else body.encode("utf-8")
    hdrs = [f"{method} {path} HTTP/1.1", "Host: localhost", "Connection: close"]
    if cid: hdrs.append(f"X-Client-Id: {cid}")
    if body is not None: hdrs += ["Content-Type: application/json", f"Content-Length: {len(data)}"]
    wire = ("\r\n".join(hdrs) + "\r\n\r\n").encode("utf-8") + data
    t0 = time.perf_counter_ns()
    sk = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sk.settimeout(timeout_s)
    try:
        sk.connect(sock_path); sk.sendall(wire); sk.shutdown(socket.SHUT_WR)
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
    out = subprocess.check_output([BIN, "version"], text=True, stderr=subprocess.STDOUT).strip()
    return [] if out.startswith("bloodpool ") else ["--"]

def write_cfg(path, sock_path, tt_uds, worker_py, f_prim, f_sec, log_path):
    py = sys.executable
    def prov(name, role, flag, prio, fbs):
        fb_yaml = "    fallbacks:\n" + "".join(f"      - {f}\n" for f in fbs) if fbs else ""
        return (
            f"  - name: {name}\n    kind: acp_stdio\n    command: {py}\n"
            f"    args:\n      - -S\n      - -u\n      - {worker_py}\n      - {role}\n      - {flag}\n      - {log_path}\n"
            "    model: bench-model\n    residency: local_only\n    zero_retention: true\n    no_training: true\n"
            f"    priority: {prio}\n{fb_yaml}"
            "    rate_limit:\n      rpm: 100000\n      tpm: 100000000\n      max_concurrency: 32\n"
            "    timeouts:\n      connect_ms: 5000\n      request_ms: 10000\n"
        )
    cfg = (
        f"socket_path: {sock_path}\ntelltale_uds: {tt_uds}\ntelltale_enabled: true\n"
        "max_body_bytes: 1048576\nmax_pool_sessions: 32\n"
        "default_policy:\n  require_zero_retention: true\n  residency: local_only\n"
        "  allow_training: false\n  allow_fallback_cross_region: false\n"
        "allowed_hosts:\n  - 127.0.0.1\nproviders:\n"
        + prov("prim-acp", "prim", f_prim, 0, ["sec-acp", "tert-acp"])
        + prov("sec-acp", "sec", f_sec, 1, ["tert-acp"])
        + prov("tert-acp", "tert", "none", 2, [])
    )
    with open(path, "w", encoding="utf-8") as fh: fh.write(cfg)

def start_daemon(prefix, cfg_path, sock_path, tt_sock):
    cmd = [BIN] + prefix + ["serve", "--config", cfg_path, "--socket", sock_path, "--max-requests", "0", "--telltale-uds", tt_sock]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.perf_counter_ns() + 5_000_000_000
    while time.perf_counter_ns() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"bloodpool exited early (rc={proc.returncode}): {proc.stderr.read()}")
        if os.path.exists(sock_path):
            try:
                if uds_req(sock_path, "GET", "/v1/health", timeout_s=1.0)[0] == 200: return proc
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

def dlp_probe():
    frag_a = "sk" + "-" + ("q" * 20)
    frag_b = "eyJ" + ("m" * 10) + "." + ("n" * 10) + "." + ("p" * 10)
    return f"audit {frag_a} {frag_b}", [frag_a, frag_b]

def main():
    tmp = tempfile.mkdtemp(prefix="bp-fo-", dir="/tmp"); os.chmod(tmp, 0o700)
    gw_dir, tt_dir = os.path.join(tmp, "gw"), os.path.join(tmp, "tt")
    os.makedirs(gw_dir, mode=0o700); os.makedirs(tt_dir, mode=0o700)
    sock, tt_sock = os.path.join(gw_dir, "bloodpool.sock"), os.path.join(tt_dir, "telltale.sock")
    worker_py, log_path = os.path.join(tmp, "worker.py"), os.path.join(tmp, "seen.log")
    f_prim, f_sec = os.path.join(tmp, "prim.fault"), os.path.join(tmp, "sec.fault")
    cfg_path = os.path.join(tmp, "bench.yaml")
    with open(worker_py, "w", encoding="utf-8") as fh: fh.write(ACP_WORKER)
    tt = TelltaleCollector(tt_sock); tt.start()
    write_cfg(cfg_path, sock, tt_sock, worker_py, f_prim, f_sec, log_path)
    prefix = detect_arg_prefix()
    snip, raw_frags = dlp_probe()
    proc = None
    try:
        proc = start_daemon(prefix, cfg_path, sock, tt_sock)
        dir_mode = oct(stat.S_IMODE(os.stat(gw_dir).st_mode))
        sock_mode = oct(stat.S_IMODE(os.stat(sock).st_mode))
        idle_rss = rss_kib(proc.pid)

        # Phase 1: baseline sequential latency & throughput
        base_lats, t0 = [], time.perf_counter_ns()
        for i in range(ITERS):
            st, body, dt = uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"base-{i}"), cid=f"base-{i // 40}")
            if st != 200 or "ok:prim" not in body: raise RuntimeError(f"baseline #{i} failed: {st} {body}")
            base_lats.append(dt)
        base_res = summarise(base_lats, (time.perf_counter_ns() - t0) / 1_000_000_000.0)

        # Phase 2: concurrent UDS load benchmark
        def call_load(i):
            return uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"load-{i}"), cid=f"lw-{i % CONC}-{i // (CONC * 40)}")
        load_lats, load_errs, t1 = [], 0, time.perf_counter_ns()
        with concurrent.futures.ThreadPoolExecutor(max_workers=CONC) as ex:
            for st, _, dt in ex.map(call_load, range(STRESS_N)):
                if st == 200: load_lats.append(dt)
                else: load_errs += 1
        load_res = summarise(load_lats, (time.perf_counter_ns() - t1) / 1_000_000_000.0)
        load_res.update({"workers": CONC, "errors": load_errs})

        # Phase 3: loop-breaker isolation under load
        loop_body = chat_body("repeated loop isolation prompt")
        loop_sts = [uds_req(sock, "POST", "/v1/chat/completions", loop_body, cid="loop-bad")[0] for _ in range(4)]
        healthy_st, _, _ = uds_req(sock, "POST", "/v1/chat/completions", chat_body("healthy-after-loop"), cid="loop-good")

        # Phase 4: live 3-tier cascade failover (prim -> sec -> tert) + DLP redaction
        with open(f_prim, "w", encoding="utf-8") as fh: fh.write("1")
        prim_trip = [uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"{snip} tp-{i}"), cid="fo-c1")[0] for i in range(3)]
        st_sec, body_sec, _ = uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"{snip} sec"), cid="fo-c1")
        sec_prov = json.loads(body_sec).get("provider", "") if st_sec == 200 else ""
        with open(f_sec, "w", encoding="utf-8") as fh: fh.write("1")
        sec_trip = [uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"{snip} ts-{i}"), cid="fo-c2")[0] for i in range(3)]
        st_tert, body_tert, _ = uds_req(sock, "POST", "/v1/chat/completions", chat_body(f"{snip} tert"), cid="fo-c2")
        tert_prov = json.loads(body_tert).get("provider", "") if st_tert == 200 else ""
        st_code, _, _ = uds_req(sock, "GET", "/v1/status")
        post_rss = rss_kib(proc.pid)
        stop_daemon(proc); proc = None

        seen = open(log_path, "r", encoding="utf-8").read() if os.path.exists(log_path) else ""
        tt_snap = tt.snapshot()
        all_tt = "\n".join(tt_snap["payloads"])
        dlp_ok = ("<REDACTED>" in seen) and all(f not in seen for f in raw_frags) and all(f not in all_tt for f in raw_frags)
        res = {
            "backend": "acp_stdio (3-tier live cascade)",
            "socket_modes": {"dir": dir_mode, "socket": sock_mode},
            "rss_kib": {"idle": idle_rss, "post_load": post_rss},
            "baseline_uds": base_res,
            "concurrent_uds_load": load_res,
            "loop_isolation": {"loop_statuses": loop_sts, "healthy_status": healthy_st},
            "failover_cascade": {
                "prim_trip_statuses": prim_trip, "sec_status": st_sec, "sec_provider": sec_prov,
                "sec_trip_statuses": sec_trip, "tert_status": st_tert, "tert_provider": tert_prov,
            },
            "security": {"dlp_redacted_across_failover": dlp_ok},
            "telltale": {"batches": tt_snap["batches"], "failover_total": tt_snap["totals"].get("bloodpool_failover_total", 0)},
        }
        if JSON_OUT:
            with open(JSON_OUT, "w", encoding="utf-8") as fh: json.dump(res, fh, indent=2); fh.write("\n")
        print(json.dumps(res, indent=2))
        assert dir_mode == "0o700" and sock_mode == "0o600", f"bad socket modes: {dir_mode}/{sock_mode}"
        assert load_errs == 0, f"concurrent load had {load_errs} errors"
        assert loop_sts == [200, 200, 429, 429] and healthy_st == 200, f"loop isolation failed: {loop_sts} / {healthy_st}"
        assert st_sec == 200 and sec_prov == "sec-acp", f"sec failover failed: {st_sec} {sec_prov}"
        assert st_tert == 200 and tert_prov == "tert-acp", f"tert cascade failed: {st_tert} {tert_prov}"
        assert dlp_ok, "DLP redaction check failed"
        assert tt_snap["totals"].get("bloodpool_failover_total", 0) >= 2, f"missing failover metrics: {tt_snap['totals']}"
        assert st_code == 200, f"/v1/status returned {st_code}"
    finally:
        stop_daemon(proc); tt.stop(); shutil.rmtree(tmp, ignore_errors=True)

main()
PY
