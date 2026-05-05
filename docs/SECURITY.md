# Security

This document is **strict, enforceable rules**, not guidelines. Consult it before touching anything in `src/core/auth.ts`, `src/lib/redis.ts`, `src/db/`, or any code dealing with credentials, hashing, headers, rate limiting, or input handling.

## Threat model

This server is exposed over HTTPS to multiple external clients authenticated by API key. Assumed adversaries:

- **Stolen API key** — attacker obtains a valid key (phishing, accidental commit, log leak). Mitigation: blacklisting, rate limits, per-key metrics anomaly detection.
- **Database compromise** — attacker reads the `api_keys` table. Mitigation: HMAC with separately-stored pepper means hashes alone don't grant access.
- **DNS rebinding** — malicious website's JavaScript tries to call our server via a victim's browser. Mitigation: Origin and Host header validation.
- **Tool poisoning** — malicious tool description manipulates LLM behavior. Mitigation: tool metadata is reviewed; tools are loaded only from `src/tools/`.
- **Prompt injection via tool output** — a tool returns text that manipulates the calling LLM. Mitigation: tool authors aware; we don't sanitize content (LLM's responsibility), but we never echo unvalidated user input back into our own prompts.
- **Supply chain** — malicious npm package. Mitigation: minimal dependencies, manual approval for additions, lockfile, optional `npm audit signatures` in CI.

## Rule 1: API key hashing — HMAC-SHA256 only

**NEVER** use bcrypt, argon2, scrypt, or PBKDF2 for API keys. They are designed for low-entropy passwords and add 200-500ms per verification. API keys have 256 bits of entropy, where intentional slowness offers zero security benefit and breaks our latency budget.

**Use HMAC-SHA256 with a server-side pepper.** The pepper lives in environment configuration, separate from the database. Database compromise alone does not yield key recovery.

```typescript
import { createHmac, timingSafeEqual } from 'node:crypto';

const PEPPER = config.apiKeyHmacSecret;  // 32+ bytes, env var, never in DB

export function hashApiKey(key: string): string {
  return createHmac('sha256', PEPPER).update(key).digest('hex');
}

export function verifyApiKey(provided: string, storedHash: string): boolean {
  const computed = hashApiKey(provided);
  const a = Buffer.from(computed, 'hex');
  const b = Buffer.from(storedHash, 'hex');
  if (a.length !== b.length) return false;
  return timingSafeEqual(a, b);
}
```

The pepper itself must be:
- Generated with `crypto.randomBytes(32)`.
- Stored in environment configuration (or secrets manager in production).
- **Never** logged, echoed in errors, or committed to the repo.
- Rotated only with a coordinated re-hash of all existing keys (rare).

## Rule 2: Constant-time comparison for all credentials

**NEVER** use `===` or `==` for hashes, tokens, signatures, MAC codes, or any credential comparison. Use `crypto.timingSafeEqual()` — but note its requirements:

- Both buffers must be the same length. Compare lengths first; if mismatched, return false **without** calling `timingSafeEqual` (which throws on length mismatch).
- Convert hex strings to Buffers before comparing.
- This applies even when comparing hashes — the hash itself is not secret, but the comparison pattern protects against timing-based side channels in any future code that derives from this pattern.

## Rule 3: Generate keys with sufficient entropy

```typescript
import { randomBytes } from 'node:crypto';

export function generateApiKey(prefix = 'mcp_live'): string {
  return `${prefix}_${randomBytes(32).toString('base64url')}`;
}
```

- 32 bytes = 256 bits of entropy. **Do not** reduce.
- Prefix identifies the key environment (`mcp_live`, `mcp_test`) and is stored separately in `key_prefix` for searchable identification.
- Show the raw key to the user **exactly once** at creation. Store only the HMAC hash.
- Use `base64url` (URL-safe, no padding), not hex (longer) or base64 (has `+`, `/`, `=`).

## Rule 4: HTTP header validation

Every request to `/mcp` must have `Origin` and `Host` validated **before** any business logic.

- **Allowed origins** are defined in config (`EMCP_ALLOWED_ORIGINS=https://app.example.com,https://...`). Wildcards forbidden.
- For requests without an Origin header (server-to-server, curl), apply a stricter policy: require a valid API key with the `allow_no_origin` flag set on it. Default new keys to `false`.
- Reject mismatched `Host` (DNS rebinding defense). The expected host is in config (`EMCP_PUBLIC_HOST=mcp.example.com`).
- Return **HTTP 403** for header validation failures. Do **not** reveal which header failed in the response body — log it, but respond with a generic "forbidden" message.

```typescript
function validateHeaders(req: IncomingMessage): { ok: true } | { ok: false; reason: string } {
  const origin = req.headers.origin;
  const host = req.headers.host;
  if (host !== config.publicHost) return { ok: false, reason: 'host-mismatch' };
  if (origin && !config.allowedOrigins.includes(origin)) return { ok: false, reason: 'origin-not-allowed' };
  return { ok: true };
}
```

## Rule 5: Logging — what to NEVER log

The Pino logger is configured with `redact` paths. Do not work around it.

**Never log:**

- Full API keys, ever. Log the prefix only (`mcp_live_k7Hj9mNqR2`).
- The HMAC pepper, JWT secrets, database passwords, Redis passwords.
- `Authorization`, `Cookie`, `Set-Cookie`, `X-Api-Key` headers (full values).
- Request bodies for endpoints that may contain credentials (login, key creation).
- Tool inputs that are flagged sensitive in the tool's schema (use `.describe('...').meta({ sensitive: true })` and the logger middleware will redact).

**Always log:**

- Request ID (correlate across services).
- API key prefix and `key_id` (UUID — safe to log, identifies the key without leaking it).
- Tool name, status, duration.
- Errors with stack traces (but not the credentials that caused them).

Pino redaction config (in `src/lib/logger.ts`):

```typescript
const logger = pino({
  redact: {
    paths: [
      'req.headers.authorization',
      'req.headers.cookie',
      'req.headers["x-api-key"]',
      '*.apiKey',
      '*.password',
      '*.secret',
      '*.token',
      '*.hmacSecret',
    ],
    censor: '[REDACTED]',
  },
});
```

## Rule 6: Input handling

Zod validation is the first line of defense, not the last.

- **Length limits**: every string input has a `.max()`. Default to 1000 unless there's a reason to allow more.
- **Control characters**: strip or reject `\x00` (null bytes) in path-like inputs.
- **SSRF on URL fetches**: resolve the URL and call `assertPublicHostname()` from `src/shared/net/ssrf.ts` before issuing any request. Re-check at fetch time if the URL crosses a trust boundary (TOCTOU).
- **Path traversal**: never construct a filesystem path from user input without `path.resolve()` and a check that the result is within the expected directory. Better: don't accept paths at all — accept identifiers and resolve them yourself.
- **SQL**: parameterized queries only. `pg` placeholders (`$1`, `$2`). Never string-concatenate SQL, even for "trusted" inputs.
- **Shell**: never `exec()` user input. Use `execFile()` with an argument array, and prefer not invoking shells at all.
- **URLs**: if a tool fetches a URL from input, restrict the protocol (`https:` only), block private IP ranges (SSRF defense), and set a fetch timeout.

## Rule 7: Rate limiting

Every API key has a default rate limit applied at the auth middleware layer. Tools may add tighter per-tool limits via metadata.

- Implementation: Redis sliding window via Lua script (atomic, no race conditions).
- Defaults: 60 requests/minute per key (configurable per key via `rate_limit_per_minute` column).
- On exceed: HTTP 429 with `Retry-After` header. Do not consume a "request slot" for the rejected request itself.
- Always return rate limit headers on **all authenticated responses**, not just rejections: `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`. Pre-auth failures (missing/malformed credentials) cannot report per-key limits and are excluded.

## Rule 8: Auth response codes

| Condition | HTTP | JSON-RPC error code |
|--|--|--|
| Missing `Authorization` header | 401 | -32001 (auth required) |
| Malformed bearer token | 401 | -32002 (invalid token format) |
| Key not found | 401 | -32003 (invalid credentials) |
| Key blacklisted | 403 | -32004 (key blacklisted) |
| Key soft-deleted | 403 | -32005 (key deleted) |
| Unknown session / session-key mismatch | 404 | -32006 (session not found) |
| Origin / Host invalid | 403 | -32007 (forbidden) |
| Rate limit exceeded | 429 | -32029 (rate limited) |

Error response messages should be **generic** to avoid leaking enumeration vectors. The detailed reason goes to logs, not to the client. Example: blacklisted and deleted keys both return "Authentication failed" to the client; the audit log distinguishes them.

**Exception**: blacklisted and deleted keys MAY receive distinct messages (`"This API key has been blocked."`, `"This API key has been deleted."`) per product requirements. This is a deliberate trade-off — it leaks status but provides clearer UX for legitimate key holders. Confirmed by user requirements.

**Session conflation (`-32006`)**: a key holder presenting another key's session ID receives the same `"Session not found"` response as a stale / unknown session. Distinguishing the two would let a key holder probe for session IDs belonging to other keys. Same HTTP status, same JSON-RPC code, same message — the audit log distinguishes the two outcomes for forensic review.

## Rule 9: Secrets and configuration

- All secrets in environment variables. Use `node --env-file=.env` (no `dotenv` package).
- `.env` is `.gitignore`'d. `.env.example` is committed with placeholder values and inline comments explaining each variable.
- For production, secrets should come from a secrets manager (Vault, AWS Secrets Manager, etc.) injected as env vars at process start — not from a `.env` file on disk.
- The config module (`src/config.ts`) parses env vars through Zod at startup and **fails loudly** if anything is missing or invalid. No silent defaults for security-relevant config.

## Rule 10: TLS

- TLS termination happens at the reverse proxy (nginx/Caddy). The Node.js process binds to `127.0.0.1` and speaks plain HTTP on the loopback interface only.
- The reverse proxy sets `X-Forwarded-Proto: https` and `X-Forwarded-For: <client-ip>`. The app trusts these headers **only** because it's bound to loopback — direct external connections are impossible.
- HSTS, certificate management, cipher suites — proxy's responsibility.

## Rule 11: Dependency hygiene

- Lockfile (`package-lock.json` or `bun.lockb`) is committed.
- CI runs `npm audit --omit=dev` (or equivalent) and fails on high/critical vulnerabilities.
- Optionally run `npm audit signatures` to verify package signatures.
- New dependencies require user approval (see `AGENTS.md`). Approval criteria includes:
  - Active maintenance (commits in last 6 months).
  - Reasonable transitive dep count.
  - No known CVEs.
  - Justification that no built-in alternative suffices.

## Rule 12: Audit logging

Every authenticated request produces an audit log entry (separate from the operational log). At minimum:

- Timestamp
- API key ID and prefix (never raw key)
- Tool name (or `null` for non-tool endpoints)
- Outcome (success / error category)
- Duration
- Bytes in / out

Audit logs go to a separate Pino transport (file or external sink) and are retained per compliance policy (default: 90 days). They must not be redacted via the operational redaction config — they have their own (stricter) redaction.

## Rule 13: Outbound proxy egress

When `EMCP_PROXY_URLS` is set, every external HTTP fetch from the server and worker goes through `fetchExternal` (`src/shared/net/egress.ts`), which hands requests to `undici.ProxyAgent`. This rule enforces the security properties that must hold regardless of what the operator configures.

**Credential redaction, always.** Any proxy URL bound for a log line, error message, metric label, CLI confirmation, or operator-facing output MUST pass through `maskProxyUrl` (`src/shared/net/proxy/redact.ts`) first. The function replaces the `user:pass@` portion with `***@` without changing the rest of the URL. The installer's prompts and the runtime config loader both use it.

- **Never** embed `EMCP_PROXY_URLS` / `EMCP_SEARXNG_OUTGOING_PROXIES` values in a `ConfigError` message raw. The refinement messages in `src/config.ts` are crafted to describe the defect generically ("invalid proxy URL (cannot parse)", "proxy URL must use http: or https:") and must stay that way. A regression test asserts that `loadConfig` throws on a credentialed malformed URL without echoing the credentials — keep it.
- **Never** label a Prometheus metric with a proxy URL. The `proxy_id` label uses the pool-index form (`p0`, `p1`, …) emitted by the pool itself. High-cardinality URLs would break Prometheus AND leak secrets at the `/metrics` endpoint.
- **`/metrics` is loopback-only** (same binding rules as `/health`). Operators with shell access can view proxy latencies and cooldown counts; external scrapers cannot reach it.

**DNS-rebinding TOCTOU trade-off in proxy mode.** `fetchSafe` normally pins the DNS lookup to the first resolved IP and reuses it for the connect, closing the classic rebinding TOCTOU window. That pinning is **not** possible when tunneling through a proxy via CONNECT — the proxy resolves the target itself. What we do instead:

- `assertPublicHostname` still runs on the target hostname *client-side* before every hop. A hostname that resolves to a private/loopback/link-local address from the app's DNS is rejected before `fetchExternal` is even called.
- An attacker who controls DNS and flips the target's A/AAAA record *between* the app's resolve and the proxy's resolve can bypass the client-side check. This is inherent to any proxied HTTP client and is the trade-off the operator accepts when setting `EMCP_PROXY_URLS`.
- `fetchSafe` takes a `proxy: 'off'` option for diagnostic paths (probes against the proxy itself) that need the pinned flow. Tools and workers never set it.

**Proxy-allowlist policy.** This codebase does NOT accept arbitrary proxy URLs from runtime input. `EMCP_PROXY_URLS` is read at startup only (Zod-validated in `src/config.ts`); there is no per-request proxy-override API surface and no tool can introspect or inject proxy state. Adding runtime proxy control would require explicit threat-model review.

**Internal-URL carve-out.** The external proxy pool MUST NOT handle internal traffic:

- Postgres, Redis, and the internal SearXNG URL (`http://searxng:8080` on the compose bridge) never touch `fetchExternal`. Routing them through an external proxy creates a traffic loop and/or exposes internal service traffic to the proxy operator.
- The `web-search` tool intentionally keeps a raw `fetch()` call with an inline comment explaining the carve-out; if a future "consistency fix" moves it onto `fetchExternal`, the compose stack breaks and SearXNG becomes unreachable. Reviewers MUST catch this.
- SearXNG's own outbound (engine scrapers) has a separate env var (`EMCP_SEARXNG_OUTGOING_PROXIES`) rendered into `settings.yml` by `infra/searxng/entrypoint.sh`. That path is deliberately independent of the Node-side pool.

**Forbidden URL schemes.** `EMCP_PROXY_URLS` accepts only `http://` and `https://` schemes. SOCKS5 is intentionally unsupported — adding it requires additional validation (SOCKS5 authentication modes have their own pitfalls) and an explicit threat-model review. The Zod validator rejects any other scheme at startup.

**Shutdown guarantee.** Every `ProxyAgent` is registered for close via `registerShutdown('proxy-pool', ...)` in `src/shared/net/proxy/registry.ts`. In-flight CONNECT tunnels drain during the normal shutdown sequence; orphaned sockets cannot persist past the grace window.

## Rule 14: Container runtime posture (OWASP Docker Cheat Sheet)

eMCP runs exclusively on a **rootless Docker daemon**. Every compose service measurably satisfies the relevant rules of the [OWASP Docker Security Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Docker_Security_Cheat_Sheet.html). These are enforced — not aspirational:

- **MUST NOT** bind-mount the **rootful** docker socket (`/var/run/docker.sock` as a HOST path) into any container (rule #1). The rootful socket equals host root; mounting it converts container RCE into host-root RCE, which is exactly what OWASP #1 was written to forbid. `scripts/install.test.sh` asserts this.
- **MAY** bind-mount the operator's **rootless** docker socket into the single `mcp-server` service so the `python-execute` tool can spawn sandbox containers as siblings (Rule 15). The blast-radius math is fundamentally smaller than rootful: an attacker with rootless socket access reaches operator-user privileges on the host (read/write to the operator's files, restart the operator's services), **not host root**. The carve-out is narrowly scoped — `scripts/install.test.sh` enforces that (a) only `mcp-server` mounts the socket, (b) the source path is the rootless `${EMCP_DOCKER_SOCKET}` resolved by `install.sh` from `$XDG_RUNTIME_DIR`, never the literal rootful host path, and (c) every other compose service is socket-free. Operators who want to deploy without this carve-out can leave `EMCP_DOCKER_SOCKET` unset; compose-up will fail-fast and `python-execute` will return `isError` at runtime, but every other tool keeps working.
- **MUST run with a non-root container user wherever feasible** (rule #2). Every compose service runs with the Dockerfile's `USER emcp` (uid 10001) **except `mcp-server`**, which runs as container UID 0 (compose `user: "0:0"`). The exception is required because the bind-mounted rootless docker socket has unpredictable group ownership across rootless-docker installers (some create it owned by the operator's primary GID, others by a subgid that's opaque inside the container's userns), so no portable supplementary-GID match exists. Container UID 0 under rootless docker maps to the host **operator** UID (the socket's owner), **not host root** — the userns guarantee holds, and the practical blast radius is unchanged from running as UID 10001 (operator-user privileges either way). Every other hardening on `mcp-server` stays in force: `cap_drop: ALL`, `no-new-privileges:true`, `read_only: true`, default seccomp, dropped network access on the data plane. `mcp-worker`, postgres, redis, searxng, migrate, and caddy all retain their non-root container user — `scripts/install.test.sh` asserts the carve-out is scoped to mcp-server only.
- **MUST** run the host Docker daemon in rootless mode. `scripts/preflight-rootless.sh` refuses to continue if `docker info` doesn't report the `rootless` SecurityOption (rule #11). The installer itself refuses to run as root.
- **MUST** set `security_opt: [no-new-privileges:true]` on every compose service (rule #4).
- **MUST** start from `cap_drop: [ALL]` on every service; `cap_add` only the minimum the image empirically needs (rule #3). The e2e test inspects every container's `HostConfig.CapDrop` and fails if `ALL` is missing.
- **MUST** run with `read_only: true` plus explicit `tmpfs` overlays for paths the image writes (rule #8). Volumes for genuine persistence (`pgdata`, `caddy-data`, `caddy-config`) are allowed.
- **MUST NOT** ship tooling the runtime doesn't need. The eMCP image entrypoint is `node dist/...`; `npm`, `npx`, and `corepack` are stripped in the `runtime` stage of the Dockerfile (rule #8 + rule #13 — the bundled npm pulls in transitive deps that show up in CVE scans, e.g. CVE-2026-33671 in npm's `picomatch`). Any change that reintroduces `npm` or `npx` at runtime requires an explicit security review.
- **MUST** set `mem_limit`, `pids_limit`, `cpus`, and `ulimits.nofile` on every service (rule #7). Values live in compose.yaml and are tunable via `.env`.
- **MUST NOT** use `security_opt: seccomp=unconfined`, `apparmor=unconfined`, or `privileged: true` anywhere. `scripts/install.test.sh` enforces.
- **MUST** pin every base image by sha256 digest. Dependabot (`.github/dependabot.yml` `package-ecosystem: docker`) keeps the pin fresh.
- **MUST** sign released images with cosign keyless (rule #13). The release workflow's OIDC identity is the signing authority; consumers verify with the `cosign verify` incantation in the release notes.
- Postgres + Redis attach to a bridge network with `internal: true` — there is no egress from the data plane (rule #5).

**`EMCP_SEARXNG_SECRET` stays in `.env`, not in a docker secret.** The SearXNG secret salts session cookies and the bot limiter, both of which are irrelevant in this deployment (no user sessions, no limiter). The three secrets that DO protect security-relevant data (`postgres_password`, `redis_password`, `api_key_hmac_secret`) live under `secrets/` and ship via compose `secrets:` (rule #12).

## Rule 15: Code-execution sandbox (`python-execute` tool)

The `python-execute` MCP tool runs caller-supplied Python in a fresh, isolated container per invocation. Every property in this rule is enforced — `src/shared/sandbox/python-runner.ts` builds the argv with the flags below and `src/tools/python-execute.test.ts` verifies the security probes (network blocked, read-only fs, no host paths) against a real container. A reviewer must reject any change that weakens the list.

- **MUST run on the operator's rootless docker daemon.** The mcp-server container bind-mounts the rootless socket from `${EMCP_DOCKER_SOCKET}` onto `/var/run/docker.sock` (compose.yaml mcp-server service only — no other service touches it). The bundled docker CLI talks to that socket via `DOCKER_HOST=unix:///var/run/docker.sock`, spawning sandbox containers as siblings of mcp-server on the same daemon. The runtime is configurable (`EMCP_PYTHON_SANDBOX_RUNTIME=podman` is accepted for bare-metal installs that prefer it), but the dockerised compose deployment ships the docker CLI inside the eMCP image and not podman. **Threat-model trade-off**: socket access expands mcp-server's blast radius — RCE in mcp-server can spawn arbitrary containers on the rootless daemon, including ones that mount host paths. Under rootless docker that gets the attacker to operator-user privileges on the host, **not host root**. We accept this trade-off; the alternatives (running mcp-server bare-metal so it has direct daemon access, or running nested rootless podman inside mcp-server's container) either lose the rest of the compose deployment's hardening or require materially weakening mcp-server's own security posture (`seccomp=unconfined`, `cap_add SYS_ADMIN`, `read_only: false`). See Rule 14 #1's split rule for the carve-out's exact contract.
- **MUST pass user code via stdin.** The runner writes `code` to the spawned process's stdin and never to argv. The Python invocation inside the container is `python3 -u -`, which reads the program from stdin. Verifies via `ps -ef` on the host: only the harmless `python3 -u -` is visible.
- **MUST set `--network=none`.** No outbound traffic. Combined with the read-only rootfs, the only way for sandboxed code to side-channel out is via stdout / stderr, which the runner caps at 1 MiB each.
- **MUST set `--read-only`** on the rootfs and supply only a small `tmpfs` overlay at `/tmp` (`size=64m,mode=1777`). The overlay is per-invocation: it does not persist across runs and is not visible to other invocations. Tested by `python-execute.test.ts` "gives each invocation a fresh /tmp".
- **MUST set `--cap-drop ALL`, `--security-opt no-new-privileges`, and `--user 65534:65534`.** No capabilities, no privilege escalation, runs as `nobody`.
- **MUST set `--memory`, `--memory-swap` (equal), `--pids-limit`, `--cpus`** to bounded values. Defaults: 256 MiB memory, 64 PIDs, 1 CPU. A misbehaving script can't fork-bomb the host or starve other workloads.
- **MUST use a unique `--name` per invocation** (`sandbox-<uuidv4>`). The runner uses this name in the out-of-band `${runtime} kill` it issues on timeout, so kills target the right container even when invocations overlap.
- **MUST enforce wall-clock timeout from the Node parent.** The runner does NOT trust any in-container `timeout` command. It races the child's `close` event against `setTimeout(reject, timeoutMs)`. On timeout it `child.kill('SIGKILL')`s the local CLI **and** spawns `${runtime} kill --signal KILL <containerName>` (fire-and-forget). The original `${runtime} run` carries `--rm`, so the container is reaped within `POST_KILL_GRACE_MS` (2 s) of the deadline. Caveat: if the Node parent is SIGKILL'd externally **before** its own timeout fires, the runner never gets to issue either kill — the container persists until its script exits naturally or an operator runs `${runtime} kill`. Every `--network=none` / `--read-only` / `--cap-drop ALL` / memory / PID restriction still applies to the orphan, so it cannot exfiltrate, escalate, or fork-bomb the host. It just consumes its budget until the script ends.
- **MUST cap stdout and stderr** at 1 MiB each in the runner; oversized streams set `truncated: true`.
- **MUST surface every failure as `isError: true`, never throw.** Timeout, syntax error, runtime exception, runtime binary missing, image not built, oversized output — all return a structured tool result with the structured payload populated. Tested by every-failure-path tests in `python-execute.test.ts`.
- **MUST verify the rootless docker daemon at install time.** `scripts/preflight-rootless.sh::check_docker_daemon` already enforces this for the rest of the eMCP stack — `python-execute` rides on the same daemon and so the same check protects it. There is no separate runtime preflight to maintain.
- **MUST log only the size of `code`, never `code` itself.** The handler logs `{ code_bytes: Buffer.byteLength(code, 'utf8') }`. A test walks the logger's call records and asserts the user's code sentinel never appears in any log line.

**Image build + distribution.** `infra/python-sandbox/Dockerfile` is `python:3.12-slim` plus the scientific stack (numpy / pandas / scipy / sympy / matplotlib / scikit-learn) with `USER 65534:65534` and `WORKDIR /tmp`. The release workflow builds, pushes, and **cosign-keyless-signs** the image to `ghcr.io/banald/python-sandbox:vX.Y.Z` alongside the eMCP server image, with the same OIDC identity. Operators verify with the same `cosign verify --certificate-identity-regexp …` incantation in the release notes. `install.sh` `phase_pull_python_sandbox` runs `docker pull` against the operator's rootless daemon after the stack is healthy; on pull failure (air-gapped host or registry outage) it falls back to a local build via `bash scripts/build-python-sandbox.sh`, so a fresh install always ends with a usable image. The image is **never wired into `compose.yaml`** and never runs at the same trust level as `mcp-server` / `mcp-worker` — the `python-execute` runner is the only caller. If a future change wants to add packages or a different base image, that change must justify the threat-model implication.

**DNS rebinding caveat.** `--network=none` removes all networking, so DNS rebinding doesn't apply. If a future change ever loosens networking (e.g. allows a DNS resolver), `assertPublicHostname` and the egress proxy rules in Rule 13 must be re-evaluated for the sandbox surface.

## Security checklist (run before merging anything in security-adjacent paths)

- [ ] No `===` on credentials; `timingSafeEqual` used.
- [ ] HMAC pepper read from config, never hardcoded.
- [ ] No credentials in log output (review with `grep` if uncertain).
- [ ] Origin and Host validated.
- [ ] Inputs validated with Zod, with bounds.
- [ ] SQL parameterized.
- [ ] Rate limit applies to the new endpoint.
- [ ] Auth response uses correct HTTP and JSON-RPC codes.
- [ ] Tests cover blacklisted, deleted, missing key paths.
- [ ] Audit log entry produced.
- [ ] If new dep was added: user approved.
