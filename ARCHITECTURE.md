# BloodPool Architecture

BloodPool is a security-first, warm multi-provider agent and LLM multiplexer written in pure Blood (`0.0.26`) under the MIT licence. It enforces strict layering, zero caller lock-in, explicit capability tracking, and optional native telemetry.

## Layer Ordering

`bandage.toml` enforces a strict top-down dependency graph. Higher layers may depend on lower layers, never the reverse:

```mermaid
flowchart TD
    main["bloodpool.main (CLI)"] --> server["bloodpool.server (UDS gateway + MCP)"]
    server --> telemetry["bloodpool.telemetry (optional Telltale)"]
    server --> providers["bloodpool.providers (ACP + HTTP/SSE)"]
    server --> routing["bloodpool.routing (AIMD + failover)"]
    server --> pool["bloodpool.pool (prefix cache + sessions)"]
    server --> security["bloodpool.security (Layer-1 DLP + SSRF)"]
    server --> model["bloodpool.model (IR + config + Secret)"]
    providers --> security
    providers --> model
    routing --> model
    pool --> model
    security --> model
```

| Layer | Files | Responsibility |
| --- | --- | --- |
| `bloodpool.model` | `src/model/types.blood`, `src/model/config.blood` | Provider-agnostic IR (`ChatRequest`, `ChatResponse`, `TokenUsage`, `StreamEvent`), provider profiles (`acp_stdio`, `gemini`, `anthropic`, `openai_compat`, `matilda_au`, `ollama`), strict YAML 1.2.2 loader (`pkg/yaml`), `ZdrPolicy` / `DataResidency` types, and linear `SecretCredential` custody. |
| `bloodpool.security` | `src/security/dlp.blood` | Pure Layer-1 DLP and egress firewall: strict host allowlist, trailing-dot and IPv6-mapped IMDS/private-IP SSRF guard, fail-closed plain-HTTP refusal with credentials, regional residency enforcement, and pre-egress secret/PII redaction with deterministic counters. |
| `bloodpool.pool` | `src/pool/prefix_cache.blood`, `src/pool/session_pool.blood` | Canonical length-prefixed prompt SHA-256 hashing with `pkg/cache` LRU pinning and `pkg/pool` keyed warm session reuse, health probes, drain state preservation, and per-provider concurrency caps. |
| `bloodpool.routing` | `src/routing/pacing.blood`, `src/routing/failover.blood` | Priority AIMD token-bucket RPM/TPM pacing (`pkg/ratelimit` + `pkg/schedule`), circuit breakers, rolling-window quota-exhaustion classification (`429`/`529`/credit-limit wording gated strictly on pressure statuses), and deterministic `primary -> fallback` failover. |
| `bloodpool.providers` | `src/providers/acp_pool.blood`, `src/providers/http_adapters.blood` | Persistent warm ACP v1 JSON-RPC 2.0 (`pkg/jsonrpc`) stdio worker pool (`own_group: true` + `SIGKILL(-pgid)` teardown) and direct HTTP/SSE/NDJSON adapters (`pkg/http`, `max_redirects = 0`, finite timeouts) with `provider_response_id` dedup and explicit `cached_tokens` normalisation. |
| `bloodpool.telemetry` | `src/telemetry/telltale.blood` | Optional native Telltale metrics emitter over `0700` UDS (`telltale.sock`) under the `bloodpool_*` namespace with bounded non-blocking I/O and silent no-op degradation when absent or disabled. |
| `bloodpool.server` | `src/server/uds_gateway.blood`, `src/server/mcp_server.blood` | Hardened `0700` UDS HTTP/JSON daemon (`SO_PEERCRED`/`getpeereid` UID auth, bounded head/body limits, per-client budget and loop circuit breakers) and consolidated stdio MCP server (`pkg/mcp`, `pkg/mcp.stdio`). |
| `bloodpool.main` | `src/main.blood` | CLI entrypoint (`serve`, `status`, `health`, `doctor`, `mcp`, `chat`, `help`, `version`), runtime composition, and live capability wiring. |

## Request Lifecycle

1. **Ingress and Peer Authentication:** A client connects over a `0600` Unix domain socket inside a `0700` directory. The gateway verifies the kernel-reported peer UID (`SO_PEERCRED` on Linux, `getpeereid` on macOS) and rejects unauthorised callers fail-closed.
2. **Bounded Parsing and Client Guard:** Request head, headers, and body are parsed with strict bounds using `pkg/http`. Each UID-scoped client bucket enforces sliding-window request/token/cost budgets and a repeated-request loop circuit breaker.
3. **Layer-1 DLP Redaction:** Secrets (credential prefixes, auth schemes, PEM blocks, JWTs) and PII (email addresses, phone numbers) are redacted before egress, incrementing deterministic redaction counters.
4. **Routing and Pacing:** `FailoverRouter` walks the `primary -> fallback` chain, filtering out disabled, policy-denied, cross-region-denied, open-circuit, and rate-limited candidates while preserving burst headroom for `Interactive` traffic.
5. **Warm Session Acquisition:** `SessionPool` computes the canonical prompt prefix SHA-256 hash and prefers a healthy pinned warm session under its concurrency cap.
6. **Provider Dispatch and Deduplication:**
   - HTTP providers validate the resolved URL against `EgressPolicy`, attach credentials from linear `SecretCredential` custody, disable redirects (`max_redirects = 0`), normalise streaming token usage and `cached_tokens`, and update `PoolRuntime.dedup` in place so `provider_response_id` deduplication persists across requests.
   - ACP providers dispatch JSON-RPC 2.0 `session/prompt` calls to isolated `own_group` stdio workers with keep-alive reuse and bounded crash recycling.
7. **Reconciliation and Optional Telemetry:** Token usage and cost reconcile against the client budget, breaker/probe state updates, and metrics emit best-effort to Telltale over UDS without blocking or failing the request when Telltale is unavailable.

## Consolidated MCP Interface

`bloodpool mcp` runs a newline-delimited stdio MCP server built on `pkg/mcp`, `pkg/mcp.stdio`, and `pkg/jsonrpc`, exposing four tools:

- `bloodpool_status` — returns server counters, failover totals, pool occupancy, and provider state.
- `bloodpool_health` — reports aggregate and per-provider health (`Healthy`, `Degraded`, `Unhealthy`, `Draining`).
- `bloodpool_route` — runs a DLP-redacted inference request through the routing and session pool layers.
- `bloodpool_drain` — toggles provider drain mode without discarding underlying probe-driven health.

## Optional Telltale Telemetry

When enabled, BloodPool emits nine canonical metrics under `bloodpool_*`:

- `bloodpool_tokens_input_total`
- `bloodpool_tokens_output_total`
- `bloodpool_tokens_cached_total`
- `bloodpool_ttft_ms`
- `bloodpool_req_duration_ms`
- `bloodpool_pool_warm_hits_total`
- `bloodpool_failover_total`
- `bloodpool_dlp_redactions_total`
- `bloodpool_cost_usd_micros`

Precedence: `--no-telltale` or `telltale_enabled: false` disables emission immediately; otherwise `--telltale-uds` > `TELLTALE_UDS` > `cfg.telltale_uds` > `$XDG_RUNTIME_DIR/telltale.sock`.

## Blood Ownership & Determinism

- All time-dependent logic in `pool`, `routing`, `telemetry`, and `server` operates on explicit monotonic timestamps (`now_ns: u64`) or injectable clock services, keeping unit tests deterministic with zero wall-clock sleeps.
- `SecretCredential` and `AcpPool` are `linear` structs so credentials are wiped and worker process groups are torn down deterministically.
- Stateful handlers (`TelltaleEmitter.emit_batch`, `GatewayDaemon.handle_http_bytes`, `McpServer.feed_message`) thread state explicitly via move-and-return or `mut` references so updates cannot be lost silently through value copies.
