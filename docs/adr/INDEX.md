# Architecture Decision Records — Index

This index consolidates the architecture decisions evidenced in the BloodPool repository (`bordersquirrel_bloodpool`, Blood `0.0.26`). Individual `ADR-NNNN-*.md` documents have not been split into separate files yet; each entry below links directly to its enforcing module and test suite.

| ID | Title | Status | Primary Anchor |
| --- | --- | --- | --- |
| [ADR-0001](#adr-0001) | Strict top-down layering enforced by `bandage.toml` | Accepted | `bandage.toml` |
| [ADR-0002](#adr-0002) | First-party Blood `0.0.26` packages over hand-rolled parsers | Accepted | `package.blood` |
| [ADR-0003](#adr-0003) | Hardened `0700`/`0600` Unix domain socket gateway with peer UID auth | Accepted | `src/server/uds_gateway.blood` |
| [ADR-0004](#adr-0004) | Linear `SecretCredential` custody and `CredCache` preloading | Accepted | `src/model/config.blood`, `src/main.blood` |
| [ADR-0005](#adr-0005) | Pure Layer-1 DLP and zero-trust egress firewall | Accepted | `src/security/dlp.blood` |
| [ADR-0006](#adr-0006) | Deterministic `primary -> fallback` failover with priority AIMD pacing | Accepted | `src/routing/pacing.blood`, `src/routing/failover.blood` |
| [ADR-0007](#adr-0007) | Canonical prompt prefix SHA-256 pinning and separate drain state | Accepted | `src/pool/prefix_cache.blood`, `src/pool/session_pool.blood` |
| [ADR-0008](#adr-0008) | Persistent warm ACP v1 stdio worker pool with `own_group` isolation | Accepted | `src/providers/acp_pool.blood` |
| [ADR-0009](#adr-0009) | Explicit move-and-return state threading for stateful handlers | Accepted | `uds_gateway.blood`, `mcp_server.blood`, `telltale.blood`, `otlp.blood` |
| [ADR-0010](#adr-0010) | Dual optional telemetry (Telltale UDS + pure-Blood OTLP/HTTP JSON) | Accepted | `src/telemetry/telltale.blood`, `src/telemetry/otlp.blood` |
| [ADR-0011](#adr-0011) | Single-session verify-before-send pinned TLS backend seam | Accepted (FailClosed on `0.0.26`) | `src/providers/tls_openssl.blood` |
| [ADR-0012](#adr-0012) | Consolidated stdio MCP server exposing four bounded tools | Accepted | `src/server/mcp_server.blood` |

---

### ADR-0001: Strict Top-Down Layering Enforced by `bandage.toml`
- **Context:** A multi-provider gateway risks cyclic coupling between routing, security, transport, and CLI layers.
- **Decision:** Enforce an 8-layer top-down order (`main` -> `server` -> `telemetry` -> `providers` -> `routing` -> `pool` -> `security` -> `model`) in `bandage.toml`, with `new-access`, `unused-variant`, and `duplicate-function` set to `error`.
- **Consequences:** Lower layers remain pure and unit-testable with mocked capabilities; cross-layer regressions fail CI immediately.

### ADR-0002: First-Party Blood `0.0.26` Packages Over Hand-Rolled Parsers
- **Context:** Hand-rolling HTTP, JSON-RPC, MCP, YAML, cache, pool, or rate-limiter logic introduces security bugs and maintenance burden.
- **Decision:** Pin Blood `0.0.26` (`CACHE_FORMAT` 43) and depend on verified 1P packages (`http`, `mcp`, `mcp.stdio`, `jsonrpc`, `yaml`, `cache`, `pool`, `ratelimit`, `schedule`, `log`, `bsqlite`, `verify`). Adopt `ClientError.status` returning `Option<u16>`, `Vec<u8>` over removed `bytes.Writer`, and `{ CONST: CONST }` pattern syntax.
- **Consequences:** Uniform bounds checking and smaller surface area; OTLP/HTTP JSON is mirrored in pure Blood because no external `otel` package exists in the local `0.0.26` store.

### ADR-0003: Hardened `0700`/`0600` Unix Domain Socket Gateway with Peer UID Auth
- **Context:** Local agents need a fast, zero-lock-in transport without exposing unauthenticated TCP ports.
- **Decision:** Serve OpenAI-compatible HTTP/JSON (`/v1/chat/completions`, `/v1/acp`, `/v1/status`, `/v1/health`) over a `0600` UDS inside a `0700` directory, enforcing kernel peer UID verification (`SO_PEERCRED` / `getpeereid`) against a non-empty allowlist.
- **Consequences:** Eliminates network exposure and cross-UID access by default. Verified by `src/server/gateway_tests.blood`.

### ADR-0004: Linear `SecretCredential` Custody and `CredCache` Preloading
- **Context:** Credentials must never leak through formatting, serialisation, or lingering staging buffers, and Blood `0.0.26` forbids capturing non-shareable `std.sys.Env` inside `http.Client.Live` worker layers (`[access] worker_violation`).
- **Decision:** Wrap credentials in linear `SecretCredential` backed by `std.crypto.Secret<Vec<u8>>` (`from_mut` wipes staging bytes in place), preload them into a linear `CredCache` before entering runtime layers, and implement custom `Show`/`Json` emitting `<REDACTED>`.
- **Consequences:** Deterministic wiping on teardown and clean `blood build --release` compilation without worker-shareability errors. Verified by `src/model/config_tests.blood` and `src/main_tests.blood`.

### ADR-0005: Pure Layer-1 DLP and Zero-Trust Egress Firewall
- **Context:** Multi-provider routing expands egress surface and risks secret/PII leakage, SSRF, or residency drift.
- **Decision:** Isolate all URL validation, SSRF blocking, residency/ZDR checks, and deterministic secret/PII redaction in a pure `bloodpool.security` module with zero network I/O.
- **Consequences:** Egress and redaction rules are exhaustively unit-testable with zero mocks or sleeps. Verified by `src/security/dlp_tests.blood`.

### ADR-0006: Deterministic `primary -> fallback` Failover with Priority AIMD Pacing
- **Context:** Upstream rate limits, outages, and quota exhaustion require predictable degradation without starving interactive traffic or poisoning availability via client errors.
- **Decision:** Pair a `pkg/ratelimit` + `pkg/schedule` priority AIMD `Pacer` (`normal_cap_bps = 8_500`, `batch_cap_bps = 6_000`) with a `FailoverRouter` that enforces circuit breakers, rolling-window quota trips, and pressure-status gating (`429`/`529`/`403` only).
- **Consequences:** Deterministic route decisions with structured `SkipReason` diagnostics and repeatable unit tests using explicit `now_ns: u64`. Verified by `src/routing/routing_tests.blood`.

### ADR-0007: Canonical Prompt Prefix SHA-256 Pinning and Separate Drain State
- **Context:** Reusing warm sessions improves prefix cache hit rates, while operational draining must not erase underlying probe-driven health.
- **Decision:** Hash canonical length-prefixed prompts with domain tag `bloodpool-prefix-v1\0` into a `pkg/cache` LRU (`PrefixCache`), wrap `pkg/pool` keyed leases in linear `SessionLease`, and store `base_health` separately from `draining`.
- **Consequences:** Un-draining accurately restores pre-drain health (`Healthy`/`Degraded`/`Unhealthy`), and leases cannot be leaked. Verified by `src/pool/pool_tests.blood`.

### ADR-0008: Persistent Warm ACP v1 Stdio Worker Pool with `own_group` Isolation
- **Context:** Stdio agent workers can hang, crash, or fork grandchildren that outlive the parent gateway.
- **Decision:** Model `AcpPool` as a linear struct over `AcpTransport` spawning children with `own_group: true`, `detached: false`, and `reset_sigpipe: true`, terminating entire groups via `SIGKILL(-pgid)`.
- **Consequences:** Deterministic group cleanup and bounded crash recycling. Note: `src/main.blood`'s `dispatch_acp_provider` currently uses a per-request pool; persistent daemon-wide reuse is a follow-up wiring task. Verified by `src/providers/acp_pool_tests.blood`.

### ADR-0009: Explicit Move-and-Return State Threading for Stateful Handlers
- **Context:** Blood value semantics can silently discard mutations to counters or session state when structs are passed by value.
- **Decision:** Stateful APIs (`TelltaleEmitter.emit_batch`, `OtlpExporter.export_spans_with_cred`, `GatewayDaemon.handle_http_bytes`, `McpServer.feed_message`, `McpServer.serve_stdio`) accept `move` ownership and return `(updated_state, outcome)`.
- **Consequences:** Eliminates lost-update bugs across telemetry, gateway, and MCP boundaries.

### ADR-0010: Dual Optional Telemetry (Telltale UDS + Pure-Blood OTLP/HTTP JSON)
- **Context:** Operators want low-overhead local metrics and optional OpenTelemetry GenAI interoperability without mandatory daemon dependencies.
- **Decision:** Emit nine `bloodpool_*` metrics over optional `0700` UDS `telltale.sock` (`telltale.blood`) and provide a pure-Blood OTLP/HTTP JSON GenAI exporter (`otlp.blood`) with strict loopback checks, `?`/`#` URL stripping, and silent no-op degradation.
- **Consequences:** Zero impact on the hot request path when collectors are absent or disabled. Verified by `src/telemetry/telltale_tests.blood` and `src/telemetry/otlp_tests.blood`.

### ADR-0011: Single-Session Verify-Before-Send Pinned TLS Backend Seam
- **Context:** Sovereign endpoints (such as Matilda AU) require certificate pinning verified on the exact TLS session carrying HTTP credentials.
- **Decision:** Define `PinnedTlsTransport` (`open_session`, `send_on_session`, `close_session`) with `SessionBinding` verified strictly before materialising credentials or sending HTTP bytes. Supply `PinnedTlsTransport.FailClosed` because Blood `0.0.26` `http.Client`/`tls.Tls` do not expose peer certificate DER/SPKI/SAN or session injection.
- **Consequences:** Prevents probe/send split attacks and silent downgrade to unpinned connections. Verified by `src/providers/tls_openssl_tests.blood`.

### ADR-0012: Consolidated Stdio MCP Server Exposing Four Bounded Tools
- **Context:** Coding agents benefit from a compact, standard MCP control surface instead of many ad-hoc commands.
- **Decision:** Expose exactly four tools (`bloodpool_status`, `bloodpool_health`, `bloodpool_route`, `bloodpool_drain`) via `pkg/mcp` and `pkg/mcp.stdio` with strict schemas and explicit `McpBackend` service isolation.
- **Consequences:** Minimal tool-context overhead and clean separation from gateway transport. Verified by `src/server/mcp_tests.blood`.
