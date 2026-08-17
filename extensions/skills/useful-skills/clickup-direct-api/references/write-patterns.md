# Write patterns reference

Load this when you need to write something other than a Doc page edit (which lives in `SKILL.md` under "Surgical Page Edits"). All shapes here were verified live (2026-05-22) against a sandbox doc and task in the working ClickUp workspace.

For task descriptions and Docs pages the safety pattern is always:

1. Read the full current object via direct API.
2. Verify it is not truncated.
3. Apply the local edit.
4. Replace with the full merged content unless the requested operation is intentionally append/prepend.
5. Re-read and compare length/markers.

Do not append to a ClickUp Doc or task description based only on MCP output if the object may be long.

## Concrete body shapes

```powershell
# 1. Change task status — VALUES ARE PER-LIST. A status valid in one list will return
#    400 'Status does not exist' (ECODE ITEM_114) in another. Verify with the list's
#    schema (GET /v2/list/{id}) before assuming. For example, the Project Index list
#    uses 'in_progress' (underscore); a Release list may use 'in progress' (space).
Invoke-ClickUpRest -Method PUT -Uri "https://api.clickup.com/api/v2/task/$id" -Body @{ status = 'in_progress' }

# 2. Assign / unassign users — the {add, rem} object shape is MANDATORY.
#    Passing a flat array (assignees = @($userId)) returns 200 OK but does nothing.
#    This is a silent failure — see "Write Limitations & Silent Failures".
Invoke-ClickUpRest -Method PUT -Uri "https://api.clickup.com/api/v2/task/$id" -Body @{ assignees = @{ add = @($userId); rem = @() } }

# 3. Add / remove tag (no body)
Invoke-ClickUpRest -Method POST   -Uri "https://api.clickup.com/api/v2/task/$id/tag/$tagName"
Invoke-ClickUpRest -Method DELETE -Uri "https://api.clickup.com/api/v2/task/$id/tag/$tagName"

# 4. Create comment — POST is NOT deduplicated. Two identical posts produce two comments.
Invoke-ClickUpRest -Method POST -Uri "https://api.clickup.com/api/v2/task/$id/comment" -Body @{ comment_text = '...'; notify_all = $false }

# 5. Set custom field value — shape depends on field type:
#      drop_down: orderindex (int) OR option id (uuid) both accepted; read-back returns orderindex
#      labels:    array of option ids
#      string/number: scalar value
Invoke-ClickUpRest -Method POST   -Uri "https://api.clickup.com/api/v2/task/$id/field/$fieldId" -Body @{ value = 0 }
Invoke-ClickUpRest -Method DELETE -Uri "https://api.clickup.com/api/v2/task/$id/field/$fieldId"

# 6. Create a Doc. parent.type values verified: 5 = Folder.
#    create_page=true generates a page with EMPTY name (''). If you want a named first
#    page, use create_page=false and POST a page explicitly.
Invoke-ClickUpRest -Method POST -Uri "https://api.clickup.com/api/v3/workspaces/$ws/docs" -Body @{
    name        = 'My Doc'
    parent      = @{ id = $folderId; type = 5 }    # 5 = Folder
    visibility  = 'PRIVATE'
    create_page = $false
}

# 7. Create page in Doc — POST is NOT deduplicated either: two POSTs with the same
#    name + parent_page_id produce two pages with different ids.
Invoke-ClickUpRest -Method POST -Uri "https://api.clickup.com/api/v3/workspaces/$ws/docs/$docId/pages" -Body @{
    name             = 'My Page'
    parent_page_id   = $null         # null = top-level
    content          = $markdown
    content_format   = 'text/md'
}

# 8. Update page content — ALWAYS pass content_edit_mode explicitly.
#    Omitting it defaults to 'replace' (destructive). 'append'/'prepend' normalize
#    consecutive newlines, so the resulting length is not strictly the sum of the parts.
#    For the safe surgical patterns see "Surgical Page Edits" in SKILL.md.
Invoke-ClickUpRest -Method PUT -Uri "https://api.clickup.com/api/v3/workspaces/$ws/docs/$docId/pages/$pageId" -Body @{
    content            = $markdown
    content_edit_mode  = 'replace'   # alternatives: 'append', 'prepend'
    content_format     = 'text/md'
}

# 9. Upload a file as a task attachment (PS7+ for multipart). Field name is 'attachment'.
Invoke-RestMethod -Uri "https://api.clickup.com/api/v2/task/$id/attachment" `
    -Method POST -Headers @{ Authorization = $token } `
    -Form @{ attachment = Get-Item $filePath }
```

## Write Limitations & Silent Failures

Verified live (2026-05-22). These are not documented in the OpenAPI specs and are easy to miss:

| Behavior | Observed result | Mitigation |
|---|---|---|
| `DELETE /v3/workspaces/{ws}/docs/{id}` | `405 method not allowed` | Docs cannot be removed via API. Clean up sandbox docs from the ClickUp UI. |
| `DELETE /v3/.../pages/{id}` | `405 method not allowed` | Individual pages cannot be removed via API. Mitigation: `PUT` the page with a sentinel name (`__DELETED__`) and empty content. |
| `PUT /v3/workspaces/{ws}/docs/{id}` for any field on the doc itself | `405 method not allowed` | The doc shell is immutable after creation (name, parent, visibility). Plan the name up front. |
| `PUT /v2/task/{id}` with `assignees = @($userId)` (flat array) | `200 OK` but **no assignment occurs** | Always use `{ add = @(...); rem = @(...) }`. |
| `PUT /v3/.../pages/{id}` with body missing `content` | `200 OK` but **page content unchanged** | Always include `content` when intending to update content. Treat empty-body PUT as a bug. |
| `POST /v2/task/{id}/comment` repeated with same `comment_text` | Two distinct comment ids returned | No native dedupe. Pre-check `GET .../comment` if retry safety matters. |
| `POST /v3/.../docs/{id}/pages` repeated with same `name`+`parent_page_id` | Two distinct page ids returned | No native dedupe. Pre-check via `Get-AllDocPages` if retry safety matters. |
| `POST /v3/.../docs` with `create_page: true` | Initial page has `name = ''` | If you need a named first page, set `create_page: false` and POST a page explicitly. |

## Status Names Are Per-List

`PUT /v2/task/{id}` with `status` not present in the task's list returns `400 ECODE ITEM_114 "Status does not exist"`. The set of valid statuses is defined per List, not per Workspace. Before scripting a status change for an unfamiliar list:

```powershell
$list = Invoke-ClickUpRest -Uri "https://api.clickup.com/api/v2/list/$listId"
$list.statuses | Select-Object status, type, orderindex
```

Common gotcha: a list may use `'in_progress'` (underscore) while another uses `'in progress'` (space). They are not interchangeable.

## Observed Write Latencies (sandbox, EU→US, Business plan)

Useful as a baseline. Network and plan tier will move these numbers; the **ratios** between operation classes are the durable insight:

| Operation | Latency | Class |
|---|---|---|
| `POST /task/{id}/tag/{name}` | 240 ms | Sub-entity (cheap) |
| `DELETE /task/{id}/tag/{name}` | 240 ms | Sub-entity |
| `POST /task/{id}/comment` | 270–470 ms | Sub-entity |
| `POST /docs/{id}/pages` | 320–430 ms | Sub-entity |
| `PUT /docs/{id}/pages/{pid}` (any mode) | 230–390 ms | Sub-entity |
| `DELETE /task/{id}/field/{fid}` | 280 ms | Sub-entity |
| `PUT /v2/task/{id}` (status / assignees) | 800–1 400 ms | Task entity (~3-5×) |
| `POST /task/{id}/field/{fid}` (drop_down) | ~ 925 ms | Task entity |
| `DELETE /v2/task/{id}` | 440 ms | Task entity |
| `POST /task/{id}/attachment` (small file) | ~ 420 ms | Sub-entity |

Operations that mutate the task entity itself (`PUT /v2/task/{id}`, `POST /v2/task/{id}/field`) are 3–5× slower than sub-entity operations (tags, pages, comments). For bulk mutations of many tasks, this is the bottleneck — parallelize aggressively but stay under the rate limit.
