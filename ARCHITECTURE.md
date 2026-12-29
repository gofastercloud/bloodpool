# BloodPool Architecture

BloodPool is a security-first, warm multi-provider agent and LLM multiplexer written in pure Blood (`0.0.26`, `CACHE_FORMAT` 43) under the MIT licence. It enforces strict top-down layering, zero caller lock-in, explicit capability tracking, and optional native telemetry.

## Layer Ordering

`bandage.toml` enforces a strict top-down dependency graph. Higher layers may depend on lower layers, never the reverse:

```mermaid
flowchart TD
    main["bloodpool.main (CLI)"] --> server["bloodpool.server (UDS gateway + MCP)"]
    server --> telemetry["bloodpool.telemetry (Telltale + OTLP)"]
    server --> providers["bloodpool.providers (ACP + HTTP/SSE + pinned TLS)"]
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
| `bloodpool.model` | `src/model/types.blood`, `src/model/config.blood` | Provider-agnostic IR (`ChatRequest`, `ChatResponse`, `TokenUsage`, `StreamEvent`), provider profiles (`acp_stdio`, `gemini`, `anthropic`, `openai_compat`, `matilda_au`, `ollama`), strict YAML 1.2.2 loader (`pkg/yaml`), `ZdrPolicy` / `DataResidency` types, `REDACTED_VALUE` (`"<REDACTED>"`), and linear `SecretCredential` custody (`std.crypto.Secret<Vec<u8>>`). |
| `bloodpool.security` | `src/security/dlp.blood` | Pure Layer-1 DLP and egress firewall: strict host allowlist, URL character/structure hardening, trailing-dot and IPv6-mapped IMDS/private-IP SSRF guard, fail-closed plain-HTTP refusal with credentials, regional residency/ZDR enforcement, and pre-egress secret/PII redaction with deterministic `RedactionCounters`. |
| `bloodpool.pool` | `src/pool/prefix_cache.blood`, `src/pool/session_pool.blood` | Domain-separated (`bloodpool-prefix-v1\0`) length-prefixed prompt SHA-256 hashing with `pkg/cache` (`cache.Lru`) pinning and `pkg/pool` (`pool.KeyedPool`) warm session reuse, linear `SessionLease`, health probes, separate `base_health` / `draining` state, and per-provider concurrency caps. |
| `bloodpool.routing` | `src/routing/pacing.blood`, `src/routing/failover.blood` | Priority AIMD token-bucket RPM/TPM pacing (`pkg/ratelimit` + `pkg/schedule`), per-provider circuit breakers (`Closed`, `Open`, `HalfOpen`), rolling-window quota-exhaustion classification (`429`/`529`/`403` pressure-status gated), and deterministic `primary -> fallback` failover. |
| `bloodpool.providers` | `src/providers/acp_pool.blood`, `src/providers/http_adapters.blood`, `src/providers/tls_openssl.blood` | Linear persistent warm ACP v1 JSON-RPC 2.0 (`pkg/jsonrpc`) stdio worker pool (`own_group: true` + `SIGKILL(-pgid)` teardown), direct HTTP/SSE/NDJSON adapters (`pkg/http`, `max_redirects = 0`, finite timeouts, `ResponseIdDedup`, explicit `cached_tokens` normalisation), and optional `tls.openssl` backend selection with verify-before-send single-session pinning (`PinnedTlsTransport.FailClosed` on Blood `0.0.26`). |
| `bloodpool.telemetry` | `src/telemetry/telltale.blood`, `src/telemetry/otlp.blood` | Optional native Telltale emitter over `0700` UDS (`telltale.sock`) under the `bloodpool_*` namespace and optional pure-Blood OTLP/HTTP JSON GenAI span/metric exporter mirroring `otel.http` semantics; both degrade silently to no-ops when absent or disabled. |
| `bloodpool.server` | `src/server/uds_gateway.blood`, `src/server/mcp_server.blood` | Hardened `0700` UDS HTTP/JSON daemon (`0600` socket, `SO_PEERCRED`/`getpeereid` peer UID auth, bounded head/body parsing, UID-scoped budget and loop circuit breakers) and consolidated stdio MCP server (`pkg/mcp`, `pkg/mcp.stdio`, `pkg/jsonrpc`). |
| `bloodpool.main` | `src/main.blood` | CLI entrypoint (`serve`, `status`, `health`, `doctor`, `mcp`, `chat`, `help`, `version`), `CredCache` preloading outside `http.Client.Live`, `PoolRuntime` composition, and live capability wiring. |

## Request Lifecycle

1. **Ingress and Peer Authentication:** A caller connects to a `0600` Unix domain socket inside a `0700` parent directory (`GatewayServerConfig.validate`, `prepare_socket_dir`, `listen_hardened`). Both `GatewayDaemon.serve_one` and `GatewayDaemon.handle_http_bytes` verify kernel-reported peer identity (`SO_PEERCRED` on Linux, `getpeereid` on macOS) against non-empty `allowed_uids` and reject unauthorised callers fail-closed with HTTP `403`.
2. **Bounded Parsing and Client Guard:** HTTP/1.x frames are read up to `max_head_bytes + max_body_bytes` and parsed with `http.next_request_with_limits`. Oversized payloads fail closed with HTTP `413`. Each caller receives a UID-scoped key (`uid:<peer_uid>` or `uid:<peer_uid>:<sanitised_tag>`) checked by `ClientGuard.check_and_reserve` against sliding-window request/token/cost budgets and a repeated-request SHA-256 fingerprint loop circuit breaker (returning HTTP `429` on breach).
3. **Layer-1 DLP Redaction:** On `/v1/chat/completions`, `/v1/acp`, MCP `bloodpool_route`, and CLI `chat --config`, prompts, system prompts, tool descriptions, and tool parameter schemas pass through `bloodpool.security.redact_request` or `redact_text` before leaving the boundary. Matches are replaced with `<REDACTED>` and counted deterministically (`dlp_redactions`).
4. **Routing and Pacing:** `FailoverRouter.route` walks `primary -> fallbacks` deterministically, recording every skipped candidate with a `SkipReason` (`Disabled`, `PolicyDenied`, `CrossRegionDenied`, `CircuitOpen`, `HalfOpenFull`, `Paced`, `Duplicate`, `Missing`). `Pacer` reserves burst headroom for `Interactive` traffic (`normal_cap_bps = 8_500`, `batch_cap_bps = 6_000`, `BPS_SCALE = 10_000`) and applies AIMD multiplicative decrease with `pkg/schedule` backoff on congestion.
5. **Warm Session Acquisition:** `SessionPool.acquire_for_request` computes the canonical prompt prefix SHA-256 digest and prefers a healthy, non-draining warm session under the provider's concurrency cap, returning a linear `SessionLease`.
6. **Provider Dispatch and Deduplication:**
   - **HTTP/SSE/NDJSON providers (`http_adapters.blood`):** Validate the resolved target URL with `bloodpool.security.validate_egress`, attach credentials from linear `SecretCredential` custody (`x-api-key` for Anthropic, `x-goog-api-key` for Gemini, `Authorization: Bearer` via `with_bearer` for OpenAI-compatible, Matilda AU, and Ollama), zeroise the staging string immediately, disable automatic redirects (`max_redirects = 0`), normalise streaming token usage and `cached_tokens`, redact non-2xx upstream error snippets (first 256 bytes), and mutate `rt.dedup` (`ResponseIdDedup`, default `4_096` entries) in place so `provider_response_id` deduplication persists across requests.
   - **Pinned TLS path (`tls_openssl.blood`):** Opens one session via `PinnedTlsTransport.open_session`, verifies TLS version, validity window, RFC 6125 SAN match, revocation policy, and constant-time SHA-256 pin strictly *before* materialising credentials or transmitting HTTP bytes, and binds the subsequent send to the same `session_id` via `SessionBinding`.
   - **ACP workers (`acp_pool.blood`):** Dispatch JSON-RPC 2.0 `initialize`, `session/new`, and `session/prompt` calls to isolated `own_group: true` stdio workers with keep-alive reuse, frame/notification limits, and bounded crash recycling. Note that the current `dispatch_acp_provider` helper in `src/main.blood` spawns and shuts down a fresh `AcpPool` per call; persistent daemon-wide pool reuse is implemented inside `AcpPool` itself.
7. **Reconciliation and Optional Telemetry:** Actual token usage and `cost_usd_micros` reconcile against the client budget via `ClientGuard.reconcile_usage` (releasing the reservation on upstream failure), pool probes and breaker state update, and request metrics emit best-effort to Telltale without failing or blocking the response when absent or disabled.

## Hardened `0700` UDS Gateway

`src/server/uds_gateway.blood` exposes four endpoints:

- `POST /v1/chat/completions` — OpenAI-compatible JSON chat completion endpoint with DLP redaction, budget/loop guarding, and `prompt_tokens_details.cached_tokens` normalisation.
- `POST /v1/acp` — JSON-RPC 2.0 validated (`jsonrpc.parse_incoming_bytes`), DLP-redacted ACP dispatch endpoint.
- `GET /v1/status` — Gateway counters (`requests_total`, `auth_denied`, `budget_denied`, `loop_trips`, `body_too_large`, `dlp_redactions`, `tracked_clients`, `telltale_emitted`, `telltale_noops`) plus backend router/pool/dedup snapshot.
- `GET /v1/health` — Returns HTTP `200` when at least one enabled provider is neither `Unhealthy` nor `Draining`, otherwise HTTP `503`.

Default limits in `GatewayServerConfig`:

| Setting | Default | Purpose |
| --- | --- | --- |
| `require_0700_dir` | `true` | Rejects socket parent directories whose mode bits are not strictly `0700`. |
| `REQUIRED_SOCKET_MODE` | `0600` (`384`) | Restricts socket access to the owner UID at bind time. |
| `max_body_bytes` | `4 MiB` (`4_194_304`) | Bounds inbound HTTP request bodies. |
| `max_head_bytes` / `max_headers` | `http.MAX_HEAD` / `http.MAX_HEADERS` | Delegates header bounds to 1P `pkg/http`. |
| `max_clients` | `256` | Bounds tracked UID-scoped buckets with oldest-`last_seen_ns` eviction. |
| `backlog` | `64` | Bounded listen backlog. |
| `budget` | `60` req / `200_000` tok / `$5` (`5_000_000` µUSD) per `60 s` | Sliding-window per-client quota. |
| `loop_breaker` | `3` repeats in `30 s`, `30 s` cooldown | Trips on repeated identical `(path, body)` SHA-256 fingerprints. |

Socket resolution precedence: `--socket` > `BLOODPOOL_SOCKET` > `cfg.socket_path` > `$XDG_RUNTIME_DIR/bloodpool/bloodpool.sock` > `/tmp/bloodpool/bloodpool.sock`.

## Credential & Bearer Hygiene

- Credentials enter exclusively from environment variables referenced by `cred_env` (or `api_key_env` alias during YAML parsing), never from inline YAML header maps.
- `is_credential_header_name` rejects `authorization`, `x-api-key`, `proxy-authorization`, `cookie`, and `x-auth-token` case-insensitively in `ProviderProfile.headers`, `HttpAdapterConfig.extra_headers`, and `OtlpConfig.extra_headers`.
- `SecretCredential` wraps `std.crypto.Secret<Vec<u8>>` as a linear type; `SecretCredential.from_mut` wipes the caller's staging buffer in place (`Wipe + std.Storable`), `with_bytes` grants scoped read-only access, `zeroize` clears contents in place, and `wipe` consumes and wipes the handle.
- In `src/main.blood`, `preload_credentials` loads configured provider credentials into a linear `CredCache` before entering `RuntimeGatewayBackend` / `RuntimeMcpBackend`, avoiding non-shareable `std.sys.Env` inside `http.Client.Live` worker layers (which Blood `0.0.26` rejects with `[access] worker_violation`).
- Custom `std.Show` and `std.Json` implementations on `ProviderProfile`, `GatewayConfig`, `HttpAdapterConfig`, `OtlpConfig`, `SecretCredential`, and `DlpError` unconditionally mask sensitive values using `std.Redacted<str>` and `REDACTED_VALUE` (`"<REDACTED>"`).
- Both `http_adapters.blood` and `otlp.blood` call `std.text.zeroize` on temporary bearer/header strings immediately after constructing the `http.ClientRequest`.

## Layer-1 DLP & Provider Failover

- **Layer-1 DLP (`src/security/dlp.blood`):** Pure policy gate evaluated on every outbound HTTP request (`validate_egress`) and on prompt/tool/system/ACP text (`redact_text_counted`, `redact_request`). Enforces strict non-wildcard host allowlisting, ASCII-only URL hygiene, IPv4/IPv6/metadata SSRF blocking, transport confidentiality, `DataResidency` / `ZdrPolicy`, and redaction of credential prefixes, bearer auth schemes, PEM blocks, JWTs, email addresses, and phone numbers.
- **Provider Failover (`src/routing/failover.blood`):** Default `BreakerConfig` opens after `3` consecutive failures (`cooldown_ns = 30 s`), allows `1` concurrent `HalfOpen` probe, and closes after `2` consecutive probe successes. A rolling `60 s` window trips to quota exhaustion after `3` pressure events (`quota_cooldown_ns = 300 s`). `classify_failure` gates quota-exhaustion message heuristics strictly on HTTP `429`, `529`, and `403` (or explicit `RateLimit`/`Overloaded`/`QuotaExhausted` categories) — never on `400`, `401`, `404`, or `422`.

## Consolidated MCP Interface

`bloodpool mcp` runs a newline-delimited stdio MCP server built on `pkg/mcp`, `pkg/mcp.stdio`, and `pkg/jsonrpc`, exposing four tools with `additionalProperties: false` / `@std.Json(deny_unknown_fields)`:

- `bloodpool_status` — server counters, failover totals, pool occupancy, and provider routing state.
- `bloodpool_health` — aggregate and per-provider health (`Healthy`, `Degraded`, `Unhealthy`, `Draining`).
- `bloodpool_route` — runs a DLP-redacted inference request (`max_prompt_bytes = 262_144`) through routing and session pooling.
- `bloodpool_drain` — toggles provider drain mode without discarding underlying probe-driven `base_health`.

## Optional Telemetry

### Native Telltale UDS (`src/telemetry/telltale.blood`)

When enabled, BloodPool emits nine canonical metrics under `bloodpool_*` to `POST /v1/ingest` over a `0700` UDS (`telltale.sock`):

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

### Optional OTLP/HTTP JSON (`src/telemetry/otlp.blood`)

A pure-Blood OTLP/HTTP JSON exporter mirrors `otel.http` semantics (no external `otel` package exists in the local Blood `0.0.26` store). It exports GenAI client spans (`/v1/traces`, emitting `gen_ai.response.finish_reasons` as a JSON `arrayValue`) and metrics (`/v1/metrics`: `gen_ai.client.token.usage`, `gen_ai.client.operation.duration`, `gen_ai.server.time_to_first_token`). It reads `OTEL_EXPORTER_OTLP_*`, `OTEL_SERVICE_NAME`, and `OTEL_EXPORTER_OTLP_TIMEOUT`, strips `?`/`#` and trailing slashes before appending signal paths (`resolve_signal_url`), enforces exact loopback checks (`127.0.0.1`, `localhost`, `[::1]`) for plain HTTP, disables redirects, and degrades silently to a no-op. Note: `OtlpExporter` is currently a library module and is not yet wired into `src/main.blood`.

## Blood `0.0.26` Ownership, Determinism & Platform Notes

- **Deterministic clocks:** Time-dependent logic in `pool`, `routing`, `telemetry`, and `server` accepts explicit monotonic `now_ns: u64` timestamps or injectable clock services (`TelltaleClock`), enabling unit tests with zero wall-clock sleeps.
- **Linear lifecycle types:** `SecretCredential`, `CredCache`, `PoolRuntime`, `SessionLease`, and `AcpPool` are `linear` structs so credentials are wiped, pool tickets are released, and worker process groups are torn down deterministically.
- **Explicit state threading:** Stateful handlers (`TelltaleEmitter.emit_batch`, `OtlpExporter.export_spans_with_cred`, `GatewayDaemon.handle_http_bytes`, `McpServer.feed_message`) take ownership via `move` and return `(updated_state, outcome)` so updates cannot be silently lost through value copies.
- **Platform notes (`0.0.26`):** `std.sys.Unix.connect` is blocking with no connect timeout flag, and neither `http.Client.Live` nor `tls.Tls` (including optional Linux OpenSSL 3 `tls.openssl.Live`) exposes peer certificate DER/SPKI/SAN or pre-handshaked session injection. See [SECURITY.md](SECURITY.md) and [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) for mitigations.
