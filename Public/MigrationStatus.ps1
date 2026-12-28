if (-not (Get-Command Get-MigrationReportProperty -ErrorAction Ignore)) { . "$PSScriptRoot/MigrationReports.ps1" }

function Update-HuduMigrationStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$CurrentTask,
        [object[]]$Timeline = @(),
        [datetime]$UpdatedAt = (Get-Date),
        [switch]$Complete
    )
    $title = 'ITGlue Migration Status'
    $marker = 'ITGlue to Hudu migration status'
    $statusWarningAction = if ($WarningPreference -in 'SilentlyContinue', 'Ignore') { $WarningPreference } else { 'Continue' }
    try {
        if ($Complete) {
            $State.Active = $false
            if (-not $State.ArticleId) { return }
            $article = Get-MigrationReportArticle (Get-HuduArticles -Id $State.ArticleId -ErrorAction Stop) | Select-Object -First 1
            if ((Get-MigrationReportProperty $article 'id') -ne $State.ArticleId -or (Get-MigrationReportProperty $article 'name') -ne $title -or
                (Get-MigrationReportProperty $article 'company_id') -or
                (Get-MigrationReportProperty $article 'content') -notlike "*$marker*") { throw 'The tracked article is no longer the central KB migration notice; it was left intact.' }
            $null = Remove-HuduArticle -Id $State.ArticleId -Confirm:$false -ErrorAction Stop
            $State.ArticleId = 0
            return
        }
        if (-not $State.Active -or [string]::IsNullOrWhiteSpace($CurrentTask)) { return }
        $startedAt = [datetime]$State.StartedAt
        $elapsed = Format-MigrationJobDuration -Duration ($UpdatedAt - $startedAt)
        $timing = "<li>Started: $($startedAt.ToString('yyyy-MM-dd HH:mm:ss zzz'))</li><li>Elapsed: $elapsed</li>"
        if ($State.EstimatedDuration -is [timespan]) {
            $timing += "<li>Estimated total duration: $(Format-MigrationJobDuration -Duration $State.EstimatedDuration)</li>"
        }
        if ($State.EstimatedCompletionAt -is [datetime]) {
            $timing += "<li>Estimated completion: $($State.EstimatedCompletionAt.ToString('yyyy-MM-dd HH:mm:ss zzz')) (approximate)</li>"
            $timing += if ($State.EstimatedCompletionAt -gt $UpdatedAt) {
                "<li>Estimated remaining: $(Format-MigrationJobDuration -Duration ($State.EstimatedCompletionAt - $UpdatedAt))</li>"
            } else { '<li>The original estimate has passed; migration is still in progress.</li>' }
        }
        $completed = @(
            foreach ($job in $Timeline) {
                if ($job.Status -ne 'Completed' -or [datetime]$job.StartedAt -lt $startedAt -or (Get-MigrationReportProperty $job 'Enabled') -eq $false) { continue }
                '<li>{0} ({1})</li>' -f [Net.WebUtility]::HtmlEncode([string]$job.Job), (Format-MigrationJobDuration -Duration $job.Duration)
            }
        )
        $completedHtml = if ($completed.Count) { $completed -join [Environment]::NewLine } else { '<li>No stages completed in this run yet.</li>' }
        $content = @"
<h1>Migration in progress</h1>
<p>$marker</p>
<p><strong>Keep integrations disabled and do not set up new integrations until the migration operator confirms it is safe.</strong> Avoid creating, editing, moving, or deleting data while migration is in progress.</p>
<p><strong>Now working on:</strong> $([Net.WebUtility]::HtmlEncode($CurrentTask))</p>
<ul>$timing</ul>
<h2>Completed tasks in this run</h2>
<ul>$completedHtml</ul>
<p>Last updated: $($UpdatedAt.ToString('yyyy-MM-dd HH:mm:ss zzz')). Status refreshes when a migration stage starts.</p>
"@
        $created = $false
        if (-not $State.ArticleId) {
            # Reuse only this script's global notice, including after a restart.
            # The visible marker survives Hudu's HTML sanitization.
            foreach ($candidate in (Get-MigrationReportArticle (Get-HuduArticles -Name $title -ErrorAction Stop))) {
                if ((Get-MigrationReportProperty $candidate 'name') -ne $title -or (Get-MigrationReportProperty $candidate 'company_id')) { continue }
                if (-not (Get-MigrationReportProperty $candidate 'content')) {
                    $candidate = Get-MigrationReportArticle (Get-HuduArticles -Id $candidate.id -ErrorAction Stop) | Select-Object -First 1
                }
                if ((Get-MigrationReportProperty $candidate 'name') -eq $title -and -not (Get-MigrationReportProperty $candidate 'company_id') -and
                    (Get-MigrationReportProperty $candidate 'content') -like "*$marker*") { $State.ArticleId = Get-MigrationReportProperty $candidate 'id'; break }
            }
            if (-not $State.ArticleId) {
                $article = Get-MigrationReportArticle (New-HuduArticle -Name $title -Content $content -ErrorAction Stop) | Select-Object -First 1
                $State.ArticleId = Get-MigrationReportProperty $article 'id'
                if (-not $State.ArticleId) { throw 'Hudu returned no status article ID.' }
                $created = $true
            }
        }
        if (-not $created) {
            $article = Get-MigrationReportArticle (Set-HuduArticle -Id $State.ArticleId -Name $title -Content $content -ErrorAction Stop) | Select-Object -First 1
            if ((Get-MigrationReportProperty $article 'id') -ne $State.ArticleId) { throw 'Hudu did not confirm the status article update.' }
        }
        if (-not $State.Pinned) {
            try {
                if (Get-Command Set-HuduArticlePinned -ErrorAction Ignore) {
                    $pinned = Get-MigrationReportArticle (Set-HuduArticlePinned -Id $State.ArticleId -Confirm:$false -ErrorAction Stop) | Select-Object -First 1
                    if ((Get-MigrationReportProperty $pinned 'id') -ne $State.ArticleId) { throw 'Hudu did not confirm that the status article was pinned.' }
                    $State.Pinned = $true
                } elseif (-not $State['PinUnavailableWarning']) {
                    $State.PinUnavailableWarning = $true
                    Write-Warning 'The migration status article is available, but this HuduAPI module has no Set-HuduArticlePinned command.' -WarningAction $statusWarningAction
                }
            } catch { Write-Warning "Could not pin the migration status article; publication will continue. $($_.Exception.Message)" -WarningAction $statusWarningAction }
        }
    } catch {
        Write-Warning "Could not $(if ($Complete) { 'remove' } else { 'publish' }) the migration status article. Migration processing can continue. $($_.Exception.Message)" -WarningAction $statusWarningAction
    }
}
