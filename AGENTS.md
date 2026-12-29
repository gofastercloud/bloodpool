# AGENTS.md — BloodPool Engineering Rules

- **Pinned Blood toolchain:** `0.0.26` (declared in `package.blood`; `CACHE_FORMAT` 43).
- **Pre-push gate:** `blood check && bandage && blood test`.
- **Australian spelling** in prose, comments, and documentation (`normalise`, `serialise`, `prioritise`, `behaviour`, `colour`, `optimise`, `centre`).
- **File size limits:** New production files `<= 450` non-blank LOC (`<= 420` target); test files `<= 600` non-blank LOC (`*_tests.blood` with zero `pub` items).
- **1P package discipline:** Use verified Blood `0.0.26` packages (`bsqlite`, `http`, `mcp`, `mcp.stdio`, `jsonrpc`, `yaml`, `cache`, `pool`, `ratelimit`, `schedule`, `log`, `verify`) — never hand-roll HTTP, JSON-RPC, MCP, YAML, rate limiters, or SQLite parsers.
- **Zero wall-clock sleeps in unit tests:** Use deterministic clocks, counters, and mock/trait adapters.
- **Security guard hygiene:** Never assign non-placeholder string literals to identifiers containing `TOKEN`, `KEY`, `SECRET`, `PASS`, `PASSWD`, or `BEARER` (including test fixtures). Build synthetic test prefixes dynamically or use neutral names (`sample_hdr`, `auth_cred`, `probe_val`). Never commit PEM headers (`-----BEGIN `).
- **Blood `0.0.26` language & ownership notes:** There is NO `let mut` syntax — plain `let` locals are reassignable. Bare parameters (`fn f(x: T)`) and `v[i]` are read-only borrows; clone explicitly only when returning or moving out of a borrowed view. Pattern `#7118`: `{ CONST }` in patterns binds a local; write `{ CONST: CONST }` to match a `const` or unit variant. Use `Vec<u8>` instead of removed `bytes.Writer` (`#8654`). `http.ClientError.status` returns `Option<u16>` (`None` for 0).
- **Staged-module rule:** Foundational modules may land before `src/main.blood` wires CLI commands; do not add dummy callers outside `owned_files`.
