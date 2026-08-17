# Reproducible benchmark for the clickup-direct-api skill.
# Read-only — does not create, modify, or delete any ClickUp object.
#
# Usage:
#   pwsh ./scripts/bench_clickup.ps1 -TaskId <task_id> -DocId <doc_id> -Samples 5
#   pwsh ./scripts/bench_clickup.ps1 -TaskId <task_id> -DocId <doc_id> -JsonOut ./bench-<date>.json
#   pwsh ./scripts/bench_clickup.ps1 -TaskId <task_id> -DocId <doc_id> -Baseline ./bench-<date>.json
#
# Token resolves via Get-ClickUpToken (env var or <skill>/.local/clickup_token.local).

[CmdletBinding()]
param(
    [string]$TaskId,
    [string]$DocId,
    [string]$WorkspaceId,
    [int]$Samples        = 3,
    [int]$ThrottleLimit  = 8,
    [string]$JsonOut,
    [string]$Baseline
)

. (Join-Path $PSScriptRoot 'clickup_helpers.ps1')

if (-not $TaskId -or -not $DocId) {
    throw "Provide -TaskId and -DocId pointing at objects in your own workspace. The benchmark is read-only but needs real targets; no defaults are bundled."
}

$ws = Get-ClickUpWorkspaceId -WorkspaceId $WorkspaceId
$results = [System.Collections.Generic.List[object]]::new()

function Record {
    param($Name, [double[]]$Samples, $Bytes = $null, $Extra = $null)
    $sorted = $Samples | Sort-Object
    $median = if ($sorted.Count % 2 -eq 1) { $sorted[[int]($sorted.Count / 2)] } else { ($sorted[$sorted.Count/2-1] + $sorted[$sorted.Count/2]) / 2 }
    $results.Add([pscustomobject]@{
        operation = $Name
        median_ms = [int]$median
        min_ms    = [int]($sorted | Select-Object -First 1)
        max_ms    = [int]($sorted | Select-Object -Last 1)
        bytes     = $Bytes
        extra     = $Extra
    })
}

Write-Host ""
Write-Host "===== clickup-direct-api benchmark ====="
Write-Host "Workspace : $ws"
Write-Host "TaskId    : $TaskId"
Write-Host "DocId     : $DocId"
Write-Host "Samples   : $Samples"
Write-Host "PS        : $($PSVersionTable.PSVersion)"
Write-Host "Started   : $(Get-Date -Format o)"
Write-Host ""

# 1. Auth round-trip (GET /v2/team)
Write-Host "[1] Auth: GET /v2/team ($Samples samples)" -NoNewline
$s = 1..$Samples | ForEach-Object {
    (Measure-Command { $null = Invoke-ClickUpRest -Uri 'https://api.clickup.com/api/v2/team' }).TotalMilliseconds
}
Record 'auth' $s
Write-Host "  done."

# 2. Read task with markdown
Write-Host "[2] GET task $TaskId with markdown ($Samples samples)" -NoNewline
$bytes = 0
$s = 1..$Samples | ForEach-Object {
    $t0 = Get-Date
    $r = Invoke-ClickUpRest -Uri "https://api.clickup.com/api/v2/task/$TaskId`?include_subtasks=true&include_markdown_description=true"
    $ms = ((Get-Date) - $t0).TotalMilliseconds
    $script:bytes = if ($r.markdown_description) { [System.Text.Encoding]::UTF8.GetByteCount($r.markdown_description) } else { 0 }
    $ms
}
Record 'task_read_markdown' $s $bytes
Write-Host "  $bytes bytes markdown."

# 3. Walker on doc pageListing
Write-Host "[3] Get-AllDocPages on $DocId ($Samples samples)" -NoNewline
$count = 0
$s = 1..$Samples | ForEach-Object {
    $t0 = Get-Date
    $pages = Get-AllDocPages -DocId $DocId -WorkspaceId $ws
    $ms = ((Get-Date) - $t0).TotalMilliseconds
    $script:count = $pages.Count
    $ms
}
Record 'pagelisting_walker' $s -Extra "pages=$count"
Write-Host "  $count pages."

# 4. Parallel fetch of all pages
$pageIds = (Get-AllDocPages -DocId $DocId -WorkspaceId $ws).id
Write-Host "[4] Get-PagesParallel $($pageIds.Count) pages, ThrottleLimit=$ThrottleLimit ($Samples samples)" -NoNewline
$totalChars = 0
$s = 1..$Samples | ForEach-Object {
    $t0 = Get-Date
    $bodies = Get-PagesParallel -DocId $DocId -PageIds $pageIds -WorkspaceId $ws -ThrottleLimit $ThrottleLimit
    $ms = ((Get-Date) - $t0).TotalMilliseconds
    $script:totalChars = ($bodies | Measure-Object -Property chars -Sum).Sum
    $ms
}
Record 'pages_parallel' $s $totalChars -Extra "n=$($pageIds.Count) throttle=$ThrottleLimit"
Write-Host "  $totalChars chars total."

# 5. Serial fetch (for comparison)
Write-Host "[5] Serial fetch same pages ($Samples samples)" -NoNewline
$tok = Get-ClickUpToken
$h = @{ Authorization = $tok; Accept = 'application/json' }
$s = 1..$Samples | ForEach-Object {
    $t0 = Get-Date
    foreach ($id in $pageIds) {
        $null = Invoke-RestMethod -Uri "https://api.clickup.com/api/v3/workspaces/$ws/docs/$DocId/pages/$id`?content_format=text/md" -Headers $h -TimeoutSec 30
    }
    ((Get-Date) - $t0).TotalMilliseconds
}
Record 'pages_serial' $s $totalChars -Extra "n=$($pageIds.Count)"
Write-Host "  done."

# 6. Tasks changed since 7 days
Write-Host "[6] Get-TasksChangedSince -DaysAgo 7 ($Samples samples)" -NoNewline
$tasksCount = 0
$s = 1..$Samples | ForEach-Object {
    $t0 = Get-Date
    $delta = Get-TasksChangedSince -DaysAgo 7 -WorkspaceId $ws
    $ms = ((Get-Date) - $t0).TotalMilliseconds
    $script:tasksCount = $delta.Count
    $ms
}
Record 'tasks_changed_7d' $s -Extra "tasks=$tasksCount"
Write-Host "  $tasksCount tasks."

# 7. Rate-limit headers
Write-Host "[7] Rate-limit headers from a fresh request" -NoNewline
$raw = Invoke-WebRequest -Uri 'https://api.clickup.com/api/v2/team' -Headers (Get-ClickUpHeaders) -TimeoutSec 30
$rlLimit     = [int]$raw.Headers['X-RateLimit-Limit'][0]
$rlRemaining = [int]$raw.Headers['X-RateLimit-Remaining'][0]
$rlReset     = [int64]$raw.Headers['X-RateLimit-Reset'][0]
$secondsUntilReset = $rlReset - [int64](Get-Date -UFormat %s)
Record 'rate_limits' @(0) -Extra "limit=$rlLimit remaining=$rlRemaining reset_in_s=$secondsUntilReset"
Write-Host "  $rlLimit/min, $rlRemaining remaining, reset in ${secondsUntilReset}s."

Write-Host ""
Write-Host "===== Results ====="
$results | Format-Table operation, median_ms, min_ms, max_ms, bytes, extra -AutoSize | Out-String -Width 200

# Speedup ratio for parallel vs serial.
$parallel = $results | Where-Object operation -eq 'pages_parallel' | Select-Object -First 1
$serial   = $results | Where-Object operation -eq 'pages_serial'   | Select-Object -First 1
if ($parallel -and $serial -and $parallel.median_ms -gt 0) {
    $speedup = [Math]::Round($serial.median_ms / $parallel.median_ms, 2)
    Write-Host "Parallel speedup vs serial: ${speedup}x  (parallel=$($parallel.median_ms) ms median, serial=$($serial.median_ms) ms median)"
}

# Compare against baseline.
if ($Baseline -and (Test-Path $Baseline)) {
    Write-Host ""
    Write-Host "===== Comparison vs baseline ($Baseline) ====="
    $base = Get-Content -Raw -Path $Baseline | ConvertFrom-Json
    foreach ($r in $results) {
        $b = $base.results | Where-Object operation -eq $r.operation | Select-Object -First 1
        if ($b -and $b.median_ms -gt 0) {
            $deltaPct = [Math]::Round((($r.median_ms - $b.median_ms) / $b.median_ms) * 100, 1)
            $tag = if ([Math]::Abs($deltaPct) -lt 20) { 'STABLE' } elseif ($deltaPct -lt 0) { 'FASTER' } else { 'SLOWER' }
            Write-Host ("  {0,-22} now={1,6} ms  baseline={2,6} ms  delta={3,+7}%  [{4}]" -f $r.operation, $r.median_ms, $b.median_ms, $deltaPct, $tag)
        }
    }
}

# Write JSON dump.
if ($JsonOut) {
    $dump = [pscustomobject]@{
        ran_at      = (Get-Date).ToString('o')
        workspace   = $ws
        task_id     = $TaskId
        doc_id      = $DocId
        samples     = $Samples
        throttle    = $ThrottleLimit
        ps_version  = $PSVersionTable.PSVersion.ToString()
        results     = $results
    }
    $dump | ConvertTo-Json -Depth 5 | Out-File -FilePath $JsonOut -Encoding utf8
    Write-Host ""
    Write-Host "JSON dump -> $JsonOut"
}
