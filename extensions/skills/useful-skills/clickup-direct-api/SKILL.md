---
name: clickup-direct-api
description: Use this skill for any non-trivial ClickUp operation — editing Doc pages with significant existing content (append, prepend, section-replace without losing the rest), reading large tasks or docs whose response may exceed ~50 k tokens (MCP truncates and dumps the response to a file — go through the API helper instead), paginating workspace task lists or comment threads, looking up tasks by custom ID (e.g. `PROJ-NNN`), asking "what changed since X" via `date_updated_gt`, uploading file attachments, toggling markdown checkbox items, or doing parallel multi-object reads. Default model — MCP for discovery, semantic search, ID resolution, and small low-risk operations; direct ClickUp Public API via the bundled PowerShell helper for exhaustive reads, evidence, snapshot-protected writes, and full v2/v3 endpoint coverage (tasks, docs/pages, comments, custom fields, tags, attachments, time tracking, webhooks, views, goals, templates, ACLs, audit logs).
metadata:
  short-description: Hybrid ClickUp toolkit — MCP for discovery, PowerShell API helper for large reads, paginated lists, surgical page edits with zero-loss snapshots, custom-ID lookups, and bulk operations.
---

# ClickUp Direct API

Last verified end-to-end against the live API: **2026-05-22**.

This file is the operational core of the skill — Quickstart, decision rules, surgical-edit invariants, error handling. Anything that is pure reference lives in `./references/` and should only be loaded when needed.

## Quickstart (30 seconds)

```powershell
# 1. Provide the token ONCE, without it ever appearing on screen or in shell history.
#    Read-Host -AsSecureString hides input; the SecureString is unwrapped just long
#    enough to write the token to .local/ and then garbage-collected. (PS7+ required
#    for -AsPlainText; PS5.1 users can write the file directly with their preferred
#    secret-management tool, or set the env var via System Properties.)
New-Item -ItemType Directory -Force -Path ./.local | Out-Null
Read-Host 'ClickUp token (hidden input)' -AsSecureString |
    ConvertFrom-SecureString -AsPlainText |
    Set-Content -Path ./.local/clickup_token.local -NoNewline

# 2. Dot-source the helper. Every function below is now available.
. ./scripts/clickup_helpers.ps1

# 3a. Read a task with its full markdown body. Custom IDs (e.g. PROJ-123) are
#     auto-detected and resolved with custom_task_ids=true&team_id=<workspace>.
#     Internal IDs work too.
$task = Read-TaskComplete -TaskId 'PROJ-123' -ResolveSubtasks

# 3b. Read every page of a Doc concurrently (4× faster than serial on 14 pages):
$pages  = Get-AllDocPages   -DocId '<doc-id>'
$bodies = Get-PagesParallel -DocId '<doc-id>' -PageIds $pages.id

# 3c. Add a line to a CHANGELOG page WITHOUT rewriting the whole page (~133 bytes on the wire):
Add-ClickUpPageContent -DocId $docId -PageId $changelogPageId `
    -Content "`n- $(Get-Date -Format yyyy-MM-dd): Fixed transfer search.`n" -Mode append

# 3d. What changed in the workspace in the last week?
Get-TasksChangedSince -DaysAgo 7 -IncludeClosed
```

When a task or doc is large enough that the runtime might truncate it (~50 k tokens), do **not** read it through MCP — go directly through the helper. The truncation cliff is the single biggest reason this skill exists.

> **Never put the literal token in the command line.** Patterns like `$env:CLICKUP_API_KEY = 'pk_...'` leak the token to shell history, transcripts, and any logging that captures commands. The `Read-Host -AsSecureString` snippet above is the only setup pattern that does **not** expose the secret on screen or in history.

## Skill Layout

Self-contained and portable. Copy the directory anywhere; nothing in it points to any external project.

```
clickup-direct-api/
├── SKILL.md                                (this file — operational core)
├── .gitignore                              (protects .local, dumps, OS noise)
├── references/
│   ├── api-surface.md                      (endpoints, version split, content_format, MCP equivalence)
│   ├── write-patterns.md                   (body shapes, silent failures, write latencies)
│   ├── benchmarks.md                       (MCP vs API measurements, throttle guide, pagination)
│   └── limitations.md                      (assumptions, untested areas, operational caveats)
└── scripts/
    ├── clickup_helpers.ps1                 (15 helper functions, dot-source it)
    ├── bench_clickup.ps1                   (reproducible benchmark, read-only)
    └── bench-baseline-2026-05-22.json      (baseline for regression comparison)
```

Optional per-install, gitignored:

```
.local/clickup_token.local      # fallback token file when no env var is set
%TEMP%/clickup-dumps/           # snapshot JSONs and audit dumps (auto-purgeable)
```

## Configuration

The helper resolves configuration with this priority:

| Setting | Order |
|---|---|
| Token | `$env:CLICKUP_API_KEY` → `<skill_dir>/.local/clickup_token.local` → throw |
| Workspace ID | function param `-WorkspaceId` → `$env:CLICKUP_WORKSPACE_ID` → first authorized team |
| Temp dumps directory | function param `-Path` → `$env:CLICKUP_TEMP_DIR` → `%TEMP%/clickup-dumps/` |

## Core Finding

Use **MCP as a radar** (search, ID resolution, ergonomic small operations). Use **direct API via the helper as source of truth** (large reads, evidence, parallel multi-object reads, surgical writes with safety net). Strict 1:1 equivalence is impossible because MCP exposes a universal cross-type search the documented public API does not have. Mix the two; do not pick one.

The decisive empirical reason for the split is **truncation**: any read whose response can plausibly exceed ~50 k tokens must go through the API or it returns nothing usable in band. Performance multipliers (3-10× on most operations) reinforce the same direction for batches and writes.

Numbers and the operation-by-operation MCP-vs-API table live in [`references/benchmarks.md`](references/benchmarks.md).

## Companion Script — `./scripts/clickup_helpers.ps1`

Dot-source it before doing any non-trivial API work; it solves problems that bare `Invoke-RestMethod` does not:

| Function | Purpose | Solves |
|---|---|---|
| `Get-ClickUpHeaders` | Resolves the token (env var → local file → throw) and returns headers | Token must be re-injected every shell call in ephemeral agents |
| `Invoke-ClickUpRest` | GET/PUT/POST/DELETE wrapper with 429/5xx retry, backoff, 30 s timeout | Naked calls fail silently on transient errors |
| `Get-AllDocPages` | Recursive walker of `/docs/{doc}/page_listing` | Response is a tree — `Select-Object id,name` drops sub-pages |
| `Get-PagesParallel` | Concurrent fetch of N pages with `ThrottleLimit` | Serial reads are ~4× slower (measured 5.3 s → 1.3 s for 14 pages) |
| `Read-TaskComplete` | Task + markdown + optional per-subtask resolution; **auto-detects custom IDs** | `include_subtasks=true` only returns subtask metadata; custom IDs need extra query params |
| `Get-TasksChangedSince` | Workspace delta using `date_updated_gt` with pagination | "What changed since X" pattern is not obvious from endpoint enumeration |
| `Clear-ClickUpTempDumps` | Purge raw JSON dumps older than N days | The dump directory grows without bound otherwise |
| `New-ClickUpPageSnapshot` | Dump current page state to temp dir for backup before any edit | Mandatory before any non-trivial write |
| `Add-ClickUpPageContent` | Native append / prepend with verified zero-loss | Adds without touching existing content — cheapest surgical edit |
| `Set-ClickUpPageSection` | Replace the body of a section delimited by a markdown heading | Lets you update one section without rewriting the whole page |
| `Add-ClickUpPageAfterHeading` | Insert content right under a specific heading | Surgical insert for log-style entries |
| `Set-ClickUpPageContent` | Full replace with min-size guard (refuses dangerous shrinks unless `-Force`) | Stops accidental truncation by a bad merge |
| `Restore-ClickUpPageFromSnapshot` | Restore a page from a JSON snapshot written earlier | Emergency rollback when verification failed |
| `Add-ClickUpTaskAttachment` | Upload a file as task attachment via multipart (PS7+) | Documented but not obvious — multipart field name is `attachment`, not `file` |
| `Update-ClickUpPageChecklist` | Toggle a single `- [ ] item` to `- [x]` (or vice-versa) by item text | Frequent micro-edit; snapshot + ambiguity check + idempotent no-op |

Use the helper first. Drop to raw `Invoke-RestMethod` only when you need an endpoint the helper does not cover.

## Operating Model for Agents

Rule of thumb: **MCP to navigate; API (via helper) to certify.**

| Situation | Use | Reason |
|---|---|---|
| Search globally without knowing object type or location | MCP | Public API has no documented universal workspace search equivalent. |
| Resolve names to IDs: tasks, people, Docs, Lists, locations | MCP first | Faster and more semantic; cache resolved IDs locally for API calls. |
| Simple comment, simple tag, small task creation, simple time entry | MCP | Low-risk and ergonomic. |
| Read a large task, release task, audit task, or long description | API (`Read-TaskComplete`) | MCP can truncate; runtimes may even block the response. |
| Read all pages of a Doc | API (`Get-AllDocPages` + `Get-PagesParallel`) | Discovery is a tree; serial reads are slow. |
| Revalidate artifacts, tests, release evidence, or acceptance status | API | Needs raw, complete, reproducible evidence. |
| Read all comments, chat messages, or time entries | API | Pagination must be explicit and complete. |
| Update long task descriptions or Docs/pages | API | Read-full, merge locally, replace, re-read, compare. |
| Work with views, webhooks, goals, templates, ACLs, audit logs | API | These are outside or beyond the installed MCP surface. |
| Need ClickUp product global search over tasks/docs/chat/attachments/etc. | MCP | MCP exceeds documented Public API search breadth. |
| Determine what changed in the workspace since X | API (`Get-TasksChangedSince`) | `date_updated_gt` filter, paginated. |

Default agent workflow:

1. **Locate** with MCP: search/resolution/hierarchy tools to find candidate objects and internal IDs.
2. **Hydrate** with API via the helper: read the target object directly with markdown and pagination enabled.
3. **Decide from complete data**: if truncation, missing pages, or pagination gaps are possible, keep fetching.
4. **Act with the safest channel**: MCP for low-risk simple operations; API for long-content writes, evidence, admin/reporting, or exact endpoint semantics.
5. **Verify with API when the outcome matters**: re-read the object and compare expected markers, lengths, statuses, or counts.

Failure policy:

- If MCP and API disagree, trust API for content completeness and raw object state, but use MCP/search to investigate identity or location mismatches.
- If neither MCP nor documented API exposes the needed product feature, state the gap explicitly and do not infer hidden endpoints unless empirically tested and labeled as such.
- If a response may be truncated, do not summarize it as complete.

## Authentication

Personal tokens are sent as `Authorization: {personal_token}`. OAuth calls use `Authorization: Bearer {access_token}`. In API v2 terminology, `team_id` means Workspace ID.

Sending a personal token with `Authorization: Bearer ...` returns `401 OAUTH_019 "Oauth token not found"` (verified live). Do not use `Bearer` for personal tokens.

**Env-var caveat for ephemeral shells**: Claude Code and similar agents spawn a fresh shell per tool call, so `$token = $env:CLICKUP_API_KEY` set in one call is gone in the next. Either set the env var in each call, or — better — dot-source the helper which resolves the token every time via `Get-ClickUpToken`:

```powershell
. ./scripts/clickup_helpers.ps1
$headers = Get-ClickUpHeaders   # implicit per-call resolution
```

Never hard-code, log, or persist tokens. Raw JSON dumps must never include request headers.

## Surgical Page Edits — Zero-Loss Invariant

The most frequent and most dangerous write pattern in agent operations: editing Doc pages that already contain a lot of content. Doing it naively — read the whole page through MCP, edit locally, write the whole page back — is slow, wastes tokens, and risks corrupting the page if the read was truncated or the merge introduced a typo. The helpers provide a safer, cheaper alternative.

**Invariant (must hold for every page write the agent performs):**

> The agent **must not lose semantic content** that existed before the edit unless the user explicitly asks for that removal.

ClickUp normalizes markdown on write (escapes `_` in headings, converts `-` bullets to `*`, shortens table separators, adjusts indentation). Byte-identical round-trips are **impossible**, so "zero-loss" is defined as **semantic preservation**: every heading, table, list, code fence, paragraph, and link present before must still be present after, except where the edit explicitly modifies them.

The helpers enforce this in four ways:

1. **Automatic snapshot before every write.** `New-ClickUpPageSnapshot` is invoked by all edit helpers. It dumps the full page JSON to `%TEMP%/clickup-dumps/page-{pageId}-{epoch}.json` *before* the PUT. If anything goes wrong, `Restore-ClickUpPageFromSnapshot` rewinds.
2. **Native append/prepend preferred when possible.** `Add-ClickUpPageContent -Mode append|prepend` uses `content_edit_mode=append/prepend` server-side. The existing content is byte-preserved as prefix/suffix; only the new chunk goes through normalization. **Token cost is the size of the new chunk, not the whole page.**
3. **Section-level edits validate other-headings.** `Set-ClickUpPageSection` and `Add-ClickUpPageAfterHeading` re-read the page after the write and verify that every heading that existed *outside* the edited section is still present and in the same relative order. If any of them is missing, the helper throws and the snapshot is preserved.
4. **Refusing dangerous shrinks.** `Set-ClickUpPageContent` will refuse a full replace whose new content is below 50 % of the previous length, unless `-Force` is passed.

### Decision table — which helper to use

| What you need to do | Helper | Token cost | Risk profile |
|---|---|---|---|
| Add a new entry to the end of a changelog/log page | `Add-ClickUpPageContent -Mode append` | Just the chunk | Lowest — server never touches old content |
| Insert a summary or banner at the top | `Add-ClickUpPageContent -Mode prepend` | Just the chunk | Lowest |
| Replace one section's body, keep the rest | `Set-ClickUpPageSection -HeadingTitle ...` | Whole page rewrite, but locally constructed | Verified by other-headings check |
| Add a log entry directly under a specific section heading | `Add-ClickUpPageAfterHeading -HeadingTitle ...` | Whole page rewrite | Verified by length growth |
| Regenerate a page from scratch (CURRENT_STATUS, summary) | `Set-ClickUpPageContent -NewContent ... -MinRetainedChars N` | Whole page | Guarded by min-size threshold |
| Roll back after a failed edit | `Restore-ClickUpPageFromSnapshot -SnapshotPath ...` | Whole page | Restores from the last snapshot |
| Toggle a markdown checkbox by item text | `Update-ClickUpPageChecklist -ItemText ...` | Whole page | Snapshot + ambiguity check + no-op on already-target |

Measured live on a real 36 222-char `TECHNICAL_ANALYSIS` page: native append sends **133 bytes**, MCP full-replace would send ~48 000 bytes — **~270× cheaper**. For mid-document edits the byte count is the same as a full replace, but the helper still wins on safety: snapshot, verification of the other headings, automatic refusal on ambiguous or missing anchors.

### Example flows

```powershell
. ./scripts/clickup_helpers.ps1

# Pattern A — append an entry to a CHANGELOG page (the cheapest, safest case)
Add-ClickUpPageContent -DocId $docId -PageId $pageId `
    -Content "`n- $(Get-Date -Format yyyy-MM-dd): Fixed transfer search by coords.`n" `
    -Mode append

# Pattern B — update the body of CURRENT_STATUS while keeping CHANGELOG, TESTING, etc. intact
Set-ClickUpPageSection -DocId $docId -PageId $pageId `
    -HeadingTitle 'CURRENT_STATUS' -HeadingLevel 2 `
    -NewSectionBody @'

**Last updated**: 2026-05-22
**Next step**: Run the regression suite on PRO.
**Done when**: All Roma searches return ≥ 1 product.
'@

# Pattern C — insert a row directly under "## Next Steps"
Add-ClickUpPageAfterHeading -DocId $docId -PageId $pageId `
    -HeadingTitle 'Next Steps' -HeadingLevel 2 `
    -Content '- [ ] Validar el shape de assignees con add/rem en write_patterns.'

# Pattern D — toggle a checklist item
Update-ClickUpPageChecklist -DocId $docId -PageId $pageId `
    -ItemText 'Validar el shape de assignees con add/rem en write_patterns.' -Target checked

# Pattern E — emergency rollback if a verification throws
# (the helpers tell you the snapshot path in the exception message)
Restore-ClickUpPageFromSnapshot `
    -SnapshotPath 'C:\Users\me\AppData\Local\Temp\clickup-dumps\page-<doc_id>-<page_id>-1779467886599.json'
```

### What still requires human attention

- **Ambiguous headings**: if a page has two `## Section B` at the same level, `Set-ClickUpPageSection` throws. The agent must rename one or use a more specific anchor.
- **Headings inside fenced code blocks** are correctly ignored by the helpers (they track `\`\`\`` fences). If you put a heading inside a fenced block on purpose to anchor an edit, it will not be found — extract that content and use a real heading instead.
- **Tables, lists and code fences are normalized by ClickUp on write**. The new section body you supply must be valid markdown; the resulting render is what the user sees.

For non-page writes (status, assignees, tags, comments, custom fields, attachments) see [`references/write-patterns.md`](references/write-patterns.md) — it has the exact body shapes verified live.

## Truncation Diagnostics

MCP task reads can truncate large payloads, and some agent runtimes (Claude Code) refuse to surface responses past ~50 k tokens and redirect them to a file. Do not make final conclusions from a suspicious MCP response.

Trigger direct API fallback when any of these appear:

- Literal markers such as `tokens truncated`.
- A long task suddenly jumps from description content into metadata.
- Expected sections, task IDs, artifact names, or checklist markers are missing.
- MCP `clickup_get_task(detail_level='detailed')` auto-switches or summarizes because the response is too large.
- The work is audit-like: release validation, artifact index, test evidence, compliance, or user explicitly says "exhaustive".
- The runtime returns `result exceeds maximum allowed tokens` and dumps to a file.

Verified live: a task with 35 071 chars of markdown returned 89 038 chars total via MCP and the Claude Code runtime blocked the response. v2 with `include_markdown_description=true` returned it cleanly. Use `Read-TaskComplete` as the default for any task that may be long.

## Error Handling

The helper's `Invoke-ClickUpRest` already implements the recommended policy. The contract for agents using it directly or imitating it:

- **429**: read `X-RateLimit-Reset` (Unix seconds), sleep until that moment, retry. Max 3 retries.
- **5xx**: retry with exponential backoff (1 s → 2 s → 4 s) **only for idempotent methods** (GET, PUT with full body, DELETE). Never auto-retry POST without a dedupe strategy.
- **Timeout**: 30 s default. Reads of 90 KB+ payloads may approach this; raise to 60 s for known-large objects.
- **Idempotency on POST**: ClickUp does not document an `Idempotency-Key` header and does not dedupe identical payloads. Confirmed live for both comments and pages.
- **405 method not allowed**: the operation is not supported by the documented public API (e.g. `DELETE` of doc or page, `PUT` to rename a doc). Do not retry — choose an alternative.
- **401 OAUTH_019** on consecutive calls: assume token expired or wrong, do not retry — fail fast and prompt for rotation.
- **400 with `content_format`**: only `text/md` or `text/plain` are accepted on Doc page reads/writes.
- **403 EXTRA_AUTHZ_002 on large Doc-page PUTs**: a misleading error, **not** an ACL issue. Undocumented write throttle — wait 30-60 s and retry. See operational caveats in [`references/limitations.md`](references/limitations.md).
- **Silent success on bad shape**: some malformed writes return `200 OK` without doing anything. Always do a read-after-write check on writes that matter.

Observed error codes worth recognizing:

| Code | Status | Meaning | Trigger |
|---|---|---|---|
| `ITEM_013` | 400 | Task not found, deleted | GET/PUT/DELETE on a missing or deleted task id |
| `ITEM_114` | 400 | Status does not exist | PUT task with a `status` not in the list's schema |
| `INPUT_004` | 400 | Task ID invalid | Malformed or non-existent internal task id |
| `PUBAPICOMMENT_003` | 400 | Comment is required | POST comment without `comment_text` |
| `EXTRA_AUTHZ_002` | 403 | Access denied — see operational caveats | Wrong `parent.type` for doc creation OR undocumented write throttle |
| `OAUTH_017` | 400 | Authorization header required | Missing `Authorization` header |
| `OAUTH_019` | 401 | Oauth token not found | `Bearer` prefix on a personal token, or token expired |
| `OAUTH_027` | 403 | Team not authorized | `/v2/task/{customId}` without `custom_task_ids=true&team_id=...`. The helper handles this automatically |

## Hygiene — Temp JSON Dumps

When persisting raw JSON for validation or audit work:

- Default location: `$env:CLICKUP_TEMP_DIR` if set, else `%TEMP%/clickup-dumps/` (cross-platform via `[System.IO.Path]::GetTempPath()`).
- **Treat as sensitive** — files contain emails, internal IDs, descriptions, attachment URLs. Even when written to a temp directory, do not share or commit them.
- Naming: `{kind}-{id}-{epoch_ms}.json` (e.g. `task-<task_id>-1779457524587.json`) — avoids collisions across sessions.
- Never persist request headers, tokens, or auth artifacts inside the JSON dumps.
- TTL: 7 days by default. Run `Clear-ClickUpTempDumps -DaysOld 7` periodically.

## When to load each reference

| If you are about to… | Load |
|---|---|
| Look up an endpoint, an MCP equivalent, or v2/v3 split | [`references/api-surface.md`](references/api-surface.md) |
| Write a status, assignee, comment, custom field, attachment, or any non-page mutation | [`references/write-patterns.md`](references/write-patterns.md) |
| Quote a benchmark number, pick a throttle, paginate, or re-run the bench | [`references/benchmarks.md`](references/benchmarks.md) |
| Reason about what's untested, what assumptions hold, or troubleshoot the 403 throttle | [`references/limitations.md`](references/limitations.md) |

The references load on demand; they do not need to be in context for a typical agent task.

## Sources

- ClickUp OpenAPI page: `https://developer.clickup.com/docs/open-api-spec`
- v2 raw spec: `https://developer.clickup.com/openapi/clickup-api-v2-reference.json`
- v3 raw spec: `https://developer.clickup.com/openapi/ClickUp_PUBLIC_API_V3.yaml`
- LLM index: `https://developer.clickup.com/llms.txt`
- MCP supported tools: `https://developer.clickup.com/docs/mcp-tools`
- Authentication: `https://developer.clickup.com/docs/authentication`
- Rate limits: `https://developer.clickup.com/docs/rate-limits`
- API availability by plan: `https://developer.clickup.com/docs/apis-available-by-plan`
- v2/v3 terminology: `https://developer.clickup.com/docs/general-v2-v3-api`
- Docs API limitations: `https://developer.clickup.com/docs/docsimportexportlimitations`
- Get Task reference: `https://developer.clickup.com/reference/gettask`
