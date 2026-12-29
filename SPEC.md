# BloodPool — Technical Specification (v0.1)

**Package:** `bordersquirrel_bloodpool` (CLI: `bloodpool`)
**Licence:** MIT Open Source (public repository)
**Toolchain:** Blood `0.0.26` (generic agent & LLM gateway; zero caller lock-in)
**Priorities:** Security #1, speed and binary size close behind (`<5 MB` target), native optional Telltale telemetry from the first build.

## Modules

1. `src/model/types.blood` & `src/model/config.blood` — Generic request/response IR, provider profiles (`AcpStdio`, `Gemini`, `Anthropic`, `OpenAiCompat`, `MatildaAu`, `Ollama`), YAML config loader (`pkg/yaml`), `std.crypto.Secret` credential custody (redacted `Show`/`Json`), ZDR/residency policy types.
2. `src/security/dlp.blood` — Zero-trust Layer-1 DLP & egress firewall (strict host allowlist, trailing-dot/IPv6-mapped IMDS & private-IP SSRF guard, fail-closed non-loopback plain HTTP refusal with credentials, secret/PII redaction before egress, regional residency enforcer).
3. `src/pool/prefix_cache.blood` & `src/pool/session_pool.blood` — Canonical prompt prefix SHA-256 cache pinning + warm session pool (`pkg/pool`, LRU eviction, health probes, warm-hit counters, per-provider concurrency caps).
4. `src/routing/pacing.blood` & `src/routing/failover.blood` — Priority AIMD token-bucket & RPM/TPM pacing (`pkg/ratelimit` + `pkg/schedule`), per-provider circuit breaker, quota-exhaustion classifier (`429`/`529`/rolling-window), deterministic `primary -> fallback` failover router.
5. `src/providers/acp_pool.blood` — Persistent warm ACP v1 JSON-RPC 2.0 (`pkg/jsonrpc`) stdio worker pool with `own_group` process-group isolation + `SIGKILL(-pgid)` teardown, keep-alive reuse, and crash recycling.
6. `src/providers/http_adapters.blood` — Direct HTTP/SSE adapters (`pkg/http`, `max_redirects=0`, finite timeouts) for Anthropic, Gemini, OpenAI-compatible, Matilda Code (AU), and Ollama — normalising streaming token usage, `provider_response_id` dedup, and explicit `cached_tokens`.
7. `src/telemetry/telltale.blood` — First-class, native, optional Telltale emitter over `0700` UDS (`telltale.sock` / `TELLTALE_UDS` / `--telltale-uds` / `--no-telltale`) under `bloodpool_*` (`bloodpool_tokens_input_total`, `bloodpool_tokens_output_total`, `bloodpool_tokens_cached_total`, `bloodpool_ttft_ms`, `bloodpool_req_duration_ms`, `bloodpool_pool_warm_hits_total`, `bloodpool_failover_total`, `bloodpool_dlp_redactions_total`, `bloodpool_cost_usd_micros`); bounded non-blocking timeout, 100% silent no-op when absent or disabled.
8. `src/server/uds_gateway.blood` & `src/server/mcp_server.blood` — Hardened `0700` UDS daemon (`SO_PEERCRED` UID auth, bounded body sizes, OpenAI-compatible `/v1/chat/completions`, `/v1/acp`, `/v1/status`, `/v1/health`, per-client budget & loop circuit breakers) + consolidated stdio MCP server (`bloodpool_status`, `bloodpool_route`, `bloodpool_health`, `bloodpool_drain`).
9. `src/main.blood` — CLI (`bloodpool serve|status|health|doctor|mcp|chat`).
