# BloodPool

A tiny, security-first warm multi-provider agent and LLM multiplexer daemon written in pure Blood (`0.0.25`) under the MIT licence.

BloodPool works with any coding agent, CLI, or application over standard `0700` Unix sockets, OpenAI-compatible HTTP/JSON, and stdio MCP — zero framework lock-in, sub-5 MB native binary target, and strict egress security from day one.

## What It Provides

- **Security First:** Zero-trust Layer-1 DLP and secret/PII redaction before egress, strict host allowlist, trailing-dot/IPv6-mapped IMDS & private-IP SSRF guard, fail-closed refusal of non-loopback plain HTTP with credentials, regional data-residency enforcement, and `std.crypto.Secret` custody.
- **Warm Multiplexing & Speed:** Persistent warm ACP stdio worker pools (`own_group` isolation + `SIGKILL(-pgid)` teardown), canonical prompt prefix SHA-256 cache pinning, and direct HTTP/SSE adapters (Anthropic, Gemini, OpenAI-compatible, Matilda Code AU, Ollama) with streaming token dedup.
- **Resilient Routing:** Priority AIMD token-bucket & RPM/TPM pacing, circuit breakers, quota-exhaustion classification (`429`/`529`/rolling windows), and deterministic `primary -> fallback` failover.
- **Native Optional Telltale Telemetry:** Emits `bloodpool_*` metrics over `telltale.sock` from the first build, silently degrading to a zero-overhead no-op when Telltale is absent or disabled (`--no-telltale`).

## Quick Check

```bash
blood check && bandage && blood test
```
