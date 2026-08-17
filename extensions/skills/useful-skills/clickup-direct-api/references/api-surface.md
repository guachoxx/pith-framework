# API surface reference

Load this when you need to look up an endpoint, an MCP equivalent, or the v2 vs v3 split. The main `SKILL.md` carries the operational rules — this file is pure reference.

## Version Strategy

- v2 base: `https://api.clickup.com/api/v2`
- v3 base: `https://api.clickup.com/api/v3`

Use v2 for mature task/list/folder/space/comment/time/custom-field operations. Use v3 for Docs, Chat, new attachments, ACLs, and task home-list/time-estimate operations.

**Empirical v3 task endpoint**: `GET /api/v3/workspaces/{workspace_id}/tasks/{task_id}` works and returns the full markdown body, but **its shape is reduced** compared to v2 (no populated `status` text, no `assignees`, no fully-shaped `custom_fields`, no `comments_count`). Use it only when you specifically want the markdown and accept the missing metadata. For anything else, prefer v2 with `include_markdown_description=true`. Not present in the public v3 OpenAPI spec — treat as a useful fallback, not a stable documented contract; re-verify quarterly or when a 404 first appears.

## Discovery — `page_listing` is a Tree

The response of `GET /v3/workspaces/{ws}/docs/{doc}/page_listing` is **not a flat list**. Each top-level node may carry a `pages` array with sub-pages, which may themselves carry `pages`, recursively. Naively flattening with `Select-Object id,name` silently drops every sub-page.

`pageListing` (camelCase) also works as an empirical alias, but `page_listing` is what the v3 OpenAPI spec lists, so the helper uses it.

Verified live: a Doc with 7 visible top-level pages can hide another 7 sub-pages — a flat read returns 7, the correct read returns 14.

Use `Get-AllDocPages` from the helper. Equivalent inline:

```powershell
function _walk($nodes, $depth) {
  foreach ($n in $nodes) {
    [pscustomobject]@{ depth=$depth; id=$n.id; name=$n.name; parent=$n.parent_page_id }
    if ($n.pages) { _walk $n.pages ($depth + 1) }
  }
}
$tree = Invoke-ClickUpRest -Uri ".../docs/$docId/page_listing"
_walk $tree 0
```

`max_page_depth` does not affect the result; the tree always comes back fully nested in `pages`.

## Task Read Recipe

Use v2 first for documented complete task reads. Custom IDs work because `Read-TaskComplete` detects the `^[A-Za-z][A-Za-z0-9]*-\d+$` pattern and adds `custom_task_ids=true&team_id=<workspace>` automatically:

```powershell
. ./scripts/clickup_helpers.ps1
$task = Read-TaskComplete -TaskId 'ABC-123' -ResolveSubtasks    # custom id, auto-resolved
$task = Read-TaskComplete -TaskId '<task_id>' -ResolveSubtasks  # internal id, same result
```

Low-level equivalent (with the explicit query params for custom-ID lookups):

```powershell
$uri = "https://api.clickup.com/api/v2/task/$taskId`?include_subtasks=true&include_markdown_description=true&custom_task_ids=true&team_id=$workspaceId"
$task = Invoke-ClickUpRest -Uri $uri
```

**Important — subtask shape**: `include_subtasks=true` returns only metadata of subtasks (id, name, status, assignees, custom_fields, checklists, dates). It **does not** return `description`, `markdown_description`, or `text_content`. For a real exhaustive read iterate `task.subtasks[*].id` and fetch each one individually — that is what `Read-TaskComplete -ResolveSubtasks` does in parallel.

If you specifically need the markdown shape of the v3 task endpoint:

```powershell
$uri = "https://api.clickup.com/api/v3/workspaces/$workspaceId/tasks/$taskId"
$raw = Invoke-ClickUpRest -Uri $uri
$raw.data.description     # full markdown
```

## Content Format — `text/md` vs `text/plain`

`GET /v3/workspaces/{ws}/docs/{doc}/pages/{page}` accepts `content_format` of **`text/md` or `text/plain` only**. Passing `text/html` returns `400 "content_format must be one of the following values: text/md, text/plain"`.

`text/plain` is **not a free downsize**:

- Loses headings, bold, italics, code fences.
- **Destroys markdown tables** — they come back as narrative text, not as `|` rows.
- Measured drop: 16,721 chars (md) → 10,579 chars (plain), 37 % content loss on a real page with tables.

Default to `text/md`. Use `text/plain` only when consuming the page as flat NLP input where structure does not matter.

## Selective Fields

v2 task does **not** support arbitrary field projection: a `?fields=name,status` query string is ignored and the full ~40-field response is returned. The only meaningful payload toggle is `include_markdown_description=false`, which drops the markdown body (~15 % byte saving when only metadata is needed). For payload reduction beyond that, the only option is post-fetch selection client-side. Do not promise the agent a projection that the API does not honor.

## Total Public API Surface

Documented v2/v3 areas covered by direct API (`Invoke-ClickUpRest` works against all of them):

| Domain | Primary version | Notes |
|---|---|---|
| Auth / current user | v2 | OAuth token exchange, authorized user. |
| Workspaces / Spaces / Folders / Lists | v2 | Full CRUD + template-based creation. |
| Tasks / subtasks | v2 + empirical v3 read | See Task Read Recipe; subtask shape is metadata-only. |
| Task checklists / relationships | v2 | Links, dependencies, multi-list, custom item types. |
| Comments | v2 + v3 subtype metadata | Pagination via `start`/`start_id`. |
| Custom fields / Tags | v2 | List/folder/space/workspace discovery + per-task set/remove. |
| Attachments | v2 + v3 | v3 preferred for entity-attachment endpoint. |
| Time tracking + time-in-status | v2 | Requires ClickApps for time-in-status. |
| Members / Users / Guests / Groups / Roles | v2 | Some endpoints Enterprise-gated. |
| Shared hierarchy | v2 | Shared tasks, lists, folders. |
| Views / Goals / Templates / Webhooks | v2 | Outside MCP — direct API is the only path. |
| Docs / pages | v3 | See Discovery and Content Format. |
| Chat (channels, DMs, replies, reactions) | v3 | Cursor pagination. |
| ACLs / privacy | v3 | Outside MCP. |
| Audit logs | v3 | Enterprise / owner-gated. |
| Task move (home list) / time estimates by user | v3 | Business Plan or above for estimates by user. |

This is "total" for the documented public specs as of 2026-05-22. It is not total for private ClickUp product internals.

## MCP Equivalence Matrix (Condensed)

| MCP capability | Direct API replacement | Notes |
|---|---|---|
| Universal workspace search (tasks/docs/chat/attachments/whiteboards/forms) | No single endpoint | Compose narrower searches (`/team/{ws}/task`, `/docs`) or stay on MCP. |
| Get/Create/Update/Delete task | `/v2/task/...` | Use `Read-TaskComplete` and the write shapes in `references/write-patterns.md`. |
| Bulk create/update tasks | No documented bulk endpoint | Implement controlled loops in helper; use MCP for orchestrated bulk if safer. |
| Get task with full markdown | `GET /v2/task/{id}?include_markdown_description=true` | Or v3 empirical (reduced shape). |
| List Doc pages | `GET /v3/.../page_listing` (tree, recurse!) | See Discovery. |
| Get Doc page content | `GET /v3/.../pages/{id}?content_format=text/md` | `text/html` is rejected; `text/plain` loses tables. |
| Workspace task delta | `GET /v2/team/{ws}/task?date_updated_gt=...` | `Get-TasksChangedSince` wraps this. |
| Privacy / ACLs / audit logs / webhooks / views / goals / templates | v2/v3 only | MCP does not expose; direct API exceeds MCP here. |
| Dashboards / whiteboards / forms global search | Not documented in v2/v3 | Stay on MCP. |

## Endpoint Index (Headline Routes)

Use this as the first lookup; consult OpenAPI specs for parameters.

- **Workspaces/Spaces/Folders/Lists**: `/v2/team`, `/v2/team/{ws}/space`, `/v2/space/{id}`, `/v2/space/{id}/folder`, `/v2/folder/{id}`, `/v2/folder/{id}/list`, `/v2/space/{id}/list`, `/v2/list/{id}`.
- **Tasks**: `POST /v2/list/{id}/task`, `GET/PUT/DELETE /v2/task/{id}`, `GET /v2/list/{id}/task`, `GET /v2/team/{ws}/task`, `POST /v2/task/{id}/merge`.
- **Comments / fields / tags / attachments**: `/v2/task/{id}/comment`, `/v2/comment/{id}/reply`, `/v2/task/{id}/field/{fid}`, `/v2/space/{id}/tag`, `/v2/task/{id}/tag/{name}`, `/v2/task/{id}/attachment`.
- **Time tracking**: `/v2/team/{ws}/time_entries`, `/current`, `/start`, `/stop`, `/{timer_id}`.
- **Views / goals / templates / webhooks / users / guests / groups / roles**: `/v2/view/...`, `/v2/team/{ws}/goal`, `/v2/team/{ws}/folder_template`, `/v2/team/{ws}/webhook`, `/v2/team/{ws}/user`, etc.
- **Docs v3**: `/v3/workspaces/{ws}/docs`, `/docs/{id}/page_listing`, `/docs/{id}/pages`, `/docs/{id}/pages/{pid}`.
- **Chat v3**: `/v3/workspaces/{ws}/chat/channels`, `.../messages`, `.../replies`, `.../reactions`.
- **ACLs / audit logs / task v3 move / time estimates by user**: `PATCH /v3/.../acls`, `POST /v3/.../auditlogs`, `PUT /v3/.../tasks/{id}/home_list/{lid}`, `PUT/PATCH /v3/.../tasks/{id}/time_estimates_by_user`.

## Official Specs Inventory

- v2 OpenAPI: 137 operations across 25 groups (Attachments, Auth, Comments, Custom Fields, Custom Task Types, Folders, Goals, Guests, Lists, Members, Roles, Shared Hierarchy, Spaces, Tags, Task Checklists, Task Relationships, Tasks, Templates, Time Tracking, Time Tracking Legacy, User Groups, Users, Views, Webhooks, Workspaces).
- v3 OpenAPI: 35 operations (ACLs/privacy, Attachments, Audit Logs, Chat, Comments/Chat subtype metadata, Docs/pages, task move, task time estimates by user).
- Re-fetched and validated: 2026-05-22.
