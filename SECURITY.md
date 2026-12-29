# Security Policy & Architecture

Security is the primary design requirement for BloodPool. Every boundary fails closed, every secret is isolated from formatting and serialisation, and all outbound requests pass deterministic policy checks before leaving the process.

## Threat Model & Controls

### 1. Secret & Credential Custody

- Credentials are loaded from environment variables named in `cred_env` (never embedded in YAML headers).
- `ProviderProfile.headers` and `HttpAdapterConfig.extra_headers` reject credential-bearing header names case-insensitively (`authorization`, `x-api-key`, `proxy-authorization`, `cookie`, `x-auth-token`) and forbid CR/LF characters.
- Custom `std.Show` and `std.Json` implementations on `ProviderProfile`, `GatewayConfig`, `HttpAdapterConfig`, and `SecretCredential` unconditionally redact sensitive values as `[REDACTED]`.
- Raw credential bytes live in `SecretCredential`, a linear wrapper around `std.crypto.Secret<Vec<u8>>`, zeroised and wiped immediately after building an outbound request.

### 2. Layer-1 DLP & Egress Firewall

Before any outbound HTTP request is transmitted, `bloodpool.security` enforces:

- **Strict Host Allowlist:** Outbound hosts must match an explicit entry in `allowed_hosts` after ASCII lowercasing and trailing-dot stripping. Wildcards are ignored.
- **URL Hardening:** Rejects empty URLs, control characters, whitespace, backslashes, non-ASCII characters (blocking fullwidth/IDN obfuscation), userinfo (`user@host`), percent-encoding in hosts, and unsupported schemes. `DlpError.UnsupportedScheme` redacts its value in `Show`.
- **SSRF Protection:** Blocks cloud metadata hostnames (`metadata.google.internal`, `metadata.goog`, `metadata.azure.internal`, `instance-data.ec2.internal`), RFC 1918 private addresses, link-local/IMDS (`169.254.0.0/16`), carrier-grade NAT (`100.64.0.0/10`), multicast/reserved ranges, unspecified addresses, obfuscated numeric/hex IPv4 forms, and IPv6-mapped/NAT64/embedded IPv4 bypasses.
- **Transport Confidentiality:** Fails closed when plain `http://` targets a non-loopback host while carrying credentials or when `require_https` is enabled.
- **Residency & Zero Data Retention (ZDR):** Enforces `DataResidency` (`any`, `au`, `eu`, `us`, `local_only`), `require_zero_retention`, and `allow_training: false` on both primary selection and fallback routing (`allow_fallback_cross_region`).
- **Pre-Egress Redaction:** Scans outbound prompts, system prompts, and tool schemas for credential prefixes, auth schemes, PEM blocks, JWTs, email addresses, and phone numbers, replacing matches with `[REDACTED]` and tracking deterministic counters. Error response snippets from upstream HTTP failures are also redacted before surfacing.

### 3. Hardened HTTP Transport

- Automatic HTTP redirects are disabled (`max_redirects = 0`, `allow_https_downgrade = false`). Any 3xx response fails closed as `RedirectForbidden`.
- Connect, first-token, idle, and total request timeouts are mandatory and finite.
- Response body sizes are strictly bounded (`max_response_bytes`).
- Streaming and non-streaming `provider_response_id` values are deduplicated in `PoolRuntime.dedup` across requests to prevent duplicate accounting or replay artefacts.

### 4. Process Isolation for ACP Workers

- `acp_stdio` workers spawn with `own_group: true` and `detached: false` (`reset_sigpipe: true`).
- Crashes, timeouts, expiry, and shutdown terminate the entire worker process group via `std.sys.IoChild.abort` (`SIGKILL(-pgid)` on POSIX).
- Command paths, arguments, working directories, and environment entries are checked for NUL and CR/LF injection before spawn.
- Frame sizes and skipped JSON-RPC notification counts are strictly bounded.

### 5. Local Gateway Hardening

- The gateway socket directory must exist with mode `0700` (or is created with `0700`), and the Unix domain socket itself binds with mode `0600`.
- Every connection verifies kernel peer credentials (`SO_PEERCRED` on Linux, `getpeereid` on macOS) against `allowed_uids`. Empty allowlists fail closed.
- HTTP head, header count, and body sizes are enforced via `pkg/http`'s `http.next_request_with_limits`.
- Client quota keys are scoped to `uid:<peer_uid>[:<sanitised_tag>]` so one UID cannot exhaust another UID's budget.
- Sliding-window request/token/cost budgets and repeated-request loop circuit breakers guard against runaway loops.

### 6. Optional Telemetry Safety

- Telltale socket paths must be absolute, `<= 104` bytes, free of NUL/CR/LF and `..` traversal, and reside in a `0700` directory by default.
- Post-connect sends and receives are non-blocking and bounded by both deadline and poll count.
- **Known platform note:** In Blood `0.0.26`, `std.sys.Unix.connect` is blocking with no connect timeout flag. BloodPool mitigates this by validating path, existence, socket kind, and `0700` directory mode before connecting, and degrading silently to a no-op on any failure.

### 7. Strict YAML Parsing

Configuration files are parsed with strict `pkg/yaml` resource limits: `max_depth: 32`, `max_nodes: 16384`, `max_alias_expansions: 64`, `max_decoded_bytes: 1 MiB`, `max_input_bytes: 1 MiB`, `allow_duplicate_keys: false`, and `validate_aliases: true`.

## Reporting a Vulnerability

If you discover a security vulnerability in BloodPool, please report it privately to the repository maintainers via the repository's security advisory channel rather than opening a public issue. Include:

- A concise description of the impact and affected module.
- Minimal reproduction steps using synthetic placeholder values (never real credentials).
- Any suggested remediation.

Maintainers aim to acknowledge valid reports promptly and coordinate disclosure after a fix is available.
