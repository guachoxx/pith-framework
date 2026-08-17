# Benchmarks & performance reference

Load this when you need the head-to-head MCP vs API numbers, the parallelization rules, the pagination rules, the "what changed since X" pattern, or the instructions to re-run the bench.

## MCP vs API — Measured Comparison

Head-to-head benchmark run live (2026-05-22) on a working Business-plan workspace. Times are wallclock from the agent side and include any client/proxy overhead the agent would actually pay.

| Operation | MCP wallclock | API directa | Ratio | What it means in practice |
|---|---|---|---|---|
| Read small task (~10 KB JSON) | ~2 400 ms | 750 ms median (5 samples) | MCP **3.2×** slower | Use either; API faster but MCP fine for one-off lookup |
| Read large task (custom id `ABC-123`) (~136 KB JSON) | ~3 300 ms, **BLOCKED by runtime** (89 762 chars > token cap) | 1 350 ms median, **usable** | MCP unusable | API only — MCP response is dumped to a file, unreadable in-band |
| Read 14 pages of a Doc (~284 KB content total) | ~5 200 ms, **BLOCKED** (296 067 chars dumped to file) | 1 240 ms with `Get-PagesParallel`, **usable** | MCP unusable | API + parallel only — single MCP batch saturates the runtime |
| Universal search (free-text query over task and doc content) | ~9 850 ms, **finds a Doc page by content match** | ~4 100 ms for one page of tasks, **no full-text in task descriptions**; client-side name filter found 2 tasks but **no docs** | Different result sets | MCP is the **only** way to do full-text cross-type search (tasks + docs + chat + attachments) |
| Create comment (POST, single) | ~2 670 ms / comment | 270–470 ms / comment | MCP **6–10×** slower | API for batches; either for one-off |
| Idempotent POST comment (identical body, 2×) | 2 distinct ids returned | 2 distinct ids returned | Same risk | **Neither dedupes.** Pre-check or accept duplicates is required for both |
| Truncation on payloads >~50 k tokens | Yes — runtime returns "result exceeds maximum allowed tokens" and dumps to a file | No — the HTTP body is returned in full | API wins on completeness | This is the **operationally decisive** difference |

Notes on shape:

- MCP `clickup_get_task` returns `description` already as markdown (no separate `text_content` vs `markdown_description`). API returns both shapes explicitly. If you need both views, API is faster than parsing MCP's combined output.
- MCP `clickup_search` searches **task names + doc page content + chat + attachments**. The documented public API has no single endpoint that covers that breadth.

### Recommendation by Scenario

| Scenario | Use | Why |
|---|---|---|
| Single small lookup (one task, one page, one ID resolution by name) | MCP | Ergonomic; the 1–3 s extra latency is not material for a one-off |
| Anything that may exceed ~50 k tokens (large tasks, multi-page reads, audit dumps) | **API only** | MCP gets blocked by the runtime and dumps to a file — unusable in-band |
| Multi-object reads (≥ 3 pages, multiple subtasks, batch comments) | **API + parallel** | 4× faster than serial and avoids the saturation cliff of one big MCP batch |
| Universal / full-text / cross-type search | **MCP only** | The documented public API has no equivalent — verified live |
| Write operation where retry safety matters (must not produce duplicates) | Either + pre-check | Both fail identically: no dedupe on POST in MCP nor API. Burden is on the caller |
| Bulk writes (many status changes, many tags, many comments) | **API + parallel + rate-limit awareness** | Per-call MCP overhead (6–10×) makes batch operations prohibitively slow |
| Admin operations: views, webhooks, goals, templates, ACLs, audit logs | **API only** | Outside MCP's surface |
| Evidence / audit / reproducibility (raw JSON dump, checksum, diff) | **API only** | MCP responses are runtime-filtered and not byte-identical to the source |

### Headline conclusion

Use **MCP as a radar** — semantic search, ID resolution, ergonomic small operations. Use **API (via the helper) as the source of truth** for everything that has to be complete, fast at scale, or write-safe. The decisive empirical reason is **truncation**: any read whose response can plausibly exceed ~50 k tokens must go through the API or it returns nothing usable in band. Performance multipliers (3-10×) reinforce the same direction for batches and writes.

## Performance — Parallel Reads

Serial multi-page or multi-task reads are the single biggest avoidable cost in agent operations. Measured on a Doc with 14 pages (network EU→US): serial 5,371 ms, parallel with `ThrottleLimit=8` → 1,276 ms (4.21×). Use `Get-PagesParallel` from the helper. The same pattern applies to multi-task reads inside `Read-TaskComplete -ResolveSubtasks`.

Throttle guidance:

- 4–8 for general use on Business plan (100 req/min/token).
- 1 (sequential) when the workspace is on Free/Unlimited and you are inside an audit that already burned the budget.
- Up to 16 on Business Plus (1 000 req/min/token).

Never raise the throttle past 16 without monitoring `X-RateLimit-Remaining` per response.

## Pagination Rules

Do not assume first page means complete.

- Task comments: `GET /v2/task/{id}/comment` returns newest first; fetch older pages with `start` and `start_id` from the oldest comment in the current response. In workspaces where most history lives in Docs/pages, tasks rarely have many comments — measure before assuming you need deep pagination.
- v2 task lists: use `page`; list responses are limited, commonly 100 tasks per page. `last_page=true` marks the end.
- v3 Docs and Chat: use `cursor` / `next_cursor`.
- Time entries: constrain date ranges. Docs state a default recent range and a maximum 30-day range for date-window retrieval.

## What Changed Since X

The cheapest way to ask "what moved in the workspace recently" is `date_updated_gt=<epoch_ms>` on `/v2/team/{ws}/task`:

```powershell
$delta = Get-TasksChangedSince -DaysAgo 7 -IncludeClosed
# or: Get-TasksChangedSince -SinceEpochMs 1778600000000 -IncludeSubtasks
```

Verified live: the filter is honored end-to-end. Combine with `include_closed=true` for release audits, and `subtasks=true` to include sub-tasks as standalone entries (each one then carries a `parent` reference).

## Rate Limits and Plan Gates

Rate limits are per token and depend on the Workspace plan:

- Free Forever, Unlimited, Business: 100 requests/minute/token.
- Business Plus: 1,000 requests/minute/token.
- Enterprise: 10,000 requests/minute/token.

Response headers (verified live): `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`. Monitor `Remaining` during long parallel jobs; throttle down before hitting zero.

Public API is available on all ClickUp plans, but some endpoints and parameters are plan-gated. Enterprise-only areas include user and guest management. Some time-entry parameters have Business Plus / Enterprise unlimited behavior. Time estimates by user are Business Plan or above.

## How to re-verify when something changes

Run the bundled benchmark and compare against the saved baseline:

```powershell
pwsh ./scripts/bench_clickup.ps1 -JsonOut ./bench-$(Get-Date -Format yyyy-MM-dd).json
pwsh ./scripts/bench_clickup.ps1 -Baseline ./scripts/bench-baseline-2026-05-22.json
```

Numbers that drift more than 20 % from the baseline are flagged as `FASTER` / `SLOWER`. A baseline JSON from the initial run is shipped with the skill as `scripts/bench-baseline-2026-05-22.json`.
