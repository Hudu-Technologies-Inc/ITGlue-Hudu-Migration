#requires -Version 7.5.1
# Offline end-to-end checks for report publication, attachments, and local output.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/MigrationReports.ps1"
. "$repoRoot/Public/Normalize-String.ps1"
$checks = 0
function Assert-MigrationReports {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}

function Invoke-ReportFixture {
    param([string]$Path, [bool]$WithPublic, [switch]$EmptyManual, [string]$Failure = '')
    # The existing manual report formatter accepts heterogeneous action records.
    Set-StrictMode -Off
    $null = [IO.Directory]::CreateDirectory($Path)
    $MigrationLogs = $Path
    $HuduBaseDomain = 'https://hudu.fixture.test'
    $ITGURL = 'https://fixture.itglue.test'
    $settings = @{ HuduBaseDomain=$HuduBaseDomain; ITGURL=$ITGURL }
    $MatchedCompanies = @([pscustomobject]@{ITGID='3';CompanyName='Client & Co'})
    $MatchedArticles = @([pscustomobject]@{
        ITGID='22'; HuduID=103; Name='Guide "A", café'; ITGLocator='3/docs/22'; Company=$MatchedCompanies[0]
        HuduObject=@{id=103;url='/kb/guide';name='Guide "A", café';company_name='Client & Co'}
    })
    $MatchedPasswords = @([pscustomobject]@{
        ITGID='11'; Name='VPN'; HuduObject=@{id=104;url='/passwords/104'}
        ITGObject=@{id='11';attributes=@{name='VPN';restricted=$true;'organization-id'=3;password='NEVER-EXPORT-SECRET';notes='NEVER-EXPORT-NOTES'}}
    })
    @(@{data=@{id='22';attributes=@{public=$WithPublic}}}) | ConvertTo-Json -Depth 10 -AsArray |
        Set-Content -LiteralPath (Join-Path $Path 'RelationsPreload-Articles.json')
    @{Version=1;ApiEndpoint='https://api.fixture.test';Complete=$true;Users=@();Groups=@();Organizations=@();Issues=@()} | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $Path 'ITGlueAccessDirectory.json')
    $ManualActions = [Collections.ArrayList]::new()
    if (-not $EmptyManual) {
        $null = $ManualActions.Add([pscustomobject]@{
            Document_Name='Switch "A", café'; Company_Name='Client & Co'; Type='Configuration'; HuduID=105; Field_Name='Review'
            Notes="First line`nSecond line"; Action='Review the source'; Data='Original, "quoted" value'
            Hudu_URL='/assets/105'; ITG_URL='https://fixture.itglue.test/3/configurations/10'; Password='NEVER-EXPORT-SECRET'
        })
    }
    $articles = @{}
    $uploads = [Collections.Generic.List[object]]::new()
    # A same-named attachment belonging to another record must survive cleanup.
    $uploads.Add([pscustomobject]@{id=9;name='ManualActions.csv';uploadable_id=101;uploadable_type='Asset'})
    $events = [Collections.Generic.List[object]]::new()
    $state = @{ NextUpload=1000; Failure='' }
    function Invoke-RestMethod { throw 'Live requests are forbidden in report tests.' }
    function Get-HuduArticles {
        [CmdletBinding()]param($Name, $Id)
        if ($Id) { return @{article=($articles.Values | Where-Object id -eq $Id | Select-Object -First 1)} }
        if ($state.Failure -eq 'reserve' -and $Name -eq 'ITGlue Access Restrictions Report') { throw 'Simulated article lookup failure' }
        # Same-title customer and operator-owned global articles must survive.
        @{articles=@(
            [pscustomobject]@{id=9000;name=$Name;company_id=88;url='/kb/customer-report'},
            [pscustomobject]@{id=9001;name=$Name;company_id=$null;url='/kb/operator-report';content='Operator-owned runbook'}
        ) + @($articles[$Name] | Where-Object { $null -ne $_ })}
    }
    function New-HuduArticle {
        [CmdletBinding()]param($Name, $Content)
        $events.Add([pscustomobject]@{Action='New';Name=$Name})
        $article = [pscustomobject]@{id=(101 + $articles.Count);name=$Name;company_id=$null;url="/kb/report-$($articles.Count)";content=$Content}
        $articles[$Name] = $article
        # Exercise the URL refetch when a creation response supplies only an ID.
        if ($Name -eq 'Manual Actions Required Report') { return @{article=@{id=$article.id;name=$Name}} }
        return $article
    }
    function Set-HuduArticle {
        [CmdletBinding()]param($Id, $Name, $Content)
        $events.Add([pscustomobject]@{Action='Set';Name=$Name})
        Assert-MigrationReports ($Id -notin 9000,9001 -and $articles[$Name].id -eq $Id) 'An unrelated article was updated.'
        if ($state.Failure -eq 'update' -and $Name -eq 'ITGlue Access Restrictions Report') { throw 'Simulated content update failure' }
        if ($state.Failure -eq 'null-update' -and $Name -eq 'ITGlue Access Restrictions Report') { return $null }
        if ($state.Failure -eq 'wrong-update' -and $Name -eq 'ITGlue Access Restrictions Report') { return @{article=@{id=9999}} }
        $articles[$Name].content = $Content
        @{article=$articles[$Name]}
    }
    function Get-HuduUploads { [CmdletBinding()]param() @{uploads=$uploads.ToArray()} }
    function New-HuduUpload {
        [CmdletBinding()]param($FilePath, $uploadable_id, $uploadable_type)
        $name = ($articles.Values | Where-Object id -eq $uploadable_id).name
        $events.Add([pscustomobject]@{Action='Upload';Name=$name})
        Assert-MigrationReports ($uploadable_type -eq 'Article' -and $uploadable_id -notin 9000,9001) 'A report CSV was attached to the wrong record type or an unrelated article.'
        if ($state.Failure -eq 'upload' -and $name -eq 'ITGlue Access Restrictions Report') { throw 'Simulated CSV upload failure' }
        $state.NextUpload++
        $upload = [pscustomobject]@{
            id=$state.NextUpload;name=[IO.Path]::GetFileName($FilePath);uploadable_id=$uploadable_id;uploadable_type=$uploadable_type
            csv=(Get-Content -LiteralPath $FilePath -Raw)
        }
        $uploads.Add($upload)
        @{upload=$upload}
    }
    function Remove-HuduUpload {
        [CmdletBinding(SupportsShouldProcess)]param($Id)
        $old = $uploads | Where-Object id -eq $Id | Select-Object -First 1
        Assert-MigrationReports ($null -ne $old -and $old.uploadable_type -eq 'Article') 'CSV cleanup targeted an unrelated upload.'
        $events.Add([pscustomobject]@{Action='Remove';Name=$old.name})
        $null = $uploads.Remove($old)
    }
    $expectedCount = if ($WithPublic) { 3 } else { 2 }
    # Run the same report jobs and final publisher used by the entry point.
    . "$repoRoot/Public/Jobs/Write-PublicITGlueArticlesReport.ps1" -LocalOnly 6>$null
    . "$repoRoot/Public/Jobs/Write-ITGlueAccessReport.ps1" -MigrationLogsPath $Path -ApiEndpoint 'https://api.fixture.test' -ApiKey 'fake-key' -HuduBaseUrl $HuduBaseDomain -ITGlueBaseUrl $ITGURL -LocalOnly 6>$null
    Assert-MigrationReports ($articles.Count -eq 0 -and $uploads.Count -eq 1) 'Local report preparation called Hudu.'
    . "$repoRoot/Public/Jobs/Write-MigrationReports.ps1" -MigrationLogsPath $Path -HuduBaseUrl $HuduBaseDomain -ManualActions $ManualActions -Summary 'Fixture migration complete' -IncludePublicArticles:($publicArticleReportRows.Count -gt 0) 6>$null
    Assert-MigrationReports ($articles.Count -eq $expectedCount -and $uploads.Count -eq ($expectedCount + 1)) 'The wrong number of global report articles or CSV attachments was created.'
    $firstSet = @($events.Action).IndexOf('Set')
    Assert-MigrationReports ($firstSet -ge $expectedCount -and @($events | Select-Object -Skip $firstSet | Where-Object Action -eq New).Count -eq 0) 'Final report content was written before all article URLs were reserved.'
    $reportFiles = [ordered]@{'Manual Actions Required Report'='ManualActions';'ITGlue Access Restrictions Report'='ITGlueAccessReport'}
    if ($WithPublic) { $reportFiles['Public ITGlue Articles Report']='PublicITGlueArticlesReport' }
    foreach ($title in $reportFiles.Keys) {
        $content = $articles[$title].content
        $localHtml = Get-Content -LiteralPath (Join-Path $Path "$($reportFiles[$title]).html") -Raw
        foreach ($other in $reportFiles.Keys) {
            if ($other -eq $title) { continue }
            Assert-MigrationReports ($content.Contains("href=`"$HuduBaseDomain$($articles[$other].url)`"")) "The Hudu report '$title' is missing a link to '$other'."
            Assert-MigrationReports ($localHtml.Contains("href=`"$($reportFiles[$other]).html`"")) "The local report '$title' is missing a sibling report link."
        }
        Assert-MigrationReports ($localHtml.Contains("href=`"$($reportFiles[$title]).csv`"")) 'A local CSV download link is missing.'
        Assert-MigrationReports ($content -match 'companion CSV.*Related Files' -and $content -notmatch '<!doctype|<html|<body') 'A Hudu article lost its CSV guidance or contains a complete HTML document.'
        Assert-MigrationReports (@($uploads | Where-Object { $_.uploadable_id -eq $articles[$title].id -and $_.uploadable_type -eq 'Article' }).Count -eq 1) 'A report did not receive exactly one CSV attachment.'
        Assert-MigrationReports (($content + $localHtml + (Get-Content -LiteralPath (Join-Path $Path "$($reportFiles[$title]).csv") -Raw)) -notmatch 'NEVER-EXPORT|System.Object\[\]') 'Unselected item contents or unreadable arrays leaked into a report.'
    }
    $manualCsvPath = Join-Path $Path 'ManualActions.csv'
    $manualRows = @(Import-Csv -LiteralPath $manualCsvPath)
    if ($EmptyManual) {
        Assert-MigrationReports ($manualRows.Count -eq 0 -and (Get-Content -LiteralPath $manualCsvPath -Raw) -match 'Document_Name.*ITG_URL') 'A zero-action CSV lost its headers or acquired a phantom row.'
        Assert-MigrationReports ($articles['Manual Actions Required Report'].content -match 'No manual actions were recorded') 'An empty manual report was not published.'
    } else {
        Assert-MigrationReports ($manualRows.Count -eq 1 -and $manualRows[0].Document_Name -ceq 'Switch "A", café' -and $manualRows[0].Notes -ceq "First line`nSecond line" -and $manualRows[0].Data -ceq 'Original, "quoted" value') 'CSV quoting, Unicode, or multiline text did not round-trip.'
        Assert-MigrationReports ($manualRows[0].Hudu_URL -eq "$HuduBaseDomain/assets/105") 'The manual-actions CSV retained a relative destination URL.'
    }
    if ($WithPublic) {
        $publicRows = @(Import-Csv -LiteralPath (Join-Path $Path 'PublicITGlueArticlesReport.csv'))
        Assert-MigrationReports ($publicRows.Count -eq 1 -and $publicRows[0].ArticleName -ceq 'Guide "A", café' -and $publicRows[0].HuduUrl -eq "$HuduBaseDomain/kb/guide") 'The public-article CSV lost a name or destination link.'
    } else {
        Assert-MigrationReports ($articles['Manual Actions Required Report'].content -notmatch 'Public ITGlue Articles Report|PublicITGlueArticlesReport') 'A nonexistent public report was linked.'
    }
    # Repeat from the generated local pages: navigation must remain singular and
    # CSV uploads must be replaced, rather than skipped merely by filename.
    foreach ($title in $reportFiles.Keys) {
        $articles[$title].content = $articles[$title].content.Replace('<p>Generated by the ITGlue to Hudu migration.</p>', '')
        Assert-MigrationReports (Test-HuduMigrationReportArticle -Article $articles[$title] -Title $title) "An earlier generated report was not recognized: $title."
    }
    $state.Failure = $Failure
    $previousAccessUpload = ($uploads | Where-Object { $_.name -eq 'ITGlueAccessReport.csv' }).id
    . "$repoRoot/Public/Jobs/Write-MigrationReports.ps1" -MigrationLogsPath $Path -HuduBaseUrl $HuduBaseDomain -ManualActions $ManualActions -Summary 'Updated fixture summary' -IncludePublicArticles:$WithPublic -WarningVariable publicationWarnings -WarningAction SilentlyContinue 6>$null
    Assert-MigrationReports ($articles.Count -eq $expectedCount -and ($uploads | Where-Object id -eq 9).uploadable_type -eq 'Asset') 'A rerun duplicated an article or removed an unrelated upload.'
    foreach ($title in $reportFiles.Keys) {
        $localHtml = Get-Content -LiteralPath (Join-Path $Path "$($reportFiles[$title]).html") -Raw
        Assert-MigrationReports ([regex]::Matches($localHtml, '<!-- migration-report-navigation -->').Count -eq 1) 'A repeated publication duplicated report navigation.'
    }
    if ($Failure) {
        Assert-MigrationReports (@($publicationWarnings).Count -gt 0 -and (Test-Path -LiteralPath (Join-Path $Path 'ITGlueAccessReport.csv'))) 'A publication failure lost local output or lacked a warning.'
        Assert-MigrationReports (@($uploads | Where-Object id -eq $previousAccessUpload).Count -eq 1) 'An older CSV was removed before the replacement upload and article update succeeded.'
        Assert-MigrationReports ($articles['Manual Actions Required Report'].content -match 'Updated fixture summary') 'An independent report failure stopped manual-report publication.'
        if ($Failure -eq 'reserve') {
            Assert-MigrationReports ($articles['Manual Actions Required Report'].content -notmatch [regex]::Escape("$HuduBaseDomain$($articles['ITGlue Access Restrictions Report'].url)")) 'An unavailable report article was linked.'
            Assert-MigrationReports ((Get-Content -LiteralPath (Join-Path $Path 'ManualActions.html') -Raw) -match 'ITGlueAccessReport.html') 'An unavailable Hudu report broke local navigation.'
        }
    } else {
        Assert-MigrationReports ($uploads.Count -eq ($expectedCount + 1) -and @($uploads | Where-Object id -eq $previousAccessUpload).Count -eq 0) 'A successful rerun left stale or duplicate report attachments.'
    }
}

function Test-ScreenshotGuidance {
    param([string]$Path)
    Set-StrictMode -Off
    $HuduBaseDomain = 'https://hudu.fixture.test'
    $actions = [Collections.ArrayList]::new()
    for ($index=0; $index -lt 19; $index++) {
        $null = $actions.Add([pscustomobject]@{Type='Article - Image';Notes='Missing image, file not found';Document_Name="Guide $index";ImageSources=@("/document/steps/$index/screenshot.png");Hudu_URL='/kb/guide'})
    }
    Format-ManualActionsReport -ManualActions $actions -OutputPath $Path
    Assert-MigrationReports ((Get-Content -LiteralPath $Path -Raw) -notmatch 'Repair-ITGlueLegacyStepScreenshots') 'Screenshot guidance appeared below the threshold.'
    foreach ($source in @('https://bucket.s3.us-west-2.amazonaws.com/image.png', '<img data-src-original="https://s3.amazonaws.com/bucket/image.png?x=1&amp;y=2">', '//bucket.s3.amazonaws.com.cn/image.png')) {
        $null = $actions.Add([pscustomobject]@{Type='Article - Image';Notes='Missing image, file not found';Document_Name='S3 guide';ImageSources=@('/local/image.png', $source);Hudu_URL='/kb/guide'})
    }
    $null = $actions.Add([pscustomobject]@{Type='Article - Image';Notes='Image validation or conversion failed';Document_Name='Conversion failed';Hudu_URL='/kb/guide'})
    $null = $actions.Add([pscustomobject]@{Type='Article - Image';Notes='Failed to Upload to Backend Storage';Document_Name='Upload failed';Hudu_URL='/kb/guide'})
    Format-ManualActionsReport -ManualActions $actions -OutputPath $Path
    Assert-MigrationReports ((Get-Content -LiteralPath $Path -Raw) -notmatch 'Repair-ITGlueLegacyStepScreenshots') 'S3 URLs or non-missing image errors counted toward the threshold.'
    $null = $actions.Add([pscustomobject]@{Type='Article - Image';Notes='Missing image, file not found';Document_Name='Twentieth missing image';ImageSources=@('/document/steps/20/screenshot.png');Hudu_URL='/kb/guide'})
    Format-ManualActionsReport -ManualActions $actions -OutputPath $Path
    $html = Get-Content -LiteralPath $Path -Raw
    Assert-MigrationReports ($html -match 'Private\\Repair-ITGlueLegacyStepScreenshots.ps1' -and $html -match 'requires web access to ITGlue' -and $html -match 'Amazon S3 URLs') 'The repair guidance is missing at 20 eligible images or omits its requirements.'
}

$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testRoot = Join-Path $tempParent "itglue-report-tests-$([guid]::NewGuid().ToString('N'))"
try {
    Invoke-ReportFixture -Path (Join-Path $testRoot 'three') -WithPublic $true
    Invoke-ReportFixture -Path (Join-Path $testRoot 'two-empty') -WithPublic $false -EmptyManual
    foreach ($failure in 'reserve', 'upload', 'update', 'null-update', 'wrong-update') {
        Invoke-ReportFixture -Path (Join-Path $testRoot $failure) -WithPublic $true -Failure $failure
    }
    Test-ScreenshotGuidance -Path (Join-Path $testRoot 'screenshots.html')
    $csvPath = Join-Path $testRoot 'literal-values.csv'
    Export-MigrationReportCsv -Rows @(@{Name='=HYPERLINK("https://example.test")';Data=@('one','two')}) -Columns @('Name','Data') -Path $csvPath
    $literal = @(Import-Csv -LiteralPath $csvPath)
    Assert-MigrationReports ($literal[0].Name.StartsWith("'=") -and $literal[0].Data -eq '["one","two"]') 'CSV formulas were not kept literal or nested data became unreadable.'
    $bytes = [IO.File]::ReadAllBytes($csvPath)
    Assert-MigrationReports ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) 'The CSV is missing its Excel-compatible UTF-8 byte order mark.'
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if (-not $resolved.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'itglue-report-tests-*') { throw 'Unsafe test cleanup path.' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
Write-Output "Passed $checks migration report checks (offline; cross-links, CSVs, reruns, failures, and screenshot guidance)."
