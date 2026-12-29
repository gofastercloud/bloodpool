# Security Decision Records — Index

This index consolidates the security decisions evidenced in the BloodPool repository (`bordersquirrel_bloodpool`, Blood `0.0.26`). Individual `SDR-NNNN-*.md` documents have not been split into separate files yet; each entry records its decision, invariant, residual risk, and verification anchor.

| ID | Title | Status | Primary Anchor |
| --- | --- | --- | --- |
| [SDR-0001](#sdr-0001) | Fail-closed `0700` dir, `0600` socket, and peer UID allowlist | Enforced | `src/server/uds_gateway.blood` |
| [SDR-0002](#sdr-0002) | UID-scoped client quotas and repeated-request loop breaker | Enforced | `src/server/uds_gateway.blood` |
| [SDR-0003](#sdr-0003) | Forbidden credential headers, bearer custody, and `<REDACTED>` output | Enforced | `src/model/config.blood`, `src/providers/http_adapters.blood` |
| [SDR-0004](#sdr-0004) | Zero-trust egress firewall, SSRF normalisation, and plain-HTTP refusal | Enforced | `src/security/dlp.blood` |
| [SDR-0005](#sdr-0005) | Pre-egress secret/PII redaction and redacted error snippets | Enforced | `src/security/dlp.blood`, `src/providers/http_adapters.blood` |
| [SDR-0006](#sdr-0006) | Zero automatic HTTP redirects and finite transport timeouts | Enforced | `src/providers/http_adapters.blood`, `src/telemetry/otlp.blood` |
| [SDR-0007](#sdr-0007) | Verify-before-send single-session TLS pinning (`FailClosed`) | Enforced (library seam) | `src/providers/tls_openssl.blood` |
| [SDR-0008](#sdr-0008) | Strict pressure-status gating for quota-exhaustion classification | Enforced | `src/routing/failover.blood` |
| [SDR-0009](#sdr-0009) | Non-cross-region fallback and ZDR / no-training defaults | Enforced | `src/routing/failover.blood`, `src/security/dlp.blood` |
| [SDR-0010](#sdr-0010) | ACP process-group isolation and spawn-input injection checks | Enforced | `src/providers/acp_pool.blood` |
| [SDR-0011](#sdr-0011) | Strict YAML 1.2.2 resource limits and duplicate-key rejection | Enforced | `src/model/config.blood` |
| [SDR-0012](#sdr-0012) | Bounded telemetry safety (Telltale `0700` UDS + OTLP exact loopback) | Enforced | `src/telemetry/telltale.blood`, `src/telemetry/otlp.blood` |
| [SDR-0013](#sdr-0013) | MCP strict schemas, batch rejection, and control-byte validation | Enforced | `src/server/mcp_server.blood` |

---

### SDR-0001: Fail-Closed `0700` Dir, `0600` Socket, and Peer UID Allowlist
- **Decision:** Require valid absolute socket paths (`<= 104` B, no `..`/NUL/CR/LF), `0700` parent directories, mode `0600` socket creation, and non-empty `allowed_uids` verified via kernel `SO_PEERCRED` / `getpeereid`. Refuse stale non-socket entries.
- **Invariant:** Empty allowlists fail closed in both config validation and `authorise_peer`; unauthorised callers receive HTTP `403`.
- **Residual risk:** Same-UID OS compromise is outside the UDS peer-auth boundary. Verified by `src/server/gateway_tests.blood`.

### SDR-0002: UID-Scoped Client Quotas and Repeated-Request Loop Breaker
- **Decision:** Scope client quota keys strictly to `uid:<peer_uid>[:<sanitised_tag>]` (`[A-Za-z0-9._-]`, max 64 chars) and bound tracked buckets (`max_clients = 256`). Enforce sliding-window request/token/cost limits and SHA-256 `(path, body)` loop circuit breaking (`3` repeats / `30 s`, `30 s` cooldown).
- **Invariant:** One caller UID cannot spoof or drain another UID's bucket; oversized frames fail with `413` and quota/loop breaches fail with `429`.
- **Residual risk:** Alternating-payload loops rely on sliding-window budgets rather than `last_fp`. Verified by `src/server/gateway_tests.blood`.

### SDR-0003: Forbidden Credential Headers, Bearer Custody, and `<REDACTED>` Output
- **Decision:** Load credentials solely from `cred_env` (or `api_key_env` alias). Reject `authorization`, `x-api-key`, `proxy-authorization`, `cookie`, and `x-auth-token` case-insensitively in extra header maps. Wrap bytes in linear `SecretCredential` (`from_mut` wipes staging bytes), call `std.text.zeroize` on temporary bearer/header strings after request build, and emit `<REDACTED>` via `std.Redacted<str>` across custom `Show`/`Json` implementations and `DlpError.UnsupportedScheme`.
- **Invariant:** Zero secret values appear in `Show`, `Json`, config errors, or `DlpError` output.
- **Residual risk:** Brief UTF-8 staging exists during `http.ClientRequest` construction prior to `std.text.zeroize`. Verified by `src/model/config_tests.blood` and `src/security/dlp_tests.blood`.

### SDR-0004: Zero-Trust Egress Firewall, SSRF Normalisation, and Plain-HTTP Refusal
- **Decision:** Validate every outbound HTTP target against a non-wildcard host allowlist after rejecting unsafe/non-ASCII chars, backslashes, userinfo, and percent-encoded hosts, and after ASCII lowercasing and trailing-dot stripping. Block cloud metadata hosts, RFC 1918, `169.254.0.0/16`, `100.64.0.0/10`, `198.18.0.0/15`, multicast/reserved, obfuscated numeric/hex IPv4, and IPv6-mapped/compatible/NAT64/ULA/link-local/multicast/unspecified ranges. Refuse plain `http://` to non-loopback hosts when carrying credentials or when `require_https` is set.
- **Invariant:** Unknown or obfuscated hosts fail closed with `DlpError`.
- **Residual risk:** Static URL checks do not prevent DNS rebinding without resolver/network egress controls. Verified by `src/security/dlp_tests.blood`.

### SDR-0005: Pre-Egress Secret/PII Redaction and Redacted Error Snippets
- **Decision:** Run `redact_request` / `redact_text` before outbound dispatch (gateway chat, ACP, MCP route, CLI chat) for credential prefixes, bearer auth schemes, PEM blocks, JWTs, emails, and phone numbers. Truncate upstream non-2xx error bodies to 256 bytes and redact before surfacing.
- **Invariant:** Every redaction replaces matches with `<REDACTED>` and increments deterministic `RedactionCounters`.
- **Residual risk:** Lexical matching does not detect arbitrary free-form secrets or encoded payloads. Verified by `src/security/dlp_tests.blood` and `src/providers/http_adapters_tests.blood`.

### SDR-0006: Zero Automatic HTTP Redirects and Finite Transport Timeouts
- **Decision:** Set `max_redirects = 0`, `strip_sensitive_cross_origin = true`, and `allow_https_downgrade = false` on provider and OTLP HTTP clients. Enforce finite positive connect/first-token/idle/total timeouts, bounded response sizes (`4 MiB` default), and `http.ClientError.status` (`Option<u16>`).
- **Invariant:** Any 3xx response fails closed as `RedirectForbidden`. Verified by `src/providers/http_adapters_tests.blood` and `src/telemetry/otlp_tests.blood`.

### SDR-0007: Verify-Before-Send Single-Session TLS Pinning (`FailClosed`)
- **Decision:** Open one TLS session, verify TLS version (`Tls13` default), validity window, RFC 6125 SAN match, revocation status (fail-closed on `Unknown`), and constant-time SHA-256 pin (`std.crypto.ct_eq_fixed`) strictly *before* materialising credentials or sending HTTP bytes, and re-verify `SessionBinding` at send time.
- **Invariant:** Mismatched pins transmit zero request bytes; Blood `0.0.26` `PinnedTlsTransport.FailClosed` refuses unpinned downgrade.
- **Residual risk:** `execute_pinned_chat` awaits runtime peer-DER/session-binding support in Blood's `http.Client`/`tls.Tls` before replacing standard TLS transport in `src/main.blood`. Verified by `src/providers/tls_openssl_tests.blood`.

### SDR-0008: Strict Pressure-Status Gating for Quota-Exhaustion Classification
- **Decision:** Restrict quota/billing wording heuristics strictly to HTTP `429`, `529`, and `403` (or explicit `RateLimit`/`Overloaded`/`QuotaExhausted` categories).
- **Invariant:** `400`, `401`, `404`, and `422` errors never trip quota cooldowns, rolling windows, AIMD backoff, or circuit breakers. Verified by `src/routing/routing_tests.blood`.

### SDR-0009: Non-Cross-Region Fallback and ZDR / No-Training Defaults
- **Decision:** Default `allow_training: false` and `allow_fallback_cross_region: false`. Re-check `ZdrPolicy.permits` and cross-region constraints on every fallback candidate in `FailoverRouter.route`.
- **Invariant:** Constrained requests (e.g. `au` residency) cannot silently fail over to a different external region. Verified by `src/routing/routing_tests.blood`.

### SDR-0010: ACP Process-Group Isolation and Spawn-Input Injection Checks
- **Decision:** Spawn ACP children with `own_group: true`, `detached: false`, and `reset_sigpipe: true`; terminate via `SIGKILL(-pgid)`. Reject NUL/CR/LF in `command`, `cwd`, `args`, and `env`, and bound frames (`4 MiB`), skipped notifications (`64`), and crash recycles (`2`).
- **Invariant:** Crashes, timeouts, expiry, and shutdown reap the full worker process group. Verified by `src/providers/acp_pool_tests.blood`.

### SDR-0011: Strict YAML 1.2.2 Resource Limits and Duplicate-Key Rejection
- **Decision:** Parse config via `pkg/yaml` with `max_depth: 32`, `max_nodes: 16_384`, `max_alias_expansions: 64`, `max_decoded_bytes: 1 MiB`, `max_input_bytes: 1 MiB`, `allow_duplicate_keys: false`, and `validate_aliases: true`.
- **Invariant:** Malformed or adversarial YAML fails closed before runtime initialisation. Verified by `src/model/config_tests.blood`.

### SDR-0012: Bounded Telemetry Safety (Telltale `0700` UDS + OTLP Exact Loopback)
- **Decision:** Gate Telltale on valid absolute paths (`<= 104` B, no `..`), `0700` dir, and bounded non-blocking post-connect I/O. Gate OTLP on exact loopback (`127.0.0.1`, `localhost`, `[::1]`) for plain HTTP, strip `?`/`#` before appending signal paths, disable redirects, and redact `extra_headers` in `Show`. Both degrade silently to no-ops.
- **Residual risk:** Blood `0.0.26` `std.sys.Unix.connect` is blocking with no connect timeout flag. Verified by `src/telemetry/telltale_tests.blood` and `src/telemetry/otlp_tests.blood`.

### SDR-0013: MCP Strict Schemas, Batch Rejection, and Control-Byte Validation
- **Decision:** Enforce `additionalProperties: false` and `@std.Json(deny_unknown_fields)` on MCP tools, reject JSON-RPC batches, bound prompt/provider/reason lengths, reject NUL/CR/LF, and redact prompts before `McpBackend.route`.
- **Invariant:** Malformed tool arguments fail cleanly without reaching providers. Verified by `src/server/mcp_tests.blood`.
