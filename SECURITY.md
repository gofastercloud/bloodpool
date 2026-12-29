# Security Policy & Architecture

Security is the primary design requirement for BloodPool. Every boundary fails closed, every secret is isolated from formatting and serialisation, and all outbound requests pass deterministic policy checks before leaving the process. For the structured threat matrix and residual risks, see [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md); for decision records, see [docs/adr/INDEX.md](docs/adr/INDEX.md) and [docs/sdr/INDEX.md](docs/sdr/INDEX.md).

## Security Controls

### 1. Secret, Credential & Bearer Hygiene

- Credentials are loaded solely from environment variables named in `cred_env` (or the `api_key_env` alias in YAML); inline credentials in YAML headers are rejected.
- `is_credential_header_name` blocks `authorization`, `x-api-key`, `proxy-authorization`, `cookie`, and `x-auth-token` case-insensitively across `ProviderProfile.headers`, `HttpAdapterConfig.extra_headers`, and `OtlpConfig.extra_headers`, and rejects CR/LF characters and empty names.
- Raw credential bytes live inside `SecretCredential`, a linear wrapper around `std.crypto.Secret<Vec<u8>>`. `SecretCredential.from_mut` wipes the staging buffer in place (`Wipe + std.Storable`), `zeroize` clears contents in place, and `wipe` consumes and wipes the handle.
- Provider credentials are preloaded into a linear `CredCache` in `src/main.blood` before entering `http.Client.Live` runtime layers (keeping non-shareable `std.sys.Env` out of worker layers) and wiped deterministically on shutdown.
- `http_adapters.blood` attaches credentials per provider kind (`x-api-key` for Anthropic, `x-goog-api-key` for Gemini, `Authorization: Bearer` via `with_bearer` for OpenAI-compatible, Matilda AU, and Ollama). Both `http_adapters.blood` and `otlp.blood` call `std.text.zeroize` on temporary header strings immediately after building the outbound request.
- Custom `std.Show` and `std.Json` implementations on `ProviderProfile`, `GatewayConfig`, `HttpAdapterConfig`, `OtlpConfig`, and `SecretCredential` unconditionally redact sensitive values using native `std.Redacted<str>` and `REDACTED_VALUE` (`"<REDACTED>"`).
- `DlpError.UnsupportedScheme` redacts its value through `std.Redacted<str>` so credential-in-scheme strings cannot leak via diagnostics. Config parse errors for malformed booleans, integers, provider kinds, and residency fields similarly emit `<REDACTED>`.
- Upstream non-2xx HTTP error response snippets are truncated to 256 bytes and passed through `bloodpool.security.redact_text` before surfacing.

### 2. Layer-1 DLP & Egress Firewall

Before any outbound HTTP request leaves the process, `bloodpool.security.validate_egress` enforces:

- **Strict Host Allowlist:** Outbound hosts must match an explicit entry in `allowed_hosts` after ASCII lowercasing and trailing-dot stripping. Wildcard entries (`*`) and entries containing unsafe characters are ignored.
- **URL Hardening:** Rejects empty URLs, control characters, whitespace, backslashes, all non-ASCII bytes (blocking fullwidth and IDN obfuscation), userinfo (`user@host`), percent-encoding in hosts, double dots (`..`), and schemes other than `http`/`https`.
- **SSRF Protection:** Blocks cloud metadata hostnames (`metadata.google.internal` and subdomains, `metadata.goog`, `metadata`, `metadata.azure.internal`, `instance-data`, `instance-data.ec2.internal`), RFC 1918 private ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local/IMDS (`169.254.0.0/16`), carrier-grade NAT (`100.64.0.0/10`), benchmarking (`198.18.0.0/15`), multicast/reserved (`224.0.0.0+`), unspecified (`0.0.0.0/8`, `::`), obfuscated decimal/octal/hex IPv4 forms, unique-local IPv6 (`fc00::/7`), link-local IPv6 (`fe80::/10`), multicast IPv6 (`ff00::/8`), and IPv6-mapped / IPv4-compatible / NAT64 (`64:ff9b::/96`) embedded IPv4 bypasses. Loopback (`127.0.0.0/8`, `::1`, `localhost`) is permitted only when `allow_loopback` is `true` and `residency` allows it.
- **Transport Confidentiality:** Fails closed (`InsecureTransportWithCredential`) when plain `http://` targets a non-loopback host while carrying credentials or when `require_https` is enabled.
- **Residency & Zero Data Retention (ZDR):** Enforces `DataResidency` (`any`, `au`, `eu`, `us`, `local_only`), `require_zero_retention`, and `allow_training: false` (default) on primary selection and fallback routing (`allow_fallback_cross_region`). `local_only` strictly requires canonical loopback egress.
- **Pre-Egress Redaction:** `redact_text_counted` and `redact_request` scan outbound messages, system prompts, tool descriptions, tool parameter schemas, and `/v1/acp` payloads for credential prefixes (`sk-`, `AIza`, `ghp_`, `gho_`, `ghs_`, `ghu_`, `github_pat_`, `xoxb-`, `xoxp-`, `glpat-`, `AKIA`, `ASIA`), case-insensitive bearer auth schemes, PEM blocks, JWTs (`eyJ...`), email addresses, and phone numbers. Matches are replaced with `<REDACTED>` and tallied in deterministic `RedactionCounters`.

### 3. Hardened HTTP Transport & Pinned TLS

- Automatic HTTP redirects are disabled (`max_redirects = 0`, `strip_sensitive_cross_origin = true`, `allow_https_downgrade = false`). Any 3xx response fails closed as `RedirectForbidden`.
- Connect (`5 s`), first-token (`30 s`), idle (`30 s`), and total request (`120 s`) timeouts are mandatory, finite, and positive.
- Inbound HTTP response bodies are strictly bounded (`max_response_bytes = 4 MiB` by default), including streamed SSE/NDJSON bodies.
- `ResponseIdDedup` (`4_096` entries by default) tracks `provider_response_id` values across requests in `PoolRuntime.dedup` to prevent duplicate accounting or replay artefacts.
- `map_http_client_error` uses Blood `0.0.26` `http.ClientError.status` (`Option<u16>`, `None` for status-less `0` responses) so transport failures never masquerade as HTTP status codes.
- **Optional Pinned TLS (`src/providers/tls_openssl.blood`):** `execute_pinned_chat` opens a single TLS session (`PinnedTlsTransport.open_session`), verifies minimum TLS version (`Tls13` by default for LLM/Matilda AU), non-empty leaf/SPKI DER, validity window, RFC 6125 SAN match (no wildcard-only or multi-label wildcards), revocation policy (fail-closed on `Unknown` by default), and constant-time SHA-256 certificate pin (`std.crypto.ct_eq_fixed`) strictly *before* materialising credentials or transmitting any HTTP bytes. `verify_session_binding` re-checks the `SessionBinding` at send time to block probe/send split attacks. Matilda AU endpoints always require HTTPS and a non-empty pin.
- **Known platform limitation (`0.0.26`):** Neither `http.Client.Live` nor `tls.Tls` (including optional Linux OpenSSL 3 `tls.openssl.Live`) exposes peer certificate DER/SPKI/SAN or accepts a pre-handshaked session for HTTP sends. `PinnedTlsTransport.FailClosed` therefore fails closed rather than silently downgrading to an unpinned connection.

### 4. Process Isolation for ACP Workers

- `acp_stdio` workers spawn with `own_group: true`, `detached: false`, and `reset_sigpipe: true` (`acp_spawn_options`).
- Crashes, timeouts, expiry, and shutdown terminate the entire worker process group via `std.sys.IoChild.abort` (`SIGKILL(-pgid)` on POSIX), and `LiveAcpTransport` reaps lingering groups on layer teardown.
- `AcpConfig.validate` rejects NUL and CR/LF characters in `command`, `cwd`, `args`, and `env` entries, and requires `=` with non-empty variable names in `env`.
- Frame sizes (`max_frame_bytes = 4 MiB`), skipped JSON-RPC notification counts (`max_skipped_notifications = 64`), and crash recycle attempts (`max_crash_recycles = 2`) are strictly bounded.

### 5. Hardened `0700` UDS Gateway

- Socket paths must be absolute, `<= 104` bytes (`MAX_UNIX_PATH_BYTES`), free of NUL/CR/LF characters, and free of `..` path traversal.
- `prepare_socket_dir` creates missing parent directories with mode `0700` and rejects existing directories whose permission bits are not strictly `0700` (when `require_0700_dir` is `true`, the default). Stale regular files/symlinks are refused; only socket entries (`.Other`) are unlinked prior to binding.
- The gateway Unix domain socket binds directly with mode `0600` (`REQUIRED_SOCKET_MODE`).
- Every connection verifies kernel peer credentials (`SO_PEERCRED` on Linux, `getpeereid` on macOS) against `allowed_uids`. Empty allowlists fail closed during config validation *and* authorisation.
- HTTP head, header count, and body sizes (`4 MiB` default) are enforced by `read_bounded_conn` and 1P `http.next_request_with_limits`, rejecting oversized payloads with HTTP `413`.
- Client quota keys are scoped to `uid:<peer_uid>` or `uid:<peer_uid>:<sanitised_tag>` (`[A-Za-z0-9._-]`, max 64 chars) so one caller UID cannot spoof or exhaust another UID's bucket.
- Sliding-window budgets (`60` req / `200_000` tokens / `5_000_000` µUSD per `60 s`) and repeated-request SHA-256 loop circuit breakers (`3` repeats in `30 s`, `30 s` cooldown) guard against runaway loops.

### 6. Provider Failover & Policy Integrity

- `classify_failure` gates quota-exhaustion message wording heuristics strictly on HTTP `429`, `529`, and `403` (or explicit `RateLimit`/`Overloaded`/`QuotaExhausted` categories). Client and auth errors (`400`, `401`, `404`, `422`) never trigger quota trips, rolling windows, AIMD backoff, or circuit breakers — preventing crafted error text from poisoning availability.
- Every fallback candidate in `FailoverRouter.route` is re-checked against `enabled`, `ZdrPolicy.permits`, and `allow_fallback_cross_region` before dispatch. When `allow_fallback_cross_region` is `false` (default), failover cannot cross from a constrained region (e.g. `au`) to a different external region.

### 7. Consolidated MCP Server Safety

- Tool schemas specify `additionalProperties: false` and decode into `@std.Json(deny_unknown_fields)` structs.
- JSON-RPC batch requests are rejected (`ERR_INVALID_REQUEST`).
- `bloodpool_route` enforces non-empty printable model names, prompt bounds (`1..=262_144` bytes), valid residency values, and DLP redaction prior to backend dispatch.
- `bloodpool_drain` bounds provider names (`1..=64` printable bytes) and reasons (`<= 256` printable bytes), preserving underlying probe-driven `base_health`.

### 8. Optional Telemetry Safety

- **Telltale UDS (`src/telemetry/telltale.blood`):** Socket paths must be absolute, `<= 104` bytes, free of NUL/CR/LF and `..`, and inside a `0700` directory by default. Post-connect I/O is non-blocking and bounded by both monotonic deadline (`50 ms` default) and poll count (`64` default). Any failure degrades silently to a no-op.
  - **Known platform note (`0.0.26`):** `std.sys.Unix.connect` is blocking with no connect timeout flag. BloodPool mitigates this by validating path, existence, socket kind, and `0700` directory mode before calling `connect`.
- **OTLP/HTTP JSON (`src/telemetry/otlp.blood`):** Uses strict exact loopback matching (`127.0.0.1`, `localhost`, `[::1]` only — rejecting trailing dots, lookalike subdomains, and obfuscated forms), refuses remote plain `http://` unless explicitly overridden, rejects userinfo and percent-encoded hosts, strips `?`/`#` before appending signal paths, disables redirects (`max_redirects = 0`), redacts `extra_headers` in `Show`, handles optional credentials via `SecretCredential` with `std.text.zeroize`, and degrades silently to a no-op.

### 9. Strict YAML Parsing

Configuration files are parsed with strict `pkg/yaml` 1.2.2 limits: `max_depth: 32`, `max_nodes: 16_384`, `max_alias_expansions: 64`, `max_decoded_bytes: 1 MiB`, `max_input_bytes: 1 MiB`, `allow_duplicate_keys: false`, and `validate_aliases: true`.

## Reporting a Vulnerability

If you discover a security vulnerability in BloodPool, please report it privately to the repository maintainers via the repository's security advisory channel rather than opening a public issue. Include:

- A concise description of the impact and affected module.
- Minimal reproduction steps using synthetic placeholder values (never real credentials).
- Any suggested remediation.

Maintainers aim to acknowledge valid reports promptly and coordinate disclosure after a fix is available.
