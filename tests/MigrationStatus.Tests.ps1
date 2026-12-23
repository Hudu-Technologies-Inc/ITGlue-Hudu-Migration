#requires -Version 7.5.1
# Offline stage updates, pinning, resume, cleanup, and publication failures.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
$PSModuleAutoLoadingPreference = 'None'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/Timed-Job.ps1"
. "$repoRoot/Public/MigrationStatus.ps1"
$checks = 0
function Assert-MigrationStatus {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function New-StatusFixtureState {
    param([datetime]$StartedAt)
    @{Active=$true;ArticleId=0;Pinned=$false;StartedAt=$StartedAt;EstimatedDuration=[timespan]::FromHours(2);EstimatedCompletionAt=$StartedAt.AddHours(2)}
}

function Invoke-StatusFixture {
    param([string]$Failure = '')
    $script:JobStartTime = @{}
    $script:MigrationJobTimeline = [Collections.ArrayList]::new()
    $started = [datetime]'2026-12-23T09:00:00'
    $MigrationStatusArticle = New-StatusFixtureState $started
    $articles = @{
        10=[pscustomobject]@{id=10;name='ITGlue Migration Status';company_id=88;content='ITGlue to Hudu migration status (customer article)'}
        11=[pscustomobject]@{id=11;name='ITGlue Migration Status';company_id=$null;content='Unrelated global article'}
    }
    $events = [Collections.Generic.List[object]]::new()
    $mode = @{Failure=$Failure}
    function Get-HuduArticles {
        [CmdletBinding()]param($Id,$Name)
        if ($mode.Failure -eq 'lookup') { Write-Error 'Simulated article lookup failure'; return }
        if ($Id) { return @{article=$articles[[int]$Id]} }
        @{articles=@($articles.Values)}
    }
    function New-HuduArticle {
        [CmdletBinding()]param($Name,$Content)
        $events.Add([pscustomobject]@{Action='New';Id=101})
        if ($mode.Failure -eq 'create') { Write-Error 'Simulated article creation failure'; return }
        if ($mode.Failure -eq 'null-create') { return $null }
        $articles[101] = [pscustomobject]@{id=101;name=$Name;company_id=$null;content=$Content}
        @{article=$articles[101]}
    }
    function Set-HuduArticle {
        [CmdletBinding()]param($Id,$Name,$Content)
        Assert-MigrationStatus ($Id -eq 101) 'A customer or unrelated global article was updated.'
        $events.Add([pscustomobject]@{Action='Set';Id=$Id})
        if ($mode.Failure -eq 'update') { Write-Error 'Simulated article update failure'; return }
        if ($mode.Failure -eq 'null-update') { return $null }
        $articles[[int]$Id].content = $Content
        $articles[[int]$Id]
    }
    function Set-HuduArticlePinned {
        [CmdletBinding(SupportsShouldProcess)]param($Id)
        Assert-MigrationStatus ($Id -eq 101 -and $PSBoundParameters['Confirm'] -eq $false) 'Pinning targeted another article or could prompt unattended migration.'
        $events.Add([pscustomobject]@{Action='Pin';Id=$Id})
        if ($mode.Failure -eq 'pin') { Write-Error 'Simulated article pin failure'; return }
        $articles[[int]$Id]
    }
    function Remove-HuduArticle {
        [CmdletBinding(SupportsShouldProcess)]param($Id)
        Assert-MigrationStatus ($Id -eq 101 -and $PSBoundParameters['Confirm'] -eq $false) 'Cleanup targeted another article or could prompt unattended migration.'
        $events.Add([pscustomobject]@{Action='Remove';Id=$Id})
        if ($mode.Failure -eq 'delete') { Write-Error 'Simulated article deletion failure'; return }
        $articles.Remove([int]$Id)
    }
    function Invoke-RestMethod { throw 'Live API requests are forbidden in status tests.' }
    function Invoke-WebRequest { throw 'Live web requests are forbidden in status tests.' }

    # Update/delete failures occur after the initial article exists.
    if ($Failure -in 'update','null-update','delete','changed-owner','changed-content') { $mode.Failure = '' }
    Update-HuduMigrationStatus -State $MigrationStatusArticle -CurrentTask 'Preparing migration' -UpdatedAt $started -WarningVariable initialWarnings -WarningAction SilentlyContinue
    if ($Failure -in 'lookup','create','null-create') {
        Assert-MigrationStatus (@($initialWarnings).Count -gt 0 -and -not $MigrationStatusArticle.ArticleId) 'An unsuccessful lookup/create was accepted as a valid notice.'
        $mode.Failure = ''
        $job = @(Start-MigrationJob -Name 'Companies' -StartedAt $started.AddMinutes(5))
        Assert-MigrationStatus ($job.Count -eq 1 -and $job[0].Status -eq 'Running' -and $MigrationStatusArticle.ArticleId -eq 101) 'A notice failure stopped job tracking or failed to recover on the next stage.'
    } elseif ($Failure -eq 'pin') {
        Assert-MigrationStatus (@($initialWarnings).Count -gt 0 -and $MigrationStatusArticle.ArticleId -eq 101 -and -not $MigrationStatusArticle.Pinned) 'A pinning failure discarded the article or was silently marked successful.'
        $mode.Failure = ''
        $job = @(Start-MigrationJob -Name 'Companies' -StartedAt $started.AddMinutes(5))
        Assert-MigrationStatus ($job.Count -eq 1 -and $MigrationStatusArticle.Pinned) 'Pinning was not retried at the next enabled stage.'
    } else {
        Assert-MigrationStatus ($MigrationStatusArticle.ArticleId -eq 101 -and $MigrationStatusArticle.Pinned -and -not $articles[101].company_id) 'The status notice was not created and pinned in central KB.'
    }
    if ($Failure -in 'update','null-update','warning-stop') {
        $mode.Failure = if ($Failure -eq 'warning-stop') { 'update' } else { $Failure }
        $stageWarningAction = if ($Failure -eq 'warning-stop') { 'Stop' } else { 'SilentlyContinue' }
        $job = @(Start-MigrationJob -Name 'Companies' -StartedAt $started.AddMinutes(5) -WarningVariable stageWarnings -WarningAction $stageWarningAction 3>$null)
        Assert-MigrationStatus ($job.Count -eq 1 -and $job[0].Status -eq 'Running' -and @($stageWarnings).Count -gt 0) 'An update failure interrupted job tracking or lacked a warning.'
        $mode.Failure = ''
    }
    if (-not $Failure) {
        Assert-MigrationStatus (@($events | Where-Object Action -eq New).Count -eq 1 -and @($events | Where-Object Action -eq Pin).Count -eq 1) 'Initial publication duplicated or repeatedly pinned the notice.'
        Assert-MigrationStatus ($articles[101].content -match 'Keep integrations disabled' -and $articles[101].content -match 'Avoid creating, editing, moving, or deleting data' -and $articles[101].content -match 'Estimated total duration: 02:00:00') 'The notice omitted the integration/data warning or duration estimate.'
        $job = @(Start-MigrationJob -Name 'Companies <setup>' -StartedAt $started.AddMinutes(5))
        Assert-MigrationStatus ($job.Count -eq 1 -and $job[0].Job -eq 'Companies <setup>') 'The status callback changed Start-MigrationJob output.'
        $writes = $events.Count
        $null = Start-MigrationJob -Name 'Disabled domains' -StartedAt $started.AddMinutes(10) -Enabled:$false
        Assert-MigrationStatus ($events.Count -eq $writes) 'A disabled stage published a status update.'
        $null = Start-MigrationJob -Name 'Contacts & People' -StartedAt $started.AddMinutes(15)
        $content = $articles[101].content
        Assert-MigrationStatus ($content -match 'Now working on:</strong> Contacts &amp; People' -and $content -match 'Companies &lt;setup&gt; \(00:05:00\)' -and $content -notmatch 'Disabled domains') 'Current/completed tasks were lost, unescaped, or included a disabled stage.'
        Assert-MigrationStatus ($content -match 'Elapsed: 00:15:00' -and $content -match 'Estimated remaining: 01:45:00' -and @($events | Where-Object Action -eq Pin).Count -eq 1) 'Stage timing was incorrect or updates repeatedly pinned the same article.'
        $null = Complete-MigrationJob -Name 'Contacts & People' -CompletedAt $started.AddMinutes(20)
        Update-HuduMigrationStatus -State $MigrationStatusArticle -CurrentTask 'Preparing migration reports' -Timeline @($script:MigrationJobTimeline) -UpdatedAt $started.AddHours(3)
        Assert-MigrationStatus ($articles[101].content -match 'original estimate has passed' -and $articles[101].content -notmatch 'Estimated remaining: -') 'An overdue estimate showed a negative or misleading remaining time.'
        # A restarted run finds the owned global notice without claiming either
        # same-named article, and excludes the previous run's completed tasks.
        $MigrationStatusArticle = New-StatusFixtureState $started.AddHours(4)
        $MigrationStatusArticle.EstimatedDuration = $null; $MigrationStatusArticle.EstimatedCompletionAt = $null
        Update-HuduMigrationStatus -State $MigrationStatusArticle -CurrentTask 'Resuming migration' -Timeline @($script:MigrationJobTimeline) -UpdatedAt $started.AddHours(4)
        Assert-MigrationStatus ($MigrationStatusArticle.ArticleId -eq 101 -and @($events | Where-Object Action -eq New).Count -eq 1) 'Restarting created another status notice or adopted an unrelated article.'
        Assert-MigrationStatus ($articles[101].content -notmatch 'Companies &lt;setup&gt;|Estimated total duration|Estimated completion' -and $articles[101].content -match 'No stages completed in this run yet') 'Resume showed old completed tasks or invented an unavailable estimate.'
    }
    if ($Failure -eq 'changed-owner') { $articles[101].company_id = 88 }
    if ($Failure -eq 'changed-content') { $articles[101].content = 'A replacement article with user content' }
    if ($Failure -eq 'delete') { $mode.Failure = 'delete' }
    Update-HuduMigrationStatus -State $MigrationStatusArticle -Complete -WarningVariable cleanupWarnings -WarningAction SilentlyContinue
    Assert-MigrationStatus (-not $MigrationStatusArticle.Active -and $articles.ContainsKey(10) -and $articles.ContainsKey(11)) 'Cleanup left callbacks enabled or removed a same-named user/customer article.'
    if ($Failure -in 'delete','changed-owner','changed-content') {
        Assert-MigrationStatus ($articles.ContainsKey(101) -and @($cleanupWarnings).Count -gt 0) 'Failed or unsafe cleanup removed the article or lacked a warning.'
        if ($Failure -ne 'delete') { Assert-MigrationStatus (@($events | Where-Object Action -eq Remove).Count -eq 0) 'Cleanup deleted a notice whose ownership/content changed.' }
    } else {
        Assert-MigrationStatus (-not $articles.ContainsKey(101) -and $MigrationStatusArticle.ArticleId -eq 0) 'Normal completion did not remove the temporary status article.'
    }
    $eventsBefore = $events.Count
    $null = Start-MigrationJob -Name 'After completion' -StartedAt $started.AddHours(5)
    Assert-MigrationStatus ($events.Count -eq $eventsBefore) 'A completed run recreated its status article.'
}

Invoke-StatusFixture
foreach ($failure in 'lookup','create','null-create','update','null-update','warning-stop','pin','delete','changed-owner','changed-content') { Invoke-StatusFixture -Failure $failure }

# A module without pinning still publishes, warns once, and does not stop jobs.
& {
    $script:JobStartTime = @{}; $script:MigrationJobTimeline = [Collections.ArrayList]::new()
    $MigrationStatusArticle = New-StatusFixtureState ([datetime]'2026-12-23T09:00:00')
    function Get-HuduArticles { [CmdletBinding()]param($Id,$Name) @() }
    function New-HuduArticle { [CmdletBinding()]param($Name,$Content) @{article=@{id=201;name=$Name;content=$Content}} }
    function Set-HuduArticle { [CmdletBinding()]param($Id,$Name,$Content) @{article=@{id=$Id;name=$Name;content=$Content}} }
    $first = @(Start-MigrationJob -Name 'Companies' -WarningVariable firstWarnings -WarningAction SilentlyContinue)
    $second = @(Start-MigrationJob -Name 'Locations' -WarningVariable secondWarnings -WarningAction SilentlyContinue)
    Assert-MigrationStatus ($first.Count -eq 1 -and $second.Count -eq 1 -and $MigrationStatusArticle.ArticleId -eq 201 -and @($firstWarnings).Count -eq 1 -and @($secondWarnings).Count -eq 0) 'Unavailable pinning blocked publication or warned repeatedly.'
    $MigrationStatusArticle.Active = $false
}
Write-Output "Passed $checks migration status checks (offline; enabled stages, timings, central KB ownership, pinning, resume, failures, and cleanup)."
