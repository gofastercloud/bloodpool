---
name: bloodpool
description: Operate and integrate with BloodPool, a security-first multi-provider LLM and ACP agent multiplexer over hardened Unix sockets, OpenAI-compatible JSON, and stdio MCP.
---

# BloodPool Integration Skill

Use this guide when configuring, checking, or routing LLM and agent traffic through BloodPool from any coding agent, CLI, or application. BloodPool is caller-agnostic and communicates over standard protocols.

## Core Commands

- **Validate config and security posture first:**
  `bloodpool doctor --config <path/to/config.yaml>`
  Confirms YAML validity, egress allowlist/SSRF rules, credential environment variable presence (without printing values), socket directory permissions (`0700`), and telemetry configuration.
- **Start the daemon:**
  `bloodpool serve --config <path/to/config.yaml> [--socket <path>] [--telltale-uds <path> | --no-telltale]`
- **Check daemon status and health:**
  `bloodpool status [--socket <path>]`
  `bloodpool health [--socket <path>]` (exits `0` when healthy, `1` when degraded or unreachable)
- **Send a single prompt:**
  `bloodpool chat --prompt "<text>" [--model <name>] [--provider <name>] [--system <text>] [--max-tokens <n>]`
  Connects to the running Unix-socket gateway by default; pass `--config <path>` to execute in-process.
- **Run as an MCP stdio server:**
  `bloodpool mcp --config <path/to/config.yaml>`

## Consolidated MCP Tools

| Tool | Purpose |
| --- | --- |
| `bloodpool_status` | Return gateway counters, pool warm-hit stats, failover totals, and per-provider pacing/breaker state. |
| `bloodpool_health` | Return aggregate and per-provider health (`Healthy`, `Degraded`, `Unhealthy`, `Draining`). |
| `bloodpool_route` | Route a DLP-redacted inference request (`model`, `prompt`, optional `system`, `max_tokens`, `provider`, `residency`, `require_zero_retention`, `client_id`). |
| `bloodpool_drain` | Set `draining` (`true`/`false`) on a named `provider` with an optional `reason`. Un-draining restores underlying probe-driven health rather than forcing `Healthy`. |

## Security Rules for Callers

1. **Never embed credentials in YAML `headers`:** Always reference an environment variable name via `cred_env`.
2. **Expect pre-egress DLP redaction:** Secret prefixes, auth schemes, PEM blocks, JWTs, email addresses, and phone numbers are replaced with `[REDACTED]` before leaving the gateway.
3. **Respect residency constraints:** Valid values are `any`, `au`, `eu`, `us`, and `local_only`. Cross-region fallback is disabled unless `allow_fallback_cross_region: true` is configured.
4. **Use `0700` socket directories:** The daemon creates/validates a `0700` parent directory and binds the socket at mode `0600`, authenticating callers by kernel peer UID.
5. **Treat Telltale telemetry as optional:** Pass `--no-telltale` to disable emission cleanly; if the ingest socket is absent, BloodPool degrades silently to a no-op.

## Troubleshooting

- **`egress_denied`:** Confirm the provider hostname appears verbatim in `allowed_hosts` (no wildcards), uses `https://` for non-loopback hosts with credentials, and is not a private/IMDS IP address.
- **`peer_auth_denied`:** Ensure the caller runs under an UID permitted by the daemon.
- **`loop_circuit_open` / `budget_exceeded`:** Wait for the sliding window or cooldown period to elapse rather than retrying identical failing requests in a tight loop.
- **`provider_response_id` duplicates:** BloodPool deduplicates repeated response IDs across requests and reports the count under `duplicate_ids` in `/v1/status`.
