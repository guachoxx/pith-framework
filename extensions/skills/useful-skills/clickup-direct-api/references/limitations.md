# Known limitations & untested areas

Honesty over confidence: this skill is grounded in empirical tests against a real workspace on 2026-05-22, but the test surface does not cover everything ClickUp exposes. Read this before relying on the skill in a new domain.

## Verified live

Tasks (CRUD, status, assignees, tags, comments, custom fields type `drop_down`), Docs/pages (discovery, content read/write, append/prepend, section replace, checklist toggle, attachments), `/team/{ws}/task` with filters, rate-limit headers, error codes (ITEM_013, ITEM_114, INPUT_004, PUBAPICOMMENT_003, EXTRA_AUTHZ_002, OAUTH_017, OAUTH_019, OAUTH_027), 405 responses on doc/page DELETE and doc PUT-rename, append/prepend zero-loss (byte-preserved prefix/suffix), section-replace verification (other-headings still present and ordered), MCP truncation cliff at ~50 k tokens, custom-ID auto-detection in `Read-TaskComplete`.

## Enumerated but not exercised against the live API

Treat the body shapes and behaviors of these areas as **documentation, not certified facts**. Run a probe before scripting them.

| Area | What's missing | Risk |
|---|---|---|
| Custom field types other than `drop_down` | `labels`, `date`, `number`, `checkbox`, `currency`, `email`, `phone`, `url`, `users`, `rating`, `progress`, `short_text`, `text`, `tasks_relationship`, `location`, `files`, `emoji`, `formula`. The `value` shape varies per type. | Wrong shape returns 400 with a generic message — no silent corruption observed but unverified |
| Time tracking (`/team/{ws}/time_entries/*`) | Endpoints enumerated, not run live | Some params are plan-gated (Business Plus / Enterprise) |
| Chat (channels, DMs, messages, replies, reactions) | v3 endpoints enumerated, not run live | Markdown shape in `content` not verified |
| Webhooks, ACLs, audit logs, views, goals, templates, user/guest/group management | Outside MCP surface; enumerated but not tested | Several are Enterprise-gated |
| Threaded comments / replies pagination | Endpoint documented; no task with deep threading in the test workspace | Pagination contract documented by ClickUp, not empirically confirmed here |
| Subtask shape under varied parent types (Release, Incidencia, Tarea técnica, etc.) | Only Release-type parent verified | Other types may carry additional fields |

## Assumptions baked into the helper

- **PowerShell**: PS7+ recommended (`-Parallel`, `-Form` for multipart). The helper detects `<7` and falls back to serial for reads, throws explicitly for attachments. Other functions work unchanged on PS5.1.
- **Plan tier**: measurements taken on Business plan (100 req/min). Free/Unlimited share that limit; Business Plus and Enterprise raise it 10× and 100×. Latencies in this document are EU→US; expect ±50 % depending on geography.
- **Workspace topology**: tests assumed a single authorized workspace. Multi-team accounts may need explicit `-WorkspaceId`.
- **Token type**: personal token (`pk_*`). OAuth tokens have a different `Authorization` shape (`Bearer ...`) — not exercised.

## Operational caveats

- **MCP latency** quoted in `references/benchmarks.md` is **wallclock from the agent side** (client + MCP proxy + ClickUp). Other agent runtimes or MCP server versions may move those numbers. The MCP truncation behavior is a property of the Claude Code runtime token cap, not of ClickUp's MCP server.
- **Undocumented write throttle on Doc pages**. Observed live 2026-05-22: `PUT /v3/.../pages/{id}` with `content_edit_mode=replace` on pages of ~30 KB+ markdown can return `403 EXTRA_AUTHZ_002 "Access denied"` with `invalid_permissions: ["edit_doc"]` or `["can_read"]` even with full permissions. The response is misleading — it is **not** an ACL issue. Characteristics: not correlated with `X-RateLimit-*` headers (those still show capacity), content-dependent (synthetic content of the same size succeeds where normalized real markdown fails), latency erratic (the same PUT can take 300 ms or 45 s), recovers after 30–60 s and/or an intervening read. The helper's snapshot-before-write keeps the page intact when this fires; retry the operation after a short wait. Do not interpret the 403 as a permission problem and start chasing ACLs.
- **Concurrency between agents**: nothing in the API gives ETag / If-Match semantics. Two agents editing the same page simultaneously can lose updates (last-write-wins). For multi-agent workflows, serialize writes via an external lock or by using one agent as the writer.
- **POST is not deduplicated** (comments, pages, tasks). Retry-safe agents must pre-check existence or accept duplicates and clean up.
- **Markdown round-trip is normalized**: byte-identical equality after a write is impossible; "zero-loss" in this skill always means semantic preservation (headings, lists, tables, code fences all survive — escapes and indentation are normalized).
- **DELETE doc and DELETE page do not exist** (405). The only way to truly remove a Doc page is via the ClickUp UI.
- **Snapshot dumps** under `%TEMP%/clickup-dumps/` are PII-bearing. Treat the directory as sensitive even though it's outside any repo.

## How to re-verify when something changes

Run the bundled benchmark and compare against the saved baseline:

```powershell
pwsh ./scripts/bench_clickup.ps1 -JsonOut ./bench-$(Get-Date -Format yyyy-MM-dd).json
pwsh ./scripts/bench_clickup.ps1 -Baseline ./scripts/bench-baseline-2026-05-22.json
```

Numbers that drift more than 20 % from the baseline are flagged as `FASTER` / `SLOWER`.
