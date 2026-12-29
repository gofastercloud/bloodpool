# BloodPool Benchmark & Stress Results

Reproducible measurements collected via [`benchmarks/bench_bloodpool.sh`](bench_bloodpool.sh) against the compiled release binary (`blood build --release`). All text uses Australian spelling.

## Environment

| Field | Value |
| --- | --- |
| Timestamp (UTC) | `2026-12-29T19:57:17Z` |
| Platform | Darwin `27.3.0` (`arm64`) |
| CPU | Apple M5 (`10` logical cores) |
| Toolchain | `blood 0.0.26 (#26b18274, store vintage #33f2e756)` |
| Binary | `bloodpool 0.1.0` — **`2.63 MiB`** (`2,756,630` bytes, well under the `<5 MB` target) |
| Backend driver | `acp_stdio` (`python3 -S -u` mock worker) |
| Workload parameters | `ctrl_iters=200`, `iters=50`, `warmup=10`, `concurrency=8`, `stress_total=64` |

## Reproducing

```bash
# Default run (builds ./bloodpool --release if absent)
./benchmarks/bench_bloodpool.sh

# Custom sample sizes and JSON output
BENCH_CTRL_N=200 BENCH_ITERS=50 BENCH_WARMUP=10 BENCH_CONC=8 BENCH_STRESS_N=64 \
  BENCH_JSON_OUT=/tmp/bloodpool-bench.json ./benchmarks/bench_bloodpool.sh
```

The harness uses a hardened `0700` temp directory under `/tmp` (keeping Unix socket paths well below the `104`-byte `sun_path` limit), verifies peer UID auth, DLP redaction, failover switching, loop-breaker trips, absent-socket degradation, and all 9 canonical `bloodpool_*` Telltale metrics. Synthetic DLP probe strings are assembled dynamically at runtime.

## Startup & Memory Footprint

| Metric | Value |
| --- | --- |
| Binary size (`--release`) | **`2.63 MiB`** (`2,756,630` bytes) |
| Cold start to first `GET /v1/health` `200` (Phase A, cold page cache) | `42.34 ms` |
| Cold start to first `GET /v1/health` `200` (Phase B, warm page cache) | `12.84 ms` |
| Idle RSS | **`2,784 KiB`** (`2.72 MiB`) |
| Peak RSS (sampled every `25 ms` during stress) | **`3,440 KiB`** (`3.36 MiB`) |
| Final RSS (post-stress) | `2,912 KiB` (`2.84 MiB`) |
| Live Telltale idle / final RSS | `2,784 KiB` / `3,440 KiB` |

## UDS Gateway Latency & Throughput

| Workload | n | req/s | min (ms) | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) | mean (ms) | Errors |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `GET /v1/health` (sequential) | 200 | **27,547.4** | 0.026 | **0.030** | **0.035** | **0.053** | 0.344 | 0.032 | 0 |
| `GET /v1/status` (sequential) | 200 | **27,673.5** | 0.028 | **0.032** | **0.038** | **0.041** | 0.042 | 0.032 | 0 |
| Loop-breaker `429` fast-path reject | 28 | **29,942.4** | 0.027 | **0.028** | **0.046** | **0.080** | 0.093 | 0.033 | 0 |
| `POST /v1/chat/completions` clean (`acp_stdio`) | 50 | 36.4 | 23.176 | 26.352 | 32.770 | 36.377 | 36.413 | 27.446 | 0 |
| `POST /v1/chat/completions` DLP-heavy (`acp_stdio`) | 50 | 36.4 | 23.274 | 26.910 | 32.128 | 33.744 | 34.059 | 27.357 | 0 |
| `POST /v1/chat/completions` live Telltale (`acp_stdio`) | 50 | 36.7 | 20.445 | 26.234 | 36.366 | 38.200 | 38.789 | 27.205 | 0 |
| Concurrent stress (`8` workers, `acp_stdio`) | 64 | 35.1 | 26.717 | 226.130 | 240.891 | 248.546 | 249.031 | 213.889 | 0 |

### Interpretation

- Control-plane UDS dispatch (`health`, `status`, and loop-breaker rejection) consistently completes in **`~30 µs` p50** (`>27,500 req/s`).
- `acp_stdio` chat latency (`~26.4 ms` p50) is dominated by per-request subprocess creation (`python3 -S -u`), JSON-RPC `initialize` + `session/new` + `session/prompt`, and `SIGKILL(-pgid)` teardown (see finding #4 below).
- Under `8` concurrent workers, throughput remains steady (`35.1 req/s`, `0` errors) and p50 scales linearly to `226.130 ms` (`~8 × 27 ms`), matching `GatewayDaemon.serve_listener`'s sequential accept loop.

## Layer-1 DLP Overhead & Verification

Each DLP-heavy prompt contained six synthetic patterns constructed dynamically at runtime (credential prefix, auth scheme, JWT-shaped token, email address, Australian phone number, and synthetic block markers).

| Metric | Value |
| --- | --- |
| p50 delta vs clean prompt | **`+0.558 ms`** (`+2.1%` over `acp_stdio` baseline) |
| p95 delta vs clean prompt | `-0.642 ms` (within subprocess spawn variance) |
| Redaction verified at worker | **`true`** (`<REDACTED>` observed; zero raw fragments leaked) |
| Total gateway redactions (incl. warmup) | `360` (`60` requests × `6` patterns) |

## Loop-Breaker & Failover Behaviour

| Check | Result |
| --- | --- |
| Loop breaker trip point | Request **`#3`** (`2` allowed `200`, `28` blocked `429 loop_circuit_open`) |
| Loop breaker reject latency | p50 **`0.028 ms`**, p95 **`0.046 ms`**, p99 **`0.080 ms`** (`29,942.4 req/s`) |
| Failover trip sequence (`primary-bench`) | `[502, 502, 502]` (`26.751`, `27.763`, `29.347 ms`) |
| Post-trip failover request | HTTP **`200`** via **`secondary-bench`** in **`25.559 ms`** |
| Router state after failover | `primary-bench: Open` (`breaker_trips: 1`, `failovers_from: 1`), `secondary-bench: Closed` (`failovers_to: 1`) |
| Session pool counters (Phase A) | `warm_hits: 186`, `cold_misses: 4`, `prefix_hits: 188`, `prefix_misses: 2`, `prefix_cache.hits: 376` |

## Live `bloodpool_*` Telltale Metrics

| Metric | Value |
| --- | --- |
| Live Telltale p50 delta vs baseline | **`-0.118 ms`** (`-0.4%`, within measurement noise) |
| Batches received by `telltale.sock` collector | **`61`** (`549` total samples) |
| Canonical metrics present | **`9 / 9`** |
| Absent socket degradation (`absent.sock`) | HTTP **`200`**, `telltale_noops: 1`, zero errors |

Verified canonical metrics received live (`61` samples each):

- `bloodpool_tokens_input_total` (`total: 0` — mock ACP worker does not report token counts)
- `bloodpool_tokens_output_total` (`total: 0`)
- `bloodpool_tokens_cached_total` (`total: 0`)
- `bloodpool_ttft_ms` (`total: 0`)
- `bloodpool_req_duration_ms` (`total: 0`)
- `bloodpool_pool_warm_hits_total` (`total: 60`)
- `bloodpool_failover_total` (`total: 0`)
- `bloodpool_dlp_redactions_total` (`total: 6`)
- `bloodpool_cost_usd_micros` (`total: 0`)

## Actionable Findings Discovered During Benchmarking

These issues sit outside task #16's owned files and were deliberately left untouched for focused follow-up tasks:

1. **`src/main.blood:collect_argv()` skips the first CLI argument:** It begins iterating `std.sys.Env.arg(i)` at `i = 1u64`, whereas Blood `0.0.26` returns the first user argument at index `0`. Without a leading dummy argument (`./bloodpool -- serve ...`), all commands print usage and exit `0`. The harness probes and applies `--` automatically when needed.
2. **Blood `0.0.26` `http.Client.Live` rejects loopback mock HTTP upstreams:** Plain `http://127.0.0.1:<port>` fails with `RequestError.Insecure`, and self-signed `https://127.0.0.1:<port>` (even with `SSL_CERT_FILE`) fails with `RequestError.PrivateAddress`. Consequently, end-to-end local benchmarking uses `acp_stdio`.
3. **Telltale non-blocking read spin reports spurious `noop` despite successful delivery:** All `61/61` batches (`549` samples) were received and answered with `200 OK` by the mock collector, yet `gateway.telltale_noops` recorded `61` because `read_status_bounded` spins without `poll` wait up to `max_polls: 64` before the collector thread writes its status line.
4. **`src/main.blood:dispatch_acp_provider()` creates and destroys an `AcpPool` per request:** Reusing a persistent `AcpPool` inside `PoolRuntime` would eliminate the per-request subprocess spawn/handshake/teardown overhead (~25 ms) and deliver warm ACP throughput orders of magnitude higher than `36 req/s`.
5. **Client half-close requirement in `GatewayDaemon.serve_one()`:** `read_bounded_conn` reads until EOF (`n == 0`), so UDS clients must call `shutdown(SHUT_WR)` after sending the HTTP request to avoid blocking until timeout.
