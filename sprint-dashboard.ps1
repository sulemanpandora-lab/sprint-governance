# Sprint Governance Dashboard - PVA Team
# Compares sprint commitment (planned) vs. mid-sprint additions
# Usage: .\sprint-dashboard.ps1
# Set your API token: $env:JIRA_API_TOKEN = "your-token"
# WARNING: Remove token before committing to GitHub

param(
    [string]$ApiToken = "",
    [int]$BoardId = 2674,
    [string]$OutputFile = "$PSScriptRoot\sprint-report.html"
)

$JIRA_BASE   = "https://pandoradigital.atlassian.net"
$JIRA_EMAIL  = "sulma@pandora.net"
$TOKEN_FILE  = "$env:USERPROFILE\.jira-token.txt"

# HTML bracket helpers (avoids encoding issues)
$LT = [char]60
$GT = [char]62

# --- Auth: try env var, then token file, then prompt ---
if (Test-Path $TOKEN_FILE) {
    $ApiToken = (Get-Content $TOKEN_FILE -Raw).Trim()
} elseif ($env:JIRA_API_TOKEN) {
    $ApiToken = $env:JIRA_API_TOKEN
}
Write-Host "  Token loaded: $($ApiToken.Length) characters" -ForegroundColor DarkGray
if (-not $ApiToken) {
    Write-Host ""
    Write-Host "  No API token found." -ForegroundColor Yellow
    Write-Host "  Run: Read-Host 'Paste token' | Out-File '$TOKEN_FILE' -NoNewline -Encoding UTF8" -ForegroundColor Cyan
    Write-Host ""
    exit 1
}

$auth    = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${JIRA_EMAIL}:${ApiToken}"))
$headers = @{
    Authorization  = "Basic $auth"
    "Content-Type" = "application/json"
    Accept         = "application/json"
}

function Invoke-Jira($path) {
    try {
        return Invoke-RestMethod -Uri "$JIRA_BASE$path" -Headers $headers -Method Get
    } catch {
        Write-Host "  ERROR calling $path : $_" -ForegroundColor Red
        return $null
    }
}

# --- 1. Get active sprint ---
Write-Host ""
Write-Host "  Fetching active sprint..." -ForegroundColor Cyan
$sprintData = Invoke-Jira "/rest/agile/1.0/board/$BoardId/sprint?state=active"
if (-not $sprintData -or $sprintData.values.Count -eq 0) {
    Write-Host "  No active sprint found on board $BoardId." -ForegroundColor Red
    exit 1
}
$sprint      = $sprintData.values[0]
$sprintId    = $sprint.id
$sprintName  = $sprint.name
$sprintGoal  = if ($sprint.goal) { $sprint.goal } else { "(no goal set)" }
$sprintStart = [datetime]$sprint.startDate
$sprintEnd   = [datetime]$sprint.endDate

Write-Host "  Sprint: $sprintName" -ForegroundColor Green
Write-Host "  Start : $($sprintStart.ToString('dd MMM yyyy'))   End: $($sprintEnd.ToString('dd MMM yyyy'))"

# --- 2. Get all sprint issues ---
Write-Host ""
Write-Host "  Fetching sprint issues..." -ForegroundColor Cyan
$allIssues = @()
$startAt   = 0
do {
    $page = Invoke-Jira "/rest/agile/1.0/sprint/$sprintId/issue?startAt=$startAt&maxResults=50&fields=summary,status,issuetype,assignee,customfield_10016,created,priority"
    if (-not $page) { break }
    $allIssues += $page.issues
    $startAt   += 50
} while ($startAt -lt $page.total)

Write-Host "  Found $($allIssues.Count) issues in sprint"

# --- 3. Classify: planned vs. mid-sprint addition ---
Write-Host ""
Write-Host "  Checking changelogs to classify issues (takes ~30 sec)..." -ForegroundColor Cyan

$planned   = @()
$additions = @()
$i         = 0

foreach ($issue in $allIssues) {
    $i++
    Write-Progress -Activity "Analysing issues" -Status "$($issue.key)" -PercentComplete (($i / $allIssues.Count) * 100)

    $addedDate = $null
    $addedBy   = ""
    $changelog = Invoke-Jira "/rest/api/3/issue/$($issue.key)/changelog?maxResults=100"

    if ($changelog) {
        foreach ($history in $changelog.values) {
            foreach ($item in $history.items) {
                if ($item.field -eq "Sprint" -and "$($item.to)" -match "$sprintId") {
                    $addedDate = [datetime]$history.created
                    $addedBy   = if ($history.author) { $history.author.displayName } else { "Unknown" }
                    break
                }
            }
            if ($addedDate) { break }
        }
    }

    $obj = [PSCustomObject]@{
        Key       = $issue.key
        Summary   = $issue.fields.summary
        Type      = $issue.fields.issuetype.name
        Status    = $issue.fields.status.name
        Assignee  = if ($issue.fields.assignee) { $issue.fields.assignee.displayName } else { "Unassigned" }
        Points    = $issue.fields.customfield_10016
        Created   = [datetime]$issue.fields.created
        AddedDate = $addedDate
        AddedBy   = $addedBy
        DaysIn    = if ($addedDate) { [int]($addedDate - $sprintStart).TotalDays } else { 0 }
    }

    if ($addedDate -and $addedDate -gt $sprintStart.AddHours(6)) {
        $additions += $obj
    } else {
        $planned += $obj
    }
}

Write-Progress -Activity "Analysing issues" -Completed

# --- Split planned into: at-risk (not started), in-progress, done ---
function Get-SprintState($status) {
    switch -Wildcard ($status.ToLower()) {
        "*done*"            { return "done" }
        "*uat*"             { return "done" }
        "*verification*"    { return "done" }
        "*ready for test*"  { return "inprogress" }
        "*testing*"         { return "inprogress" }
        "*code review*"     { return "inprogress" }
        "*develop*"         { return "inprogress" }
        default             { return "atrisk" }
    }
}

$atRisk     = $planned | Where-Object { (Get-SprintState $_.Status) -eq "atrisk" }
$inProgress = $planned | Where-Object { (Get-SprintState $_.Status) -eq "inprogress" }
$done       = $planned | Where-Object { (Get-SprintState $_.Status) -eq "done" }
$addPct     = if ($allIssues.Count -gt 0) { [math]::Round(($additions.Count / $allIssues.Count) * 100) } else { 0 }

Write-Host ""
Write-Host "  Planned (commitment) : $($planned.Count) issues" -ForegroundColor Green
Write-Host "  -- Done / near done  : $($done.Count)" -ForegroundColor Green
Write-Host "  -- In progress       : $($inProgress.Count)" -ForegroundColor Cyan
Write-Host "  -- At risk (stuck)   : $($atRisk.Count)" -ForegroundColor $(if ($atRisk.Count -gt 0) { "Red" } else { "Green" })
Write-Host "  Mid-sprint additions : $($additions.Count) issues ($addPct%)" -ForegroundColor $(if ($addPct -gt 20) { "Red" } elseif ($addPct -gt 10) { "Yellow" } else { "Green" })

# --- 4. Helper: status colour ---
function Get-StatusColor($status) {
    switch -Wildcard ($status.ToLower()) {
        "*done*"           { return "#22c55e" }
        "*develop*"        { return "#3b82f6" }
        "*code review*"    { return "#8b5cf6" }
        "*testing*"        { return "#f97316" }
        "*ready for test*" { return "#fb923c" }
        "*uat*"            { return "#a855f7" }
        "*verification*"   { return "#06b6d4" }
        default            { return "#94a3b8" }
    }
}

# --- 5. Helper: type label ---
function Get-TypeLabel($type) {
    switch ($type.ToLower()) {
        "bug"      { return "[Bug]" }
        "defect"   { return "[Bug]" }
        "story"    { return "[Story]" }
        "task"     { return "[Task]" }
        "sub-task" { return "[Sub]" }
        default    { return "[Item]" }
    }
}

# --- 6. Helper: build table rows ---
function Get-IssueRows($issues) {
    if ($issues.Count -eq 0) { return "" }
    $rows = ""
    foreach ($iss in $issues | Sort-Object Status) {
        $color    = Get-StatusColor $iss.Status
        $label    = Get-TypeLabel $iss.Type
        $pts      = if ($iss.Points) { $iss.Points } else { "-" }
        $url      = "$JIRA_BASE/browse/$($iss.Key)"
        $daysBadge = ""
        if ($iss.DaysIn -gt 0) {
            $daysBadge = " ${LT}span class='day-badge'${GT}+Day $($iss.DaysIn)${LT}/span${GT}"
        }
        $rows += "${LT}tr${GT}"
        $rows += "${LT}td${GT}${LT}a href='$url' target='_blank' class='issue-key'${GT}$($iss.Key)${LT}/a${GT}$daysBadge${LT}/td${GT}"
        $rows += "${LT}td${GT}${LT}span class='type-label'${GT}$label${LT}/span${GT} $($iss.Summary)${LT}/td${GT}"
        $rows += "${LT}td${GT}${LT}span class='badge' style='background:$color'${GT}$($iss.Status)${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td${GT}$($iss.Assignee)${LT}/td${GT}"
        $rows += "${LT}td class='center'${GT}$pts${LT}/td${GT}"
        $rows += "${LT}/tr${GT}"
    }
    return $rows
}

# --- 7. Helper: status bar breakdown ---
function Get-StatusBreakdown($issues) {
    if ($issues.Count -eq 0) {
        return "${LT}p class='empty-note'${GT}No issues${LT}/p${GT}"
    }
    $groups = $issues | Group-Object Status | Sort-Object Count -Descending
    $total  = $issues.Count
    $bars   = ""
    foreach ($g in $groups) {
        $color = Get-StatusColor $g.Name
        $pct   = [math]::Round(($g.Count / $total) * 100)
        $bars += "${LT}div class='bar-row'${GT}"
        $bars += "${LT}span class='bar-label'${GT}$($g.Name)${LT}/span${GT}"
        $bars += "${LT}div class='bar-track'${GT}${LT}div class='bar-fill' style='width:${pct}%;background:$color'${GT}${LT}/div${GT}${LT}/div${GT}"
        $bars += "${LT}span class='bar-count'${GT}$($g.Count)${LT}/span${GT}"
        $bars += "${LT}/div${GT}"
    }
    return $bars
}

# --- 8. Build additions table with extra columns ---
function Get-AdditionRows($issues) {
    if ($issues.Count -eq 0) { return "" }
    $rows = ""
    foreach ($iss in $issues | Sort-Object DaysIn) {
        $color     = Get-StatusColor $iss.Status
        $label     = Get-TypeLabel $iss.Type
        $pts       = if ($iss.Points) { $iss.Points } else { "-" }
        $url       = "$JIRA_BASE/browse/$($iss.Key)"
        $dayLabel  = if ($iss.DaysIn -eq 0) { "Day 1" } else { "Day +$($iss.DaysIn)" }
        $addedOn   = if ($iss.AddedDate) { $iss.AddedDate.ToString('dd MMM') } else { "-" }
        $addedBy   = if ($iss.AddedBy) { $iss.AddedBy } else { "-" }
        $rows += "${LT}tr${GT}"
        $rows += "${LT}td${GT}${LT}span class='day-pill'${GT}$dayLabel${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td${GT}${LT}a href='$url' target='_blank' class='issue-key'${GT}$($iss.Key)${LT}/a${GT} ${LT}span class='type-label'${GT}$label${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td class='summary-cell'${GT}$($iss.Summary)${LT}/td${GT}"
        $rows += "${LT}td${GT}${LT}span class='badge' style='background:$color'${GT}$($iss.Status)${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td${GT}$($iss.Assignee)${LT}/td${GT}"
        $rows += "${LT}td class='added-by'${GT}$addedBy${LT}/td${GT}"
        $rows += "${LT}/tr${GT}"
    }
    return $rows
}

# --- 9. Build HTML ---
$generatedAt  = (Get-Date).ToString("dd MMM yyyy HH:mm")
$riskColor    = if ($atRisk.Count -gt 5) { "#ef4444" } elseif ($atRisk.Count -gt 2) { "#f59e0b" } else { "#22c55e" }
$addColor     = if ($addPct -gt 20) { "#ef4444" } elseif ($addPct -gt 10) { "#f59e0b" } else { "#22c55e" }

# Build at-risk rows
function Get-AtRiskRows($issues) {
    if ($issues.Count -eq 0) { return "" }
    $rows = ""
    foreach ($iss in $issues | Sort-Object Assignee) {
        $color = Get-StatusColor $iss.Status
        $label = Get-TypeLabel $iss.Type
        $url   = "$JIRA_BASE/browse/$($iss.Key)"
        $rows += "${LT}tr${GT}"
        $rows += "${LT}td${GT}${LT}a href='$url' target='_blank' class='issue-key'${GT}$($iss.Key)${LT}/a${GT} ${LT}span class='type-label'${GT}$label${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td class='summary-cell'${GT}$($iss.Summary)${LT}/td${GT}"
        $rows += "${LT}td${GT}${LT}span class='badge' style='background:$color'${GT}$($iss.Status)${LT}/span${GT}${LT}/td${GT}"
        $rows += "${LT}td${GT}$($iss.Assignee)${LT}/td${GT}"
        $rows += "${LT}/tr${GT}"
    }
    return $rows
}

$atRiskRows    = Get-AtRiskRows $atRisk
$inProgRows    = Get-IssueRows $inProgress
$doneRows      = Get-IssueRows $done
$additionRows  = Get-AdditionRows $additions
$emptyRisk     = if ($atRisk.Count -eq 0)     { "<div class='empty-good'>All planned items are in progress or done!</div>" } else { "" }
$emptyAdded    = if ($additions.Count -eq 0)  { "<div class='empty-good'>No mid-sprint additions -- great discipline!</div>" } else { "" }

$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Sprint Governance - $sprintName</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; background: #f8fafc; color: #1e293b; }
  a { color: inherit; text-decoration: none; }
  a:hover { text-decoration: underline; }

  .header { background: #0f0f0f; color: #fff; padding: 28px 40px; display: flex; justify-content: space-between; align-items: flex-start; }
  .header h1 { font-size: 22px; font-weight: 600; }
  .header .meta { font-size: 13px; color: #9ca3af; margin-top: 4px; }
  .header .goal { font-size: 13px; color: #d4af37; margin-top: 8px; font-style: italic; max-width: 600px; }
  .header .stamp { font-size: 11px; color: #6b7280; text-align: right; white-space: nowrap; }

  .scorebar { display: grid; grid-template-columns: repeat(5, 1fr); gap: 0; border-bottom: 1px solid #e2e8f0; background: #fff; }
  .scorecard { padding: 18px 24px; border-right: 1px solid #f1f5f9; }
  .scorecard:last-child { border-right: none; }
  .scorecard .label { font-size: 10px; text-transform: uppercase; letter-spacing: 0.8px; color: #94a3b8; }
  .scorecard .value { font-size: 28px; font-weight: 700; margin-top: 2px; }
  .scorecard .sub   { font-size: 11px; color: #64748b; margin-top: 1px; }

  .content { padding: 24px 40px 40px; display: flex; flex-direction: column; gap: 20px; }

  .section { background: #fff; border-radius: 10px; border: 1px solid #e2e8f0; overflow: hidden; }

  .sec-head { padding: 14px 20px; display: flex; justify-content: space-between; align-items: center; }
  .sec-head h2 { font-size: 14px; font-weight: 700; }
  .sec-count { font-size: 12px; padding: 2px 10px; border-radius: 20px; font-weight: 600; }

  .risk-head    { background: #fef2f2; border-bottom: 2px solid #fca5a5; }
  .risk-head h2 { color: #b91c1c; }
  .risk-count   { background: #fca5a5; color: #7f1d1d; }

  .add-head    { background: #fff7ed; border-bottom: 2px solid #fed7aa; }
  .add-head h2 { color: #c2410c; }
  .add-count   { background: #fed7aa; color: #9a3412; }

  .prog-head    { background: #eff6ff; border-bottom: 1px solid #bfdbfe; }
  .prog-head h2 { color: #1d4ed8; }
  .prog-count   { background: #bfdbfe; color: #1e3a8a; }

  .done-head    { background: #f0fdf4; border-bottom: 1px solid #bbf7d0; }
  .done-head h2 { color: #15803d; }
  .done-count   { background: #bbf7d0; color: #14532d; }

  .table-wrap { overflow-x: auto; max-height: 380px; overflow-y: auto; }
  table { width: 100%; border-collapse: collapse; font-size: 12px; }
  th { padding: 8px 14px; text-align: left; font-size: 10px; text-transform: uppercase; letter-spacing: 0.5px; color: #94a3b8; border-bottom: 1px solid #f1f5f9; position: sticky; top: 0; background: #fff; z-index: 1; }
  td { padding: 10px 14px; border-bottom: 1px solid #f8fafc; vertical-align: middle; line-height: 1.4; }
  tr:last-child td { border-bottom: none; }
  tr:hover td { background: #f8fafc; }

  .issue-key   { font-family: monospace; font-size: 11px; font-weight: 700; color: #0052cc; }
  .type-label  { font-size: 10px; color: #94a3b8; margin-left: 4px; }
  .summary-cell { max-width: 400px; }
  .badge       { display: inline-block; padding: 2px 8px; border-radius: 4px; font-size: 10px; font-weight: 600; color: #fff; white-space: nowrap; }
  .day-pill    { display: inline-block; padding: 2px 8px; border-radius: 20px; font-size: 10px; font-weight: 700; background: #fff7ed; color: #c2410c; border: 1px solid #fed7aa; white-space: nowrap; }
  .added-by    { font-size: 11px; color: #94a3b8; }
  .empty-good  { padding: 24px; text-align: center; color: #16a34a; font-size: 13px; font-weight: 600; background: #f0fdf4; }
  .empty       { padding: 24px; text-align: center; color: #94a3b8; font-size: 13px; }

  details { background: #fff; border-radius: 10px; border: 1px solid #e2e8f0; overflow: hidden; }
  details summary { padding: 14px 20px; cursor: pointer; list-style: none; display: flex; justify-content: space-between; align-items: center; }
  details summary::-webkit-details-marker { display: none; }
  details[open] summary { border-bottom: 1px solid #f1f5f9; }
</style>
</head>
<body>

<div class="header">
  <div>
    <div class="meta">PVA - Board $BoardId - Sprint Governance</div>
    <h1>$sprintName</h1>
    <div class="meta">$($sprintStart.ToString('dd MMM yyyy')) to $($sprintEnd.ToString('dd MMM yyyy'))</div>
    <div class="goal">Goal: $sprintGoal</div>
  </div>
  <div class="stamp">Generated $generatedAt</div>
</div>

<div class="scorebar">
  <div class="scorecard">
    <div class="label">Committed</div>
    <div class="value" style="color:#3b82f6">$($planned.Count)</div>
    <div class="sub">planned at sprint start</div>
  </div>
  <div class="scorecard">
    <div class="label">Done</div>
    <div class="value" style="color:#22c55e">$($done.Count)</div>
    <div class="sub">of planned items</div>
  </div>
  <div class="scorecard">
    <div class="label">In Progress</div>
    <div class="value" style="color:#3b82f6">$($inProgress.Count)</div>
    <div class="sub">of planned items</div>
  </div>
  <div class="scorecard">
    <div class="label">At Risk</div>
    <div class="value" style="color:$riskColor">$($atRisk.Count)</div>
    <div class="sub">planned but not started</div>
  </div>
  <div class="scorecard">
    <div class="label">Scope Added</div>
    <div class="value" style="color:$addColor">$($additions.Count)</div>
    <div class="sub">mid-sprint additions ($addPct%)</div>
  </div>
</div>

<div class="content">

  <!-- AT RISK: planned items not started -->
  <div class="section">
    <div class="sec-head risk-head">
      <h2>At Risk -- Planned but not started</h2>
      <span class="sec-count risk-count">$($atRisk.Count) items</span>
    </div>
    <div class="table-wrap">
      <table>
        <thead><tr><th>Key</th><th>Summary</th><th>Status</th><th>Assignee</th></tr></thead>
        <tbody>$atRiskRows</tbody>
      </table>
      $emptyRisk
    </div>
  </div>

  <!-- MID-SPRINT ADDITIONS -->
  <div class="section">
    <div class="sec-head add-head">
      <h2>Mid-Sprint Additions -- What came in after sprint start</h2>
      <span class="sec-count add-count">$($additions.Count) items added</span>
    </div>
    <div class="table-wrap">
      <table>
        <thead><tr><th>When</th><th>Key</th><th>Summary</th><th>Status</th><th>Assignee</th><th>Added by</th></tr></thead>
        <tbody>$additionRows</tbody>
      </table>
      $emptyAdded
    </div>
  </div>

  <!-- IN PROGRESS: collapsible -->
  <details>
    <summary>
      <span class="sec-head prog-head" style="flex:1;margin:-14px -20px;padding:14px 20px;display:flex;justify-content:space-between;align-items:center">
        <span style="font-size:14px;font-weight:700;color:#1d4ed8">In Progress -- $($inProgress.Count) planned items being worked on</span>
        <span class="sec-count prog-count">click to expand</span>
      </span>
    </summary>
    <div class="table-wrap">
      <table>
        <thead><tr><th>Key</th><th>Summary</th><th>Status</th><th>Assignee</th></tr></thead>
        <tbody>$inProgRows</tbody>
      </table>
    </div>
  </details>

  <!-- DONE: collapsible -->
  <details>
    <summary>
      <span class="sec-head done-head" style="flex:1;margin:-14px -20px;padding:14px 20px;display:flex;justify-content:space-between;align-items:center">
        <span style="font-size:14px;font-weight:700;color:#15803d">Done -- $($done.Count) planned items completed</span>
        <span class="sec-count done-count">click to expand</span>
      </span>
    </summary>
    <div class="table-wrap">
      <table>
        <thead><tr><th>Key</th><th>Summary</th><th>Status</th><th>Assignee</th></tr></thead>
        <tbody>$doneRows</tbody>
      </table>
    </div>
  </details>

</div>
</body>
</html>
"@

# --- 9. Save and open ---
$html | Out-File -FilePath $OutputFile -Encoding utf8
Write-Host ""
Write-Host "  Report saved: $OutputFile" -ForegroundColor Green
Write-Host "  Opening in browser..." -ForegroundColor Cyan
Start-Process $OutputFile
