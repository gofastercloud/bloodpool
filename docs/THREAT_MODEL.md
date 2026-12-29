# BloodPool Threat Model

This document captures the trust boundaries, assets, adversary model, STRIDE-mapped threats, mitigations, and residual risks for BloodPool (`bordersquirrel_bloodpool`, Blood `0.0.26`). It complements [SECURITY.md](../SECURITY.md) and [ARCHITECTURE.md](../ARCHITECTURE.md).

## Trust Boundaries

```mermaid
flowchart LR
    untrusted["Other-UID / local processes"] -. "blocked (0700 dir / 0600 sock / peer UID)" .-> gateway["BloodPool Gateway (uds_gateway.blood)"]
    caller["Authorised same-UID caller"] -- "HTTP/JSON over 0600 UDS" --> gateway
    mcp_client["Local MCP stdio client"] -- "JSON-RPC 2.0 (stdio)" --> mcp["BloodPool MCP (mcp_server.blood)"]
    gateway --> core["Core: DLP + Router + Pool + CredCache"]
    mcp --> core
    config["YAML config + env vars"] -- "strict pkg/yaml + from_mut" --> core
    core -- "own_group stdio (SIGKILL -pgid)" --> acp["ACP v1 worker process groups"]
    core -- "HTTPS + DLP + max_redirects=0" --> llm["Upstream LLM / Matilda AU providers"]
    core -. "optional 0700 UDS (best-effort)" .-> telltale["Telltale collector (telltale.sock)"]
    core -. "optional OTLP/HTTP JSON (exact loopback)" .-> otlp["OTLP collector"]
```

## Assets

1. **Provider credentials** loaded from environment variables (`cred_env` / `api_key_env`) into linear `SecretCredential` custody.
2. **Caller prompts, system prompts, and tool schemas**, which may contain sensitive code, credentials, or PII.
3. **Gateway availability and spend budgets** (per-client request/token/cost quotas and upstream provider quotas).
4. **Host and internal network boundary** (cloud metadata services, RFC 1918 subnets, loopback services, local filesystem).
5. **Regional residency and ZDR guarantees** (`DataResidency`, `require_zero_retention`, `allow_training: false`).
6. **Runtime integrity** (child process lifecycle, diagnostic logs, configuration integrity, response-ID accounting).

## Adversary Model

| Actor | Capabilities | In Scope? |
| --- | --- | --- |
| **Unprivileged co-tenant UID** | Can attempt filesystem traversal and UDS connections to the socket path. | Yes |
| **Runaway or prompt-injected local agent** | Authenticated same-UID caller sending repeated loops, oversized bodies, spoofing `x-client-id`, or embedding secrets/PII in prompts or tool definitions. | Yes |
| **Crafted upstream HTTP response** | Malicious or compromised provider returning 3xx redirects, oversized bodies, secret-bearing error snippets, duplicate `provider_response_id` values, or crafted `400`/`401`/`404` bodies mentioning quota wording. | Yes |
| **Network MITM / TLS downgrade** | Intercepts outbound HTTPS traffic, presents wrong SAN, expired/revoked cert, legacy TLS, or mismatched pin. | Yes |
| **Untrusted YAML config input** | Supplies alias bombs, deep nesting, duplicate keys, inline auth headers, wildcard allowlist entries, or SSRF endpoints. | Yes |
| **Misbehaving ACP child process** | Spawns grandchild processes, emits oversized frames, floods notifications, hangs, or crashes repeatedly. | Yes |
| **Malicious or compromised same-UID OS user** | Has full process memory, env, and socket ownership privileges. | Out of scope (OS boundary) |

## Threat Matrix

| ID | STRIDE | Threat | Controls & Code Anchors | Verification |
| --- | --- | --- | --- | --- |
| **TM-01** | Spoofing / EoP | Unauthorised local UID connects to gateway socket or exploits permissive parent dir. | `prepare_socket_dir` enforces `0700` parent dir; `listen_hardened` binds mode `0600` and refuses non-socket stale entries; `authorise_peer` checks `SO_PEERCRED`/`getpeereid` against non-empty `allowed_uids` fail-closed (`403`). | `src/server/gateway_tests.blood` |
| **TM-02** | Spoofing / DoS | Authorised caller spoofs `x-client-id` to drain another UID's budget or trigger memory exhaustion. | `scoped_client_key` prefixes `uid:<peer_uid>[:<sanitised_tag>]` (`[A-Za-z0-9._-]`, max 64 chars); `ClientGuard` caps `max_clients = 256` with oldest-seen eviction and enforces sliding-window request/token/cost budgets (`429`). | `src/server/gateway_tests.blood` |
| **TM-03** | DoS | Oversized HTTP heads/bodies or runaway repeated-request loops exhaust memory or spend. | `read_bounded_conn` and `http.next_request_with_limits` reject oversized payloads (`413`, `4 MiB` default body); `ClientGuard` loop breaker hashes `(path, body)` with SHA-256 and opens cooldown after `3` repeats in `30 s` (`429`). | `src/server/gateway_tests.blood` |
| **TM-04** | Information Disclosure | Credentials leak via YAML headers, `Show`/`Json` logs, `DlpError`, staging buffers, or upstream error text. | `is_credential_header_name` blocks `authorization`, `x-api-key`, `proxy-authorization`, `cookie`, `x-auth-token`; `SecretCredential.from_mut` wipes staging bytes; `std.text.zeroize` clears temp auth strings; custom `Show`/`Json` emit `<REDACTED>` via `std.Redacted<str>`; `DlpError.UnsupportedScheme` masks value; error snippets truncated to 256 B and redacted. | `src/model/config_tests.blood`, `src/security/dlp_tests.blood`, `src/providers/http_adapters_tests.blood` |
| **TM-05** | Information Disclosure / Tampering | SSRF via cloud metadata hostnames, private IPs, IPv6-mapped/NAT64 addresses, obfuscated numeric hosts, trailing dots, IDN/fullwidth chars, userinfo, or backslashes. | `bloodpool.security.validate_egress` rejects control/whitespace/backslash/non-ASCII chars, userinfo, percent-encoded hosts, and wildcards; normalises ASCII case and trailing dots; blocks metadata hosts, RFC 1918, `169.254.0.0/16`, `100.64.0.0/10`, `198.18.0.0/15`, multicast/reserved, obfuscated decimal/hex IPv4, and IPv6-mapped/compatible/NAT64/ULA/link-local/multicast/unspecified ranges. | `src/security/dlp_tests.blood` |
| **TM-06** | Information Disclosure | Plaintext HTTP carries credentials to a non-loopback host, or data routes outside required region/ZDR policy. | `validate_egress` fails closed (`InsecureTransportWithCredential`) on non-loopback `http://` with credentials or `require_https`; `enforce_residency` and `ZdrPolicy.permits` enforce `DataResidency`, `require_zero_retention`, `allow_training: false`, and `allow_fallback_cross_region` across primary and fallback routing. | `src/security/dlp_tests.blood`, `src/routing/routing_tests.blood` |
| **TM-07** | Information Disclosure | Prompts, system prompts, tool schemas, or ACP payloads accidentally exfiltrate secrets or PII upstream. | `redact_text_counted` / `redact_request` scan outbound text for credential prefixes, bearer auth schemes, PEM blocks, JWTs, emails, and phone numbers, replacing with `<REDACTED>` and incrementing `RedactionCounters`. | `src/security/dlp_tests.blood`, `src/server/gateway_tests.blood`, `src/server/mcp_tests.blood` |
| **TM-08** | Tampering / Information Disclosure | Upstream 3xx redirect forwards auth headers or downgrades HTTPS to HTTP or redirects to an internal host. | `adapter_redirect_config` and `otlp_redirect_config` set `max_redirects = 0`, `strip_sensitive_cross_origin = true`, and `allow_https_downgrade = false`; any 3xx fails closed as `RedirectForbidden`. | `src/providers/http_adapters_tests.blood`, `src/telemetry/otlp_tests.blood` |
| **TM-09** | Spoofing / Tampering | TLS MITM, weak TLS version, expired/revoked cert, wrong SAN, or probe/send split attack sends credentials before pin check. | `execute_pinned_chat` opens a single session, verifies TLS version (`Tls13` default), validity, RFC 6125 SAN, revocation, and constant-time SHA-256 pin strictly *before* materialising credentials or sending HTTP bytes, and re-verifies `SessionBinding` at send time. On Blood `0.0.26`, `PinnedTlsTransport.FailClosed` refuses unpinned downgrade. | `src/providers/tls_openssl_tests.blood` |
| **TM-10** | DoS / Repudiation | Crafted `400`/`401`/`404`/`422` bodies mentioning quota wording trip quota cooldowns, or duplicate response IDs inflate usage/cost. | `classify_failure` gates quota-exhaustion message heuristics strictly on `429`/`529`/`403` (or explicit pressure categories); `FailoverRouter` keeps client/auth errors out of breaker/AIMD accounting; `ResponseIdDedup` (`4_096` entries) persisted in `PoolRuntime.dedup` detects duplicate `provider_response_id` values. | `src/routing/routing_tests.blood`, `src/providers/http_adapters_tests.blood`, `src/main_tests.blood` |
| **TM-11** | DoS / EoP | Misbehaving ACP worker escapes cleanup, leaves orphan grandchildren, floods notifications, or injects env/command control chars. | `acp_spawn_options` enforces `own_group: true`, `detached: false`, `reset_sigpipe: true`; `std.sys.IoChild.abort` sends `SIGKILL(-pgid)`; `AcpConfig.validate` rejects NUL/CR/LF and malformed `env` entries; `max_frame_bytes` (`4 MiB`), `max_skipped_notifications` (`64`), and `max_crash_recycles` (`2`) bound resource usage. | `src/providers/acp_pool_tests.blood` |
| **TM-12** | DoS / Tampering | Malicious YAML config triggers billion-laughs alias expansion, deep stack recursion, or key smuggling. | `load_yaml` configures `pkg/yaml` with `max_depth: 32`, `max_nodes: 16_384`, `max_alias_expansions: 64`, `max_decoded_bytes: 1 MiB`, `max_input_bytes: 1 MiB`, `allow_duplicate_keys: false`, and `validate_aliases: true`. | `src/model/config_tests.blood` |
| **TM-13** | DoS / Information Disclosure | Telemetry hangs the request path, connects to an insecure socket dir, follows redirects, or leaks collector auth headers. | Telltale enforces `0700` dir, `<= 104` B path without `..`, non-blocking post-connect I/O bounded by deadline and poll count, and silent no-op fallback. OTLP enforces exact loopback (`127.0.0.1`, `localhost`, `[::1]`), strips `?`/`#` before path append, disables redirects, redacts `extra_headers` in `Show`, and degrades silently. | `src/telemetry/telltale_tests.blood`, `src/telemetry/otlp_tests.blood` |
| **TM-14** | Tampering / DoS | MCP client smuggles unknown fields, sends JSON-RPC batches, or injects control characters in route/drain arguments. | `build_mcp_catalog` sets `additionalProperties: false`; structs derive `@std.Json(deny_unknown_fields)`; `validate_jsonrpc_frame` rejects batches; `handle_route`/`handle_drain` bound prompt (`262_144` B), provider (`64` B), and reason (`256` B) lengths and reject NUL/CR/LF. | `src/server/mcp_tests.blood` |

## Residual Risks & Platform Limitations

1. **Blocking `std.sys.Unix.connect` (Blood `0.0.26`):** `std.sys.Unix.connect` lacks a non-blocking connect flag or connect timeout parameter. Pre-flight path, existence, socket-kind, and `0700` directory checks mitigate misconfiguration, and post-connect I/O is non-blocking and bounded, but a stalled listening socket that accepts late in the kernel backlog can still block during connect.
2. **Unexposed Peer Certificate Evidence in `http.Client.Live` / `tls.Tls` (Blood `0.0.26`):** Neither backend exposes peer DER/SPKI/SAN or pre-handshaked session injection. Strict pinning in `tls_openssl.blood` therefore uses `PinnedTlsTransport.FailClosed` (fails closed rather than silently downgrading); standard `http_adapters.blood` calls rely on OS/system TLS root verification without certificate pinning.
3. **DNS Rebinding / TOCTOU:** `validate_egress` validates the textual URL/literal host statically before `http.Client` resolves DNS. Defending against DNS rebinding to private IPs requires host/network egress firewalling or resolver-level pinning outside this layer.
4. **Lexical Layer-1 DLP Scope:** `redact_text_counted` detects structured patterns (known credential prefixes, bearer schemes, PEM blocks, JWTs, emails, phone numbers) deterministically with zero ML dependency. Free-form confidential prose, encoded/split secrets, and non-matching custom key formats require higher-layer controls if needed.
5. **Credential Staging in Process Memory:** Passing credentials from `std.sys.Env` to HTTP client builders briefly materialises a UTF-8 copy in memory before `std.text.zeroize` runs. Process memory disclosure to same-UID debuggers/root is outside the gateway's boundary.
6. **Current Wiring Gaps:** `OtlpExporter` (`src/telemetry/otlp.blood`) and `execute_pinned_chat` (`src/providers/tls_openssl.blood`) are tested library modules not yet wired into `src/main.blood`. `dispatch_acp_provider` in `src/main.blood` currently creates and shuts down an `AcpPool` per request rather than holding a daemon-lifetime pool.
7. **Single-Turn Loop Detection:** `ClientGuard`'s loop breaker tracks exact consecutive `(path, body)` SHA-256 fingerprint matches (`last_fp`). Alternating-payload loops (A-B-A-B) are bounded by the sliding-window request/token/cost budget rather than the loop breaker itself.
