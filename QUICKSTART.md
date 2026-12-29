# BloodPool 60-Second Quickstart (Agent-First)

BloodPool is a tiny, security-first warm multi-provider agent and LLM multiplexer written in pure Blood (`0.0.26`) under the [MIT licence](LICENSE). It speaks three standard interfaces — a hardened `0700` Unix domain socket, OpenAI-compatible HTTP/JSON, and stdio MCP — with zero caller lock-in.

> [!NOTE]
> Looking for a compact agent instruction sheet? See [skills/bloodpool/SKILL.md](skills/bloodpool/SKILL.md).

## 60-Second Path

### 1. Verify and build (~15 s)

Requires Blood `0.0.26` and `bandage` on `PATH`:

```bash
blood check && bandage && blood test && blood build --release
```

This produces `./bloodpool` (a small native release binary — see [benchmarks/RESULTS.md](benchmarks/RESULTS.md)).

### 2. Create a minimal hardened config (~15 s)

Save the following as `~/.config/bloodpool/config.yaml`. Credentials are **always** referenced by environment variable name (`cred_env`); placing credential-bearing headers in `headers` fails validation.

```yaml
socket_path: /tmp/bloodpool-run/bloodpool.sock
telltale_enabled: true
max_body_bytes: 4194304
max_pool_sessions: 16

default_policy:
  require_zero_retention: true
  residency: au
  allow_training: false
  allow_fallback_cross_region: false

allowed_hosts:
  - api.example.com

providers:
  - name: primary-au
    kind: matilda_au
    endpoint: https://api.example.com
    model: example-model
    cred_env: PRIMARY_API_CRED
    residency: au
    zero_retention: true
    no_training: true
    priority: 0
    rate_limit:
      rpm: 60
      tpm: 100000
      max_concurrency: 8
    timeouts:
      connect_ms: 5000
      first_token_ms: 30000
      request_ms: 120000
```

Supported `kind` values: `anthropic`, `gemini`, `openai_compat`, `matilda_au`, `ollama`, and `acp_stdio`.
Supported `residency` values: `any`, `au`, `eu`, `us`, and `local_only`.

### 3. Validate with `doctor` and start the daemon (~15 s)

Prepare the `0700` socket directory, export the provider credential variable (replace the placeholder with your real value at runtime), validate, and launch:

```bash
mkdir -p -m 700 /tmp/bloodpool-run
export PRIMARY_API_CRED="<your-provider-credential>"

./bloodpool doctor --config ~/.config/bloodpool/config.yaml
./bloodpool serve --config ~/.config/bloodpool/config.yaml
```

`doctor` outputs JSON (`{"ok":true,...}`) checking YAML validity, egress allowlist/SSRF rules, credential env presence (without printing values), socket directory permissions (`0700`), and telemetry configuration.

Add `--no-telltale` to disable telemetry emission explicitly. If Telltale is enabled and its socket is absent, BloodPool degrades silently to a no-op.

### 4. Smoke-test from your agent or shell (~15 s)

In a second terminal:

```bash
export BLOODPOOL_SOCKET=/tmp/bloodpool-run/bloodpool.sock

./bloodpool health
./bloodpool status
./bloodpool chat --model example-model --prompt "Reply with OK."
```

Or call the OpenAI-compatible HTTP-over-UDS endpoint directly:

```bash
curl --silent --show-error \
  --unix-socket "${BLOODPOOL_SOCKET}" \
  http://localhost/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"example-model","messages":[{"role":"user","content":"Reply with OK."}]}'
```

## Choose an Integration Mode

### Option A — Stdio MCP Server (zero daemon management)

Best for coding agents and MCP hosts that manage tool subprocesses directly:

```json
{
  "mcpServers": {
    "bloodpool": {
      "command": "/absolute/path/to/bloodpool",
      "args": ["mcp", "--config", "/absolute/path/to/config.yaml"]
    }
  }
}
```

Four consolidated tools are exposed with strict schemas (`additionalProperties: false`):

| Tool | Required Args | Optional Args | Purpose |
| --- | --- | --- | --- |
| `bloodpool_status` | — | — | Gateway counters, pool warm-hit stats, failover totals, and provider pacing/breaker state. |
| `bloodpool_health` | — | — | Aggregate and per-provider health (`Healthy`, `Degraded`, `Unhealthy`, `Draining`). |
| `bloodpool_route` | `model`, `prompt` | `system`, `max_tokens`, `provider`, `residency`, `require_zero_retention`, `client_id` | Dispatch a DLP-redacted inference request through routing and session pooling. |
| `bloodpool_drain` | `provider` | `draining`, `reason` | Drain or un-drain a provider while preserving probe-driven health state. |

JSON-RPC batch requests are rejected fail-closed.

### Option B — Hardened `0700` Unix Domain Socket

Best for multi-client local fleets sharing warm pools, rate limits, and loop circuit breakers. `serve` binds the socket at mode `0600` inside a `0700` directory and authenticates callers by kernel peer UID (`SO_PEERCRED` / `getpeereid`), automatically allowing the UID running `serve`.

| Endpoint | Method | Purpose |
| --- | --- | --- |
| `/v1/chat/completions` | `POST` | OpenAI-compatible chat completions with pre-egress DLP redaction and `cached_tokens` normalisation. |
| `/v1/acp` | `POST` | Validated JSON-RPC 2.0 dispatch to an enabled `acp_stdio` worker pool. |
| `/v1/status` | `GET` | Counters, dedup stats, failover counts, pool stats, and per-provider state. |
| `/v1/health` | `GET` | HTTP `200` when at least one enabled provider is healthy or degraded; `503` otherwise. |

### Option C — One-Shot CLI (`chat`)

Send a single prompt through the running gateway UDS, or add `--config` to run in-process without starting `serve`:

```bash
./bloodpool chat --config ~/.config/bloodpool/config.yaml \
  --model example-model \
  --system "Be concise." \
  --max-tokens 256 \
  --prompt "Summarise this patch."
```

## Precedence & Environment Variables

| Setting | Resolution Order (highest first) |
| --- | --- |
| Config file | `--config` > `BLOODPOOL_CONFIG` > `$HOME/.config/bloodpool/config.yaml` |
| Gateway socket | `--socket` > `BLOODPOOL_SOCKET` > `cfg.socket_path` > `$XDG_RUNTIME_DIR/bloodpool/bloodpool.sock` > `/tmp/bloodpool/bloodpool.sock` |
| Telltale telemetry | `--no-telltale` / `telltale_enabled: false` disables; otherwise `--telltale-uds` > `TELLTALE_UDS` > `cfg.telltale_uds` > `$XDG_RUNTIME_DIR/telltale.sock` |

## Agent Guardrails & Error Reference

| Signal / Error | Cause & Action |
| --- | --- |
| `egress_denied` | Add the exact hostname (no wildcards) to `allowed_hosts`. Non-loopback credentialled requests require `https://`, and private/IMDS/obfuscated IPv4/IPv6 addresses are blocked. |
| `peer_auth_denied` (HTTP `403`) | Caller UID is not authorised by the daemon. Run the caller under the same UID as `bloodpool serve`. |
| HTTP `413` | Request exceeds `max_body_bytes` (default `4 MiB`) or header limits. Trim the payload. |
| `loop_circuit_open` / `budget_exceeded` (HTTP `429`) | Repeated identical `(path, body)` requests (`3` in `30 s`) or sliding-window quota reached. Back off until cooldown expires instead of retrying in a tight loop. |
| Missing credential env | Ensure the env var named in `cred_env` is exported and non-empty before running `doctor`, `serve`, `mcp`, or `chat --config`. |
| `duplicate_ids` rising | Upstream repeated `provider_response_id`; BloodPool deduplicates automatically and tracks the count in `/v1/status`. |
| Local HTTP mock rejected | Under Blood `0.0.26`, `http.Client.Live` rejects plain `http://127.0.0.1` (`RequestError.Insecure`) and self-signed `https://127.0.0.1` (`RequestError.PrivateAddress`). Use an `acp_stdio` mock worker for local end-to-end tests. |
| Missing secrets/PII in prompt | Expected behaviour: Layer-1 DLP replaces matched credential prefixes, bearer schemes, PEM blocks, JWTs, emails, and phone numbers with `<REDACTED>` before egress. |

## Next Steps

- [README.md](README.md) — Overview, CLI reference, and benchmark summary.
- [ARCHITECTURE.md](ARCHITECTURE.md) — Layering, request lifecycle, pooling, routing, and telemetry design.
- [SECURITY.md](SECURITY.md) — Threat controls, DLP/SSRF firewall, credential custody, and vulnerability reporting.
- [CONTRIBUTING.md](CONTRIBUTING.md) — Pre-push gate, coding standards, and Blood `0.0.26` guidelines.
- [LICENSE](LICENSE) — MIT License.
