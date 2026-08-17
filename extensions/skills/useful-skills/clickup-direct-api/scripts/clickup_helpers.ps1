# ClickUp API helpers — portable companion script for the clickup-direct-api skill.
# Dot-source this file to use the functions:
#
#   . ./scripts/clickup_helpers.ps1
#   $headers = Get-ClickUpHeaders
#   $pages   = Get-AllDocPages -DocId '<doc_id>'
#   $bodies  = Get-PagesParallel -DocId '...' -PageIds $pages.id
#   $task    = Read-TaskComplete -TaskId '<task_id>' -ResolveSubtasks
#   $delta   = Get-TasksChangedSince -DaysAgo 7
#
# Configuration (no hard-coded paths to any external project):
#   - Token resolution order:
#       1. $env:CLICKUP_API_KEY
#       2. <skill_dir>/.local/clickup_token.local  (single-line, gitignored if applicable)
#       3. throw
#   - Workspace ID: $env:CLICKUP_WORKSPACE_ID, or pass -WorkspaceId per call.
#   - Temp dumps (for Clear-ClickUpTempDumps): $env:CLICKUP_TEMP_DIR, else
#       [System.IO.Path]::GetTempPath() + 'clickup-dumps/'

$Script:ClickUpApiBase = 'https://api.clickup.com/api'

function Get-ClickUpSkillRoot {
    # The skill root is the parent of the scripts/ directory that contains this file.
    Split-Path -Parent $PSScriptRoot
}

function Get-ClickUpToken {
    if ($env:CLICKUP_API_KEY) { return $env:CLICKUP_API_KEY }
    $local = Join-Path (Get-ClickUpSkillRoot) '.local/clickup_token.local'
    if (Test-Path $local) {
        $t = (Get-Content -Raw -Path $local).Trim()
        if ($t) { return $t }
    }
    throw "ClickUp token not found. Set `$env:CLICKUP_API_KEY or write the token into <skill_dir>/.local/clickup_token.local"
}

function Get-ClickUpWorkspaceId {
    param([string]$WorkspaceId)
    if ($WorkspaceId)              { return $WorkspaceId }
    if ($env:CLICKUP_WORKSPACE_ID) { return $env:CLICKUP_WORKSPACE_ID }
    # Auto-resolve from the first authorized team if nothing else is provided.
    $r = Invoke-RestMethod -Uri "$Script:ClickUpApiBase/v2/team" -Headers (Get-ClickUpHeaders) -TimeoutSec 30
    if (-not $r.teams -or $r.teams.Count -eq 0) {
        throw "No authorized workspaces. Set `$env:CLICKUP_WORKSPACE_ID or pass -WorkspaceId."
    }
    return [string]$r.teams[0].id
}

function Get-ClickUpHeaders {
    @{ Authorization = (Get-ClickUpToken); Accept = 'application/json' }
}

function Get-ClickUpTempDir {
    if ($env:CLICKUP_TEMP_DIR) { return $env:CLICKUP_TEMP_DIR }
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'clickup-dumps')
}

# Wrapper with 429/5xx retry, backoff, and explicit timeout.
# Treats GET/PUT/DELETE/HEAD as idempotent (safe to retry); POST retries only on 429.
function Invoke-ClickUpRest {
    param(
        [Parameter(Mandatory)] [string]$Uri,
        [string]$Method  = 'GET',
        $Body            = $null,
        [int]$TimeoutSec = 30,
        [int]$MaxRetries = 3
    )
    $headers    = Get-ClickUpHeaders
    $idempotent = $Method -in @('GET','PUT','DELETE','HEAD')
    $attempt    = 0
    while ($true) {
        try {
            $params = @{ Uri = $Uri; Method = $Method; Headers = $headers; TimeoutSec = $TimeoutSec; ErrorAction = 'Stop' }
            if ($null -ne $Body) {
                $params.Body        = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
                $params.ContentType = 'application/json'
            }
            return Invoke-RestMethod @params
        }
        catch {
            $attempt++
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            $shouldRetry = $attempt -le $MaxRetries -and (
                $status -eq 429 -or
                ($status -ge 500 -and $status -lt 600 -and $idempotent)
            )
            if (-not $shouldRetry) { throw }
            if ($status -eq 429) {
                $reset = $_.Exception.Response.Headers['X-RateLimit-Reset']
                $waitSec = if ($reset) { [Math]::Max(1, [int64]$reset - [int64](Get-Date -UFormat %s)) } else { [int][Math]::Pow(2, $attempt) }
                Write-Verbose "429 received. Sleeping $waitSec s before retry $attempt/$MaxRetries"
                Start-Sleep -Seconds $waitSec
            } else {
                $waitSec = [int][Math]::Pow(2, $attempt)
                Write-Verbose "$status received. Backoff $waitSec s before retry $attempt/$MaxRetries"
                Start-Sleep -Seconds $waitSec
            }
        }
    }
}

# Recursive walker for ClickUp Doc pageListing.
# Response is a TREE: each node may have a 'pages' array with sub-pages.
# Flat consumption (Select-Object id,name) loses sub-pages silently.
function Get-AllDocPages {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [string]$WorkspaceId
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    # Endpoint per the v3 OpenAPI spec is /page_listing (snake_case).
    # ClickUp also accepts /pageListing (camelCase) as an empirical alias, but
    # we use the documented form to stay aligned with the spec.
    $tree = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/page_listing"
    $out = [System.Collections.Generic.List[object]]::new()
    function _walk($nodes, $depth) {
        foreach ($n in $nodes) {
            $out.Add([pscustomobject]@{
                depth          = $depth
                id             = $n.id
                name           = $n.name
                parent_page_id = $n.parent_page_id
            })
            if ($n.pages) { _walk $n.pages ($depth + 1) }
        }
    }
    _walk $tree 0
    return $out
}

# Fetch the markdown content of many pages concurrently.
# ~4× faster than serial on 14 pages (measured: 5.3 s -> 1.3 s with ThrottleLimit=8).
# Default to text/md — text/plain destroys tables and loses ~37% of content.
# PS 5.1 compat: ForEach-Object -Parallel is PS7+ only. On older PowerShell this
# falls back to a serial loop with a one-time warning.
function Get-PagesParallel {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string[]]$PageIds,
        [string]$WorkspaceId,
        [ValidateSet('text/md','text/plain')] [string]$ContentFormat = 'text/md',
        [int]$ThrottleLimit = 8
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $token   = Get-ClickUpToken
    $apiBase = $Script:ClickUpApiBase

    if ($PSVersionTable.PSVersion.Major -lt 7) {
        Write-Warning "PowerShell $($PSVersionTable.PSVersion) detected — falling back to serial fetch. Install PowerShell 7+ for ~4× speedup on multi-page reads."
        $h = @{ Authorization = $token; Accept = 'application/json' }
        return $PageIds | ForEach-Object {
            $uri = "$apiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$_`?content_format=$ContentFormat"
            try {
                $p = Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 30 -ErrorAction Stop
                [pscustomobject]@{ id = $p.id; name = $p.name; content = $p.content; chars = $p.content.Length; error = $null }
            } catch {
                [pscustomobject]@{ id = $_; name = $null; content = $null; chars = 0; error = $_.Exception.Message }
            }
        }
    }

    $PageIds | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $h = @{ Authorization = $using:token; Accept = 'application/json' }
        $uri = "$using:apiBase/v3/workspaces/$using:WorkspaceId/docs/$using:DocId/pages/$_`?content_format=$using:ContentFormat"
        try {
            $p = Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 30 -ErrorAction Stop
            [pscustomobject]@{ id = $p.id; name = $p.name; content = $p.content; chars = $p.content.Length; error = $null }
        } catch {
            [pscustomobject]@{ id = $_; name = $null; content = $null; chars = 0; error = $_.Exception.Message }
        }
    }
}

# Complete task read.
# v2 'include_subtasks=true' returns ONLY metadata of subtasks (no description / markdown).
# When -ResolveSubtasks is passed, each subtask is fetched individually in parallel.
# Custom IDs (e.g. 'ABC-123'): detected by pattern ^[A-Za-z][A-Za-z0-9]*-\d+$ and
# converted to internal-ID-equivalent calls via custom_task_ids=true&team_id={ws}.
# Pass -WorkspaceId explicitly if you need to override the auto-resolved one.
function Read-TaskComplete {
    param(
        [Parameter(Mandatory)] [string]$TaskId,
        [switch]$ResolveSubtasks,
        [int]$ThrottleLimit = 6,
        [string]$WorkspaceId
    )
    $isCustom = $TaskId -match '^[A-Za-z][A-Za-z0-9]*-\d+$'
    $qs = @('include_subtasks=true','include_markdown_description=true')
    if ($isCustom) {
        $ws = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
        $qs += 'custom_task_ids=true'
        $qs += "team_id=$ws"
    }
    $uri = "$Script:ClickUpApiBase/v2/task/$TaskId`?$($qs -join '&')"
    $task = Invoke-ClickUpRest -Uri $uri
    $subtaskIds = @()
    if ($task.subtasks) { $subtaskIds = @($task.subtasks | ForEach-Object { $_.id }) }
    $result = [pscustomobject]@{
        id              = $task.id
        custom_id       = $task.custom_id
        name            = $task.name
        status          = $task.status.status
        markdown_length = if ($task.markdown_description) { $task.markdown_description.Length } else { 0 }
        markdown        = $task.markdown_description
        subtask_ids     = $subtaskIds
        subtask_bodies  = @()
    }
    if ($ResolveSubtasks -and $subtaskIds.Count -gt 0) {
        $token   = Get-ClickUpToken
        $apiBase = $Script:ClickUpApiBase
        if ($PSVersionTable.PSVersion.Major -lt 7) {
            Write-Warning "PowerShell $($PSVersionTable.PSVersion) — subtask resolution falls back to serial. Install PowerShell 7+ to parallelize."
            $h = @{ Authorization = $token; Accept = 'application/json' }
            $result.subtask_bodies = $subtaskIds | ForEach-Object {
                $uri = "$apiBase/v2/task/$_`?include_markdown_description=true"
                try {
                    $s = Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 30 -ErrorAction Stop
                    [pscustomobject]@{
                        id              = $s.id
                        name            = $s.name
                        status          = $s.status.status
                        markdown_length = if ($s.markdown_description) { $s.markdown_description.Length } else { 0 }
                        markdown        = $s.markdown_description
                    }
                } catch {
                    [pscustomobject]@{ id = $_; name = $null; status = 'ERROR'; markdown_length = 0; markdown = $_.Exception.Message }
                }
            }
        } else {
            $result.subtask_bodies = $subtaskIds | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
                $h = @{ Authorization = $using:token; Accept = 'application/json' }
                $uri = "$using:apiBase/v2/task/$_`?include_markdown_description=true"
                try {
                    $s = Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 30 -ErrorAction Stop
                    [pscustomobject]@{
                        id              = $s.id
                        name            = $s.name
                        status          = $s.status.status
                        markdown_length = if ($s.markdown_description) { $s.markdown_description.Length } else { 0 }
                        markdown        = $s.markdown_description
                    }
                } catch {
                    [pscustomobject]@{ id = $_; name = $null; status = 'ERROR'; markdown_length = 0; markdown = $_.Exception.Message }
                }
            }
        }
    }
    return $result
}

# "What changed since X" — workspace-wide task delta with pagination.
# Uses date_updated_gt (epoch ms) on /team/{ws}/task; honors include_closed and subtasks.
function Get-TasksChangedSince {
    param(
        [Parameter(ParameterSetName='DaysAgo', Mandatory)] [int]$DaysAgo,
        [Parameter(ParameterSetName='Epoch',  Mandatory)] [int64]$SinceEpochMs,
        [switch]$IncludeClosed,
        [switch]$IncludeSubtasks,
        [string]$WorkspaceId,
        [int]$MaxPages = 20
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    if ($PSCmdlet.ParameterSetName -eq 'DaysAgo') {
        $SinceEpochMs = [int64](((Get-Date).AddDays(-$DaysAgo) - (Get-Date '1970-01-01')).TotalMilliseconds)
    }
    $all  = [System.Collections.Generic.List[object]]::new()
    $page = 0
    do {
        $params = @("page=$page", "date_updated_gt=$SinceEpochMs")
        if ($IncludeClosed)   { $params += 'include_closed=true' }
        if ($IncludeSubtasks) { $params += 'subtasks=true' }
        $uri = "$Script:ClickUpApiBase/v2/team/$WorkspaceId/task?$($params -join '&')"
        $r = Invoke-ClickUpRest -Uri $uri
        $batch = @($r.tasks)
        if ($batch.Count -eq 0) { break }
        $batch | ForEach-Object { $all.Add($_) }
        $lastPage = $r.last_page -eq $true
        $page++
    } while (-not $lastPage -and $page -lt $MaxPages)
    return $all
}

# Purge raw JSON dumps older than $DaysOld in the configured temp directory.
# Default location is $env:CLICKUP_TEMP_DIR or %TEMP%/clickup-dumps/.
function Clear-ClickUpTempDumps {
    param(
        [int]$DaysOld = 7,
        [string]$Path
    )
    if (-not $Path) { $Path = Get-ClickUpTempDir }
    if (-not (Test-Path $Path)) { return }
    $cutoff = (Get-Date).AddDays(-$DaysOld)
    Get-ChildItem -Path $Path -File | Where-Object { $_.LastWriteTime -lt $cutoff } | ForEach-Object {
        Remove-Item -Path $_.FullName -Force
        Write-Verbose "Removed stale dump: $($_.Name)"
    }
}

# =============================================================================
# Surgical Page Edits — Zero-loss invariant
# =============================================================================
#
# Internal utilities (prefix `_` = not meant to be called from outside the helper).
# Extracted so Set-ClickUpPageSection and Add-ClickUpPageAfterHeading share the
# same heading-order verification — the helpers' documented guarantee is uniform
# only if both go through the same checker.

function _Get-PageHeadings {
    param([Parameter(Mandatory)] [string]$Content)
    $headings  = [System.Collections.Generic.List[object]]::new()
    $inFence   = $false
    $normalize = { param($s) ($s -replace '\\([^A-Za-z0-9])', '$1').Trim() }
    foreach ($l in ($Content -split "`r?`n")) {
        if ($l -match '^\s*```') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        if ($l -match '^(#{1,6})\s+(.+?)\s*$') {
            $headings.Add([pscustomobject]@{
                level = $Matches[1].Length
                title = & $normalize $Matches[2]
            })
        }
    }
    return $headings
}

# Verify every "before" heading still appears in "after" in the same relative order.
# Throws a zero-loss violation if any are missing or reordered. Snapshot path is
# included in the message so the caller can roll back.
function _Assert-HeadingsPreserved {
    param(
        [Parameter(Mandatory)] $BeforeHeadings,
        [Parameter(Mandatory)] $AfterHeadings,
        [string]$SnapshotPath = ''
    )
    $afterPtr = 0
    foreach ($bh in $BeforeHeadings) {
        $found = $false
        while ($afterPtr -lt $AfterHeadings.Count) {
            if ($AfterHeadings[$afterPtr].level -eq $bh.level -and `
                $AfterHeadings[$afterPtr].title -eq $bh.title) {
                $found = $true; $afterPtr++; break
            }
            $afterPtr++
        }
        if (-not $found) {
            $msg = "Zero-loss violation: heading '$($bh.title)' (level $($bh.level)) missing or out of order after write."
            if ($SnapshotPath) { $msg += " Snapshot at $SnapshotPath for restore." }
            throw $msg
        }
    }
}

# ClickUp normalizes markdown on write (escapes underscores in headings, shortens
# table separators, converts '-' bullets to '*', adjusts indentation, etc.). This
# normalization is irrelevant to rendering but means byte-identical round-trip is
# IMPOSSIBLE. The zero-loss guarantee these helpers provide is semantic, not byte:
#
#   1. Every edit snapshots the page to temp dir BEFORE the write.
#   2. Native append/prepend never touch the existing content — verified live.
#   3. Section-level edits read the full page, modify locally, then write back,
#      and verify the OTHER headings are still present and in the same order.
#   4. If verification fails the helpers throw — the snapshot is left on disk for
#      manual restore. They never silently overwrite a corrupted result.

# Snapshot the current state of a page to temp dir. Returns the snapshot record.
function New-ClickUpPageSnapshot {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [string]$WorkspaceId,
        [string]$Path
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    if (-not $Path) {
        $tempDir = Get-ClickUpTempDir
        if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir -Force | Out-Null }
        $epoch = [int64](((Get-Date) - (Get-Date '1970-01-01')).TotalMilliseconds)
        $Path = Join-Path $tempDir "page-$PageId-$epoch.json"
    }
    $page = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $page | ConvertTo-Json -Depth 5 | Out-File -FilePath $Path -Encoding utf8
    [pscustomobject]@{
        path    = $Path
        page_id = $PageId
        doc_id  = $DocId
        chars   = $page.content.Length
        name    = $page.name
    }
}

# Native append/prepend — the cheapest surgical edit. ClickUp guarantees the
# existing content is untouched; the only normalization is inside the new chunk.
# Returns the new length and the snapshot path.
function Add-ClickUpPageContent {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [Parameter(Mandatory)] [string]$Content,
        [ValidateSet('append','prepend')] [string]$Mode = 'append',
        [string]$WorkspaceId,
        [switch]$SkipSnapshot
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $snap = if ($SkipSnapshot) { $null } else { New-ClickUpPageSnapshot -DocId $DocId -PageId $PageId -WorkspaceId $WorkspaceId }
    $before = if ($snap) { $snap.chars } else {
        (Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md").content.Length
    }
    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId" -Body @{
        content           = $Content
        content_edit_mode = $Mode
        content_format    = 'text/md'
    } | Out-Null
    $after = (Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md").content.Length
    if ($after -lt $before) {
        throw "Zero-loss violation: after=$after < before=$before. Snapshot at $($snap.path) for manual restore."
    }
    [pscustomobject]@{
        mode          = $Mode
        before        = $before
        after         = $after
        delta         = $after - $before
        snapshot_path = $snap.path
    }
}

# Replace the body of a section identified by a markdown heading.
# - HeadingTitle: exact text of the heading (ClickUp escapes underscores as \_;
#   the matcher tolerates both forms).
# - HeadingLevel: number of # (1-6). Default 2.
# - The section is the lines AFTER the heading up to the next heading of equal
#   or higher level (lower number).
# - Heading line itself is preserved unless -RemoveHeading is passed.
# - Zero-loss verification: the OTHER headings present in the snapshot must
#   still be present, in the same order, after the write.
function Set-ClickUpPageSection {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [Parameter(Mandatory)] [string]$HeadingTitle,
        [int]$HeadingLevel = 2,
        [Parameter(Mandatory)] [string]$NewSectionBody,
        [switch]$RemoveHeading,
        [string]$WorkspaceId
    )
    if ($HeadingLevel -lt 1 -or $HeadingLevel -gt 6) { throw "HeadingLevel must be 1..6" }
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $snap = New-ClickUpPageSnapshot -DocId $DocId -PageId $PageId -WorkspaceId $WorkspaceId
    $page = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $lines = $page.content -split "`r?`n"

    # Build a normalization-tolerant comparison of titles (ClickUp escapes some chars).
    # Strip ClickUp's escape backslashes before non-letters (it escapes . _ * - # + etc.
    # so markdown renderers don't reinterpret heading text as ordered list / emphasis).
    $normalize = { param($s) ($s -replace '\\([^A-Za-z0-9])', '$1').Trim() }
    $targetNorm = & $normalize $HeadingTitle
    $hashesExact = '#' * $HeadingLevel

    # Find target heading line indices, ignoring lines inside fenced code blocks.
    # Avoid the name $matches — PowerShell already uses $Matches for regex results.
    $foundIdx = [System.Collections.Generic.List[int]]::new()
    $inFence = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*```') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        if ($lines[$i] -match "^$hashesExact\s+(.+?)\s*$") {
            $t = & $normalize $Matches[1]
            if ($t -eq $targetNorm) { $foundIdx.Add($i) }
        }
    }
    if ($foundIdx.Count -eq 0) { throw "Heading '$HeadingTitle' (level $HeadingLevel) not found. Snapshot at $($snap.path)." }
    if ($foundIdx.Count -gt 1) { throw "Ambiguous heading '$HeadingTitle' (level $HeadingLevel) — found $($foundIdx.Count) matches. Snapshot at $($snap.path)." }
    $idx = $foundIdx[0]

    # Find the next heading of equal or higher level, again skipping fenced code.
    $end = $lines.Count
    $inFence = $false
    for ($j = $idx + 1; $j -lt $lines.Count; $j++) {
        if ($lines[$j] -match '^\s*```') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        if ($lines[$j] -match '^(#{1,6})\s+\S') {
            $lvl = $Matches[1].Length
            if ($lvl -le $HeadingLevel) { $end = $j; break }
        }
    }

    $before = @()
    if ($idx -gt 0) { $before = $lines[0..($idx - 1)] }
    $headingLine = if ($RemoveHeading) { @() } else { @($lines[$idx]) }
    $newBodyLines = $NewSectionBody -split "`r?`n"
    $after = @()
    if ($end -lt $lines.Count) { $after = $lines[$end..($lines.Count - 1)] }

    $merged = (@($before) + @($headingLine) + @($newBodyLines) + @($after)) -join "`n"

    # Snapshot the OTHER headings (those outside the section being replaced) so we
    # can prove they survive the write. Headings inside the replaced section are
    # legitimately allowed to change.
    $outsideContent = ((@($before) + @($after)) -join "`n")
    $beforeHeadings = _Get-PageHeadings -Content $outsideContent

    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId" -Body @{
        content           = $merged
        content_edit_mode = 'replace'
        content_format    = 'text/md'
    } | Out-Null

    $afterPage     = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $afterHeadings = _Get-PageHeadings -Content $afterPage.content
    _Assert-HeadingsPreserved -BeforeHeadings $beforeHeadings -AfterHeadings $afterHeadings -SnapshotPath $snap.path

    [pscustomobject]@{
        section_replaced   = $HeadingTitle
        before_chars       = $snap.chars
        after_chars        = $afterPage.content.Length
        delta              = $afterPage.content.Length - $snap.chars
        other_headings_ok  = $true
        snapshot_path      = $snap.path
    }
}

# Insert content immediately after a heading line, without touching its section body.
# Useful for log-style append under a section like "## Changelog".
function Add-ClickUpPageAfterHeading {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [Parameter(Mandatory)] [string]$HeadingTitle,
        [int]$HeadingLevel = 2,
        [Parameter(Mandatory)] [string]$Content,
        [string]$WorkspaceId
    )
    if ($HeadingLevel -lt 1 -or $HeadingLevel -gt 6) { throw "HeadingLevel must be 1..6" }
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $snap = New-ClickUpPageSnapshot -DocId $DocId -PageId $PageId -WorkspaceId $WorkspaceId
    $page = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $lines = $page.content -split "`r?`n"
    # Strip ClickUp's escape backslashes before non-letters (it escapes . _ * - # + etc.
    # so markdown renderers don't reinterpret heading text as ordered list / emphasis).
    $normalize = { param($s) ($s -replace '\\([^A-Za-z0-9])', '$1').Trim() }
    $targetNorm = & $normalize $HeadingTitle
    $hashes = '#' * $HeadingLevel
    $foundIdx = [System.Collections.Generic.List[int]]::new()
    $inFence = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*```') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        if ($lines[$i] -match "^$hashes\s+(.+?)\s*$") {
            if ((& $normalize $Matches[1]) -eq $targetNorm) { $foundIdx.Add($i) }
        }
    }
    if ($foundIdx.Count -eq 0) { throw "Heading '$HeadingTitle' not found. Snapshot at $($snap.path)." }
    if ($foundIdx.Count -gt 1) { throw "Ambiguous heading '$HeadingTitle'. Snapshot at $($snap.path)." }
    $idx = $foundIdx[0]
    $before = if ($idx -ge 0) { $lines[0..$idx] } else { @() }
    $insert = $Content -split "`r?`n"
    $rest = if ($idx + 1 -lt $lines.Count) { $lines[($idx + 1)..($lines.Count - 1)] } else { @() }
    $merged = (@($before) + @('') + @($insert) + @($rest)) -join "`n"

    # Insertion does NOT remove any heading — every heading present before the
    # write must still appear after, in the same relative order. This is the
    # documented zero-loss guarantee; we no longer rely on a length-only check.
    $beforeHeadings = _Get-PageHeadings -Content $page.content

    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId" -Body @{
        content           = $merged
        content_edit_mode = 'replace'
        content_format    = 'text/md'
    } | Out-Null

    $afterPage     = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $afterHeadings = _Get-PageHeadings -Content $afterPage.content
    _Assert-HeadingsPreserved -BeforeHeadings $beforeHeadings -AfterHeadings $afterHeadings -SnapshotPath $snap.path

    if ($afterPage.content.Length -lt $snap.chars) {
        throw "Zero-loss violation: after=$($afterPage.content.Length) < before=$($snap.chars). Snapshot at $($snap.path) for restore."
    }
    [pscustomobject]@{
        anchor_heading    = $HeadingTitle
        before_chars      = $snap.chars
        after_chars       = $afterPage.content.Length
        delta             = $afterPage.content.Length - $snap.chars
        headings_verified = $beforeHeadings.Count
        snapshot_path     = $snap.path
    }
}

# Full replace of a page's content. Refuses to write if the new content is
# smaller than $MinRetainedChars unless -Force is passed.
# Use only when you have intentionally regenerated the page from scratch.
function Set-ClickUpPageContent {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [Parameter(Mandatory)] [string]$NewContent,
        [int]$MinRetainedChars = 0,
        [switch]$Force,
        [string]$WorkspaceId
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $snap = New-ClickUpPageSnapshot -DocId $DocId -PageId $PageId -WorkspaceId $WorkspaceId
    $threshold = if ($MinRetainedChars -gt 0) { $MinRetainedChars } else { [int]($snap.chars * 0.5) }
    if (-not $Force -and $NewContent.Length -lt $threshold) {
        throw "Set-ClickUpPageContent refuses to write: new=$($NewContent.Length) chars < threshold=$threshold (50% of previous). Pass -Force to override. Snapshot at $($snap.path)."
    }
    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId" -Body @{
        content           = $NewContent
        content_edit_mode = 'replace'
        content_format    = 'text/md'
    } | Out-Null
    $afterPage = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    [pscustomobject]@{
        before_chars  = $snap.chars
        after_chars   = $afterPage.content.Length
        delta         = $afterPage.content.Length - $snap.chars
        snapshot_path = $snap.path
    }
}

# Upload a file as an attachment to a task. Returns the attachment metadata
# (id, title, url, size from a follow-up GET).
# Requires PowerShell 7+ for Invoke-RestMethod -Form (native multipart).
function Add-ClickUpTaskAttachment {
    param(
        [Parameter(Mandatory)] [string]$TaskId,
        [Parameter(Mandatory)] [string]$FilePath,
        [int]$TimeoutSec = 60
    )
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "Add-ClickUpTaskAttachment requires PowerShell 7+ for multipart -Form support. On PS5.1, build the multipart body manually via HttpClient or upload via the ClickUp UI."
    }
    if (-not (Test-Path $FilePath)) { throw "File not found: $FilePath" }
    $token = Get-ClickUpToken
    $resp = Invoke-RestMethod -Uri "$Script:ClickUpApiBase/v2/task/$TaskId/attachment" `
        -Method POST `
        -Headers @{ Authorization = $token } `
        -Form @{ attachment = Get-Item $FilePath } `
        -TimeoutSec $TimeoutSec `
        -ErrorAction Stop
    # The POST response omits size; re-read via GET task to confirm.
    $task = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v2/task/$TaskId"
    $confirmed = @($task.attachments | Where-Object { $_.id -eq $resp.id })[0]
    [pscustomobject]@{
        id        = $resp.id
        title     = $resp.title
        url       = $resp.url
        extension = $resp.extension
        size      = if ($confirmed) { $confirmed.size } else { $null }
        task_id   = $TaskId
    }
}

# Toggle a single markdown checkbox line on a Doc page.
# - ItemText: the visible text of the item (matched exactly, leading/trailing
#   whitespace ignored). ClickUp's escaped chars (\_ \* \. etc.) are normalized
#   for matching.
# - Target: 'checked' = mark as [x], 'unchecked' = mark as [ ], 'toggle' = flip.
# Throws if the item is not found or matches more than one line. Snapshots the
# page before the write and verifies the resulting page still contains the item.
function Update-ClickUpPageChecklist {
    param(
        [Parameter(Mandatory)] [string]$DocId,
        [Parameter(Mandatory)] [string]$PageId,
        [Parameter(Mandatory)] [string]$ItemText,
        [ValidateSet('checked','unchecked','toggle')] [string]$Target = 'toggle',
        [string]$WorkspaceId
    )
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    $snap = New-ClickUpPageSnapshot -DocId $DocId -PageId $PageId -WorkspaceId $WorkspaceId
    $page = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $lines = $page.content -split "`r?`n"
    $normalize = { param($s) ($s -replace '\\([^A-Za-z0-9])', '$1').Trim() }
    $targetText = & $normalize $ItemText

    # Match lines like "  - [ ] something" or "  * [x] something" (any indent, - or *).
    $hits = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(\s*)([-*])\s+\[([ xX])\]\s+(.+?)\s*$') {
            $itemNorm = & $normalize $Matches[4]
            if ($itemNorm -eq $targetText) {
                $hits.Add([pscustomobject]@{
                    line   = $i
                    indent = $Matches[1]
                    bullet = $Matches[2]
                    state  = $Matches[3]
                    text   = $Matches[4]
                })
            }
        }
    }
    if ($hits.Count -eq 0) { throw "Checklist item '$ItemText' not found on page $PageId. Snapshot at $($snap.path)." }
    if ($hits.Count -gt 1) { throw "Ambiguous checklist item '$ItemText' — found $($hits.Count) matches. Snapshot at $($snap.path)." }
    $hit = $hits[0]

    $newState = switch ($Target) {
        'checked'   { 'x' }
        'unchecked' { ' ' }
        'toggle'    { if ($hit.state -match '[xX]') { ' ' } else { 'x' } }
    }
    if ($newState -eq $hit.state -or ($newState -eq 'x' -and $hit.state -match '[xX]')) {
        # No-op — already in target state. Return without write to save the round-trip.
        return [pscustomobject]@{
            item_text     = $ItemText
            line          = $hit.line
            previous      = $hit.state
            new           = $hit.state
            no_op         = $true
            snapshot_path = $snap.path
        }
    }
    $lines[$hit.line] = "$($hit.indent)$($hit.bullet) [$newState] $($hit.text)"
    $merged = $lines -join "`n"

    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId" -Body @{
        content           = $merged
        content_edit_mode = 'replace'
        content_format    = 'text/md'
    } | Out-Null

    # Verify: the item text is still present on a line that contains a checkbox.
    $verify = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$DocId/pages/$PageId`?content_format=text/md"
    $stillThere = $false
    foreach ($l in $verify.content -split "`r?`n") {
        if ($l -match '^\s*[-*]\s+\[[ xX]\]\s+(.+?)\s*$') {
            if ((& $normalize $Matches[1]) -eq $targetText) { $stillThere = $true; break }
        }
    }
    if (-not $stillThere) {
        throw "Zero-loss violation: checklist item '$ItemText' disappeared after toggle. Snapshot at $($snap.path) for restore."
    }
    [pscustomobject]@{
        item_text     = $ItemText
        line          = $hit.line
        previous      = $hit.state
        new           = $newState
        no_op         = $false
        snapshot_path = $snap.path
    }
}

# Restore a page from a snapshot file written by New-ClickUpPageSnapshot.
function Restore-ClickUpPageFromSnapshot {
    param(
        [Parameter(Mandatory)] [string]$SnapshotPath,
        [string]$WorkspaceId
    )
    if (-not (Test-Path $SnapshotPath)) { throw "Snapshot not found: $SnapshotPath" }
    $snap = Get-Content -Raw -Path $SnapshotPath | ConvertFrom-Json
    $WorkspaceId = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
    Invoke-ClickUpRest -Method PUT -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$($snap.doc_id)/pages/$($snap.id)" -Body @{
        content           = $snap.content
        content_edit_mode = 'replace'
        content_format    = 'text/md'
    } | Out-Null
    $afterPage = Invoke-ClickUpRest -Uri "$Script:ClickUpApiBase/v3/workspaces/$WorkspaceId/docs/$($snap.doc_id)/pages/$($snap.id)?content_format=text/md"
    [pscustomobject]@{
        restored_to_chars = $afterPage.content.Length
        snapshot_chars    = $snap.content.Length
        page_id           = $snap.id
    }
}
