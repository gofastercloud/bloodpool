# BloodPool

A tiny, security-first warm multi-provider agent and LLM multiplexer daemon written in pure Blood (`0.0.26`) under the MIT licence.

BloodPool works with any coding agent, CLI, or application over a hardened `0700` Unix domain socket, OpenAI-compatible HTTP/JSON, and stdio MCP — zero caller lock-in, strict egress security from day one, and optional native Telltale telemetry.

## Highlights

- **Security First:** Zero-trust Layer-1 DLP and secret/PII redaction before egress, strict host allowlist, trailing-dot and IPv6-mapped IMDS/private-IP SSRF guard, fail-closed refusal of non-loopback plain HTTP with credentials, regional data-residency and ZDR enforcement, and `std.crypto.Secret` credential custody.
- **Warm Multiplexing:** Persistent warm ACP v1 stdio worker pools (`own_group` isolation and `SIGKILL(-pgid)` teardown), canonical prompt prefix SHA-256 cache pinning, and direct HTTP/SSE/NDJSON adapters (`anthropic`, `gemini`, `openai_compat`, `matilda_au`, `ollama`) with persistent `provider_response_id` deduplication and explicit `cached_tokens` normalisation.
- **Resilient Routing:** Priority AIMD token-bucket RPM/TPM pacing, circuit breakers, rolling-window quota-exhaustion classification (`429`/`529`/credit-limit wording gated strictly on pressure statuses), and deterministic `primary -> fallback` failover.
- **Optional Telltale Telemetry:** Emits `bloodpool_*` metrics over `telltale.sock` when present and enabled, degrading silently to a no-op when absent or disabled (`--no-telltale`).

## Quick Start

Verify the toolchain and test suite:

```bash
blood check && bandage && blood test
```

Build the binary:

```bash
blood build --release
```

Run diagnostics against your configuration:

```bash
./bloodpool doctor --config ./config.yaml
```

## CLI Commands

| Command | Description |
| --- | --- |
| `serve` | Start the hardened `0700` Unix-socket gateway daemon (`0600` socket, peer UID auth). |
| `status` | Query `GET /v1/status` from a running gateway. |
| `health` | Query `GET /v1/health` (exits `0` when healthy, `1` when degraded or unreachable). |
| `doctor` | Validate YAML config, egress policy, credential env presence, socket directory permissions, and telemetry settings without printing secret values. |
| `mcp` | Run the consolidated stdio MCP server (`bloodpool_status`, `bloodpool_route`, `bloodpool_health`, `bloodpool_drain`). |
| `chat` | Send a single prompt via the running gateway UDS or directly in-process when `--config` is supplied. |
| `help` | Print CLI usage. |
| `version` | Print the BloodPool version banner. |

### Common Options

- `--config <path>` — Path to gateway YAML config (fallback: `BLOODPOOL_CONFIG`, then `$HOME/.config/bloodpool/config.yaml`).
- `--socket <path>` — Unix domain socket path (fallback: `BLOODPOOL_SOCKET`, config `socket_path`, then `$XDG_RUNTIME_DIR/bloodpool/bloodpool.sock`).
- `--telltale-uds <path>` — Override Telltale ingest socket path (precedence over `TELLTALE_UDS` and config).
- `--no-telltale` — Disable Telltale telemetry emission.
- `--model <name>`, `--provider <name>`, `--prompt <text>`, `--system <text>`, `--max-tokens <n>` — Options for `chat`.
- `--max-requests <n>` — Optional request cap for `serve` (`0` = unlimited).

## Example Configuration

Credentials are always referenced via environment variable names (`cred_env`); placing credential-bearing headers in `headers` fails validation.

```yaml
socket_path: /run/user/1000/bloodpool/bloodpool.sock
telltale_enabled: true
max_body_bytes: 4194304
max_pool_sessions: 16

default_policy:
  require_zero_retention: true
  residency: au
  allow_training: false
  allow_fallback_cross_region: false

allowed_hosts:
  - api.example.com
  - 127.0.0.1

providers:
  - name: primary-au
    kind: matilda_au
    endpoint: https://api.example.com
    model: example-model
    cred_env: PRIMARY_API_CRED
    residency: au
    zero_retention: true
    no_training: true
    priority: 0
    fallbacks:
      - local-ollama
    rate_limit:
      rpm: 60
      tpm: 100000
      max_concurrency: 8
    timeouts:
      connect_ms: 5000
      first_token_ms: 30000
      request_ms: 120000

  - name: local-ollama
    kind: ollama
    endpoint: http://127.0.0.1:11434
    model: llama3.2
    residency: local_only
    zero_retention: true
    no_training: true
    priority: 1
```

## Gateway HTTP-over-UDS Endpoints

- `POST /v1/chat/completions` — OpenAI-compatible chat completions request/response.
- `POST /v1/acp` — Validated JSON-RPC 2.0 dispatch to an enabled `acp_stdio` worker pool.
- `GET /v1/status` — Gateway counters, dedup stats, failover counts, pool stats, and per-provider pacing/breaker state.
- `GET /v1/health` — Returns HTTP `200` when at least one enabled provider is healthy or degraded, `503` otherwise.

## Consolidated MCP Tools

Run `bloodpool mcp --config ./config.yaml` from any MCP-capable client to access:

- `bloodpool_status` — Inspect gateway, pool, failover, and provider metrics.
- `bloodpool_health` — Check aggregate and per-provider health.
- `bloodpool_route` — Dispatch a DLP-redacted inference request with optional `provider`, `residency`, and `require_zero_retention` overrides.
- `bloodpool_drain` — Drain or un-drain a named provider without losing its underlying probe-driven health state.

## Benchmarks

Verified release-build measurements on macOS `27.3.0` (`arm64`, Apple M5, Blood `0.0.26`) via [`benchmarks/bench_bloodpool.sh`](benchmarks/bench_bloodpool.sh) (full breakdown and caveats in [`benchmarks/RESULTS.md`](benchmarks/RESULTS.md)):

| Metric | Result |
| --- | --- |
| Release binary size | **`2.63 MiB`** (`2,756,630` bytes) |
| RSS (idle / peak under 8-worker stress) | **`2.72 MiB`** / **`3.36 MiB`** |
| Cold start to first `/v1/health` `200` | `12.84 ms` (warm cache) / `42.34 ms` (cold cache) |
| `GET /v1/health` UDS latency / throughput | **`0.030 ms` p50** / `0.035 ms` p95 / `0.053 ms` p99 (**`27,547 req/s`**) |
| `GET /v1/status` UDS latency / throughput | **`0.032 ms` p50** / `0.038 ms` p95 / `0.041 ms` p99 (**`27,674 req/s`**) |
| Loop-breaker `429` fast-path rejection | Trips at `#3`; **`0.028 ms` p50** / `0.046 ms` p95 / `0.080 ms` p99 (**`29,942 req/s`**) |
| `POST /v1/chat/completions` (`acp_stdio` mock) | `26.352 ms` p50 (`36.4 req/s`); concurrent `8`-worker stress: `35.1 req/s`, `0` errors |
| Layer-1 DLP overhead (6 synthetic patterns/req) | `+0.558 ms` p50 (`+2.1%`); `360` redactions verified, zero raw leakage |
| Failover (`primary` `502` × 3 → `secondary`) | HTTP `200` via `secondary-bench` in **`25.559 ms`** |
| Live Telltale (`bloodpool_*`) | `9/9` canonical metrics delivered (`61` batches, `549` samples); absent socket degrades silently to HTTP `200` |

## Documentation

- [ARCHITECTURE.md](ARCHITECTURE.md) — Layer ordering, request lifecycle, pooling, routing, and telemetry design.
- [SECURITY.md](SECURITY.md) — Threat model, DLP/SSRF controls, credential custody, and vulnerability reporting.
- [benchmarks/RESULTS.md](benchmarks/RESULTS.md) — Reproducible benchmark methodology, full percentile tables, and follow-up findings.
- [skills/bloodpool/SKILL.md](skills/bloodpool/SKILL.md) — Generic integration skill guide for coding agents and CLI tools.

## Licence

MIT — see [LICENSE](LICENSE).
