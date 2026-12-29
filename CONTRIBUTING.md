# Contributing to BloodPool

Thank you for your interest in contributing to BloodPool (`bordersquirrel_bloodpool`), a tiny, security-first warm multi-provider agent and LLM multiplexer written in pure Blood (`0.0.26`).

This guide applies equally to human contributors and automated coding agents. By submitting a pull request, you agree that your contribution is licensed under the MIT licence — see [LICENSE](LICENSE).

## Prerequisites

- **Blood toolchain:** `0.0.26` pinned in [package.blood](package.blood) (`CACHE_FORMAT` 43).
- **`bandage`:** Architectural boundary, capability, and lint checker.
- **Verified 1P packages:** Dependencies declared in [package.blood](package.blood) (`bsqlite`, `http`, `mcp`, `mcp.stdio`, `jsonrpc`, `yaml`, `cache`, `pool`, `ratelimit`, `schedule`, `log`, and test-only `verify`).

## Local Setup

Clone the repository and enable the bundled pre-push hook ([.githooks/pre-push](.githooks/pre-push)):

```bash
git config core.hooksPath .githooks
```

Verify the baseline toolchain and test suite:

```bash
blood check && bandage && blood test
```

Build the optimised release binary:

```bash
blood build --release
```

> [!TIP]
> When running concurrent checks across separate worktrees, isolate the Blood cache database with `BLOOD_DB=/tmp/bloodpool-test blood test`.

## Pre-Push Gate

Every change must pass the three-step gate before opening a pull request or pushing:

```bash
blood check && bandage && blood test
```

The [.githooks/pre-push](.githooks/pre-push) hook executes these exact commands. Do not bypass the hook.

## Architecture & Layer Discipline

[bandage.toml](bandage.toml) enforces a strict top-down dependency graph. Higher layers may import lower layers, never the reverse:

| Order | Layer | Primary Files | Responsibility |
| --- | --- | --- | --- |
| 1 | `bloodpool.main` | `src/main.blood` | CLI entrypoint, `CredCache` preloading, capability wiring |
| 2 | `bloodpool.server` | `src/server/uds_gateway.blood`, `src/server/mcp_server.blood` | Hardened `0700` UDS HTTP/JSON daemon and stdio MCP server |
| 3 | `bloodpool.telemetry` | `src/telemetry/telltale.blood`, `src/telemetry/otlp.blood` | Optional Telltale UDS and OTLP/HTTP JSON exporters |
| 4 | `bloodpool.providers` | `src/providers/acp_pool.blood`, `src/providers/http_adapters.blood`, `src/providers/tls_openssl.blood` | ACP stdio pool, HTTP/SSE/NDJSON adapters, pinned TLS seam |
| 5 | `bloodpool.routing` | `src/routing/pacing.blood`, `src/routing/failover.blood` | AIMD token-bucket pacing, circuit breakers, failover router |
| 6 | `bloodpool.pool` | `src/pool/prefix_cache.blood`, `src/pool/session_pool.blood` | Prompt prefix SHA-256 cache pinning and warm session pool |
| 7 | `bloodpool.security` | `src/security/dlp.blood` | Layer-1 DLP redaction, SSRF guard, egress firewall, residency |
| 8 | `bloodpool.model` | `src/model/types.blood`, `src/model/config.blood` | Generic IR, provider profiles, strict YAML loader, secret custody |

Key rules enforced by [bandage.toml](bandage.toml) and [AGENTS.md](AGENTS.md):

- **Error rules:** `unused-variant = "error"`, `duplicate-function = "error"`, and `new-access = "error"`. Any new package capability requires explicit review and justification in [package.blood](package.blood).
- **Complexity ceiling:** Maximum cyclomatic complexity is `25` (`[complexity] max = 25`).
- **1P package discipline:** Use verified Blood `0.0.26` packages rather than hand-rolling HTTP, JSON-RPC, MCP, YAML, rate limiters, or SQLite parsers.
- **Staged-module rule:** Foundational modules may land before `src/main.blood` wires CLI commands. Do not add dummy callers solely to quiet unused warnings.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full request lifecycle and design rationale.

## Code, Style & Size Standards

- **Australian spelling** in all prose, comments, and documentation (`normalise`, `serialise`, `prioritise`, `behaviour`, `colour`, `optimise`, `centre`, `zeroise`, `authorisation`, `licence`).
- **File size limits:**
  - Production files: `<= 450` non-blank LOC (`<= 420` target).
  - Test files: `<= 600` non-blank LOC, named `*_tests.blood`, with **zero `pub` items**.
- **Focused changes:** Keep edits minimal, cohesive, and scoped to a single concern. Do not mix unrelated refactors with bug fixes or features.
- **Documentation parity:** When CLI flags, YAML fields, MCP schemas, or security invariants change, update [README.md](README.md), [QUICKSTART.md](QUICKSTART.md), [ARCHITECTURE.md](ARCHITECTURE.md), or [SECURITY.md](SECURITY.md) in the same pull request.

## Blood `0.0.26` Language & Ownership Notes

Keep these toolchain-specific rules in mind when writing or reviewing `.blood` files:

- **No `let mut` syntax:** Plain `let` locals are already reassignable.
- **Borrowing semantics:** Bare parameters (`fn f(x: T)`) and indexed reads (`v[i]`) are read-only borrows. Clone explicitly only when moving out of or returning a borrowed view.
- **Pattern matching (`#7118`):** Writing `{ CONST }` in a pattern binds a local variable. Write `{ CONST: CONST }` to match a `const` or unit variant.
- **Byte buffers (`#8654`):** Use `Vec<u8>` rather than the removed `bytes.Writer`.
- **HTTP error statuses:** `http.ClientError.status` returns `Option<u16>` (`None` when status is `0` / transport-level failure).
- **Linear lifecycle types:** Types such as `SecretCredential`, `CredCache`, `PoolRuntime`, `SessionLease`, and `AcpPool` are `linear` so credentials are wiped, pool leases released, and worker process groups reaped deterministically.
- **Explicit state threading:** Stateful handlers take ownership via `move` and return `(updated_state, outcome)` so updates cannot be silently lost via value copies.

## Testing Expectations

- **Zero wall-clock sleeps or timing assertions in unit tests:** Inject deterministic monotonic timestamps (`now_ns: u64`), counters, or mock/trait adapters (such as `TelltaleClock` and fake transports).
- **Cover fail-closed paths:** When adding validation, routing, parsing, or security logic, test both the happy path and rejection cases (invalid bounds, unknown fields, missing allowlist entries, non-pressure HTTP errors, SSRF variants, oversized inputs).
- **Verify redaction:** Confirm error messages, `Show`, and `Json` outputs emit `<REDACTED>` rather than raw fixture values.
- **Keep tests self-contained:** Never depend on live external networks, real provider accounts, or ambient user config files during `blood test`.

## Security Hygiene

Security is BloodPool's top priority. Follow these rules on every commit:

1. **No inline credentials:** Provider credentials enter strictly via environment variable names (`cred_env`, or `api_key_env` alias). Credential-bearing headers (`authorization`, `x-api-key`, `proxy-authorization`, `cookie`, `x-auth-token`) are rejected in YAML and extra header maps.
2. **Neutral test fixtures:** Never assign non-placeholder string literals to identifiers containing credential-related terms (`TOKEN`, `KEY`, `SECRET`, `PASS`, `PASSWD`, `BEARER`), including in `*_tests.blood`. Use neutral names such as `sample_hdr`, `auth_cred`, or `probe_val`, and assemble synthetic prefix patterns dynamically at runtime.
3. **No PEM header markers:** Never commit literal PEM opening header lines or real private material anywhere in source, tests, or documentation.
4. **Preserve fail-closed defaults:** Never relax `require_0700_dir`, `allowed_uids` checks, `max_redirects = 0`, `allow_training: false`, `allow_fallback_cross_region: false`, or pressure-status gating without an updated entry in [docs/sdr/INDEX.md](docs/sdr/INDEX.md) and [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md).
5. **Zero private or internal references:** Keep code, comments, examples, and docs public-ready with no private repository links or internal tooling references.

### Reporting Vulnerabilities

Do not open public issues for security vulnerabilities. Follow the private disclosure instructions in [SECURITY.md](SECURITY.md#reporting-a-vulnerability) and use only synthetic placeholder values in reproduction steps.

## Pull Request Workflow

1. Branch from the default branch with a concise, descriptive name.
2. Write focused commits using Conventional Commits prefixes (`feat(scope):`, `fix(scope):`, `docs(scope):`, `refactor(scope):`, `test(scope):`).
3. Ensure `blood check && bandage && blood test` passes cleanly with zero new warnings introduced by your change.
4. In the PR description, summarise:
   - What changed and why (behaviour, security posture, or performance impact).
   - How you verified it (commands run and notable edge cases tested).
   - Any platform limitations, follow-up notes, or doc updates.

## Licence

All contributions to BloodPool are released under the [MIT License](LICENSE).
