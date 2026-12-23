#requires -Version 7.5.1
# Offline URL selection, scoped reconciliation, API failures, and resume checks.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
. "$repoRoot/Public/CompanyWebsites.ps1"
$checks = 0
function Assert-CompanyWebsite {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
$suffixFixture = @(
    '// Fixture version; Mozilla Public License 2.0', '// ===BEGIN ICANN DOMAINS==='
    'com', 'net', 'org', 'co.uk', 'com.au', 'k12.ca.us', 'io', 'fr', '*.ck', '!www.ck', '*.kawasaki.jp', '!city.kawasaki.jp'
    for ($index=0; $index -lt 1000; $index++) { "fixture$index.test" }
    '// ===END ICANN DOMAINS===', '// ===BEGIN PRIVATE DOMAINS===', 'github.io'
) -join "`n"
$rules = ConvertFrom-HuduWebsiteSuffixList -Content $suffixFixture -RequireComplete
foreach ($case in @(
    @('example.com', 'example.com', $true),
    @('HTTPS://WWW.Example.COM./about?x=1#top', 'example.com', $true),
    @('www.example.co.uk', 'example.co.uk', $true),
    @('portal.example.co.uk', 'example.co.uk', $false),
    @('example.com.au', 'example.com.au', $true),
    @('mail.example.com.au', 'example.com.au', $false),
    @('example.k12.ca.us', 'example.k12.ca.us', $true),
    @('tenant.github.io', 'github.io', $false),
    @('www.ck', 'www.ck', $true),
    @('www.com', 'www.com', $true),
    @('sub.www.ck', 'www.ck', $false),
    @('a.b.ck', 'a.b.ck', $true),
    @('www.city.kawasaki.jp', 'city.kawasaki.jp', $true),
    @('office.city.kawasaki.jp', 'city.kawasaki.jp', $false),
    @('café.fr', 'xn--caf-dma.fr', $true),
    @('example.test', 'example.test', $true)
)) {
    $address = ConvertTo-HuduCompanyWebsiteAddress -Value $case[0] -SuffixRules $rules
    Assert-CompanyWebsite ($null -ne $address -and $address.RegisteredDomain -eq $case[1] -and $address.IsRoot -eq $case[2]) "Incorrect root-domain classification: $($case[0])."
}
foreach ($invalid in @($null, '', 'n/a', 'not a website', 'ftp://example.com', 'mailto:ops@example.com', 'https://user:NEVER-DISCLOSE-PASSWORD@example.com', 'https://example..com', 'https://-bad.com', 'https://com', 'https://xn--a.com', 'https://xn--not-valid-puny.com')) {
    Assert-CompanyWebsite ($null -eq (ConvertTo-HuduCompanyWebsiteAddress -Value $invalid -SuffixRules $rules)) "An invalid company website was accepted: $invalid."
}
foreach ($case in @(
    @{Name='Solo';Sites=@('https://portal.solo.com');Expected='https://portal.solo.com'},
    @{Name='Acme Services LLC';Sites=@('https://vendor.net','https://portal.acme.com','https://acme.com');Expected='https://acme.com'},
    @{Name='Root UK';Sites=@('https://portal.rootuk.co.uk','https://www.rootuk.co.uk');Expected='https://www.rootuk.co.uk'},
    @{Name='Acme';Sites=@('http://www.acme.com','https://acme.com/path');Expected='https://acme.com'},
    @{Name='Example Technologies, Inc.';Sites=@('exampletechnologie.com','unrelated.net');Expected='https://exampletechnologie.com'},
    @{Name='Sierra Management Services';Sites=@('sms.org','otherdomain.com');Expected='https://sms.org'},
    @{Name='The Café Company';Sites=@('xn--caf-dma.fr','otherdomain.fr');Expected='https://xn--caf-dma.fr'},
    @{Name='Tied';Sites=@('tied.net','tied.com');Expected=''},
    @{Name='Unrelated Company';Sites=@('alpha.org','zebra.net');Expected=''},
    @{Name='Portals';Sites=@('mail.portals.com','portal.portals.com');Expected=''},
    @{Name='Empty';Sites=@();Expected=''}
)) {
    $addresses = @($case.Sites | ForEach-Object { ConvertTo-HuduCompanyWebsiteAddress -Value $_ -SuffixRules $rules })
    $selection = Select-HuduCompanyWebsite -CompanyName $case.Name -Addresses $addresses
    $selectedUrl = if ($selection.Selected) { $selection.Selected.Url } else { '' }
    Assert-CompanyWebsite ($selectedUrl -eq $case.Expected) "Unexpected company website choice for $($case.Name): $selectedUrl."
}

$conflictingOwners = Get-HuduCompanyITGlueWebsiteAddresses -CompanyMappings @(@{ITGID=1;HuduID=10}, @{ITGID=1;HuduID=11}) `
    -WebsiteMappings @(@{ITGID=55;ITGObject=@{id=55;attributes=@{name='example.com';'organization-id'=1}}}) -SuffixRules $rules
Assert-CompanyWebsite ($conflictingOwners.Count -eq 0) 'Conflicting organization mappings were used to establish ITGlue ownership.'
$missingOwnership = Get-HuduCompanyITGlueWebsiteAddresses -CompanyMappings @(@{ITGID=1;HuduID=10}) `
    -WebsiteMappings @(@{ITGID=55;Name='example.com';HuduObject=@{id=555;company_id=10;name='example.com'}}) -SuffixRules $rules
Assert-CompanyWebsite ($missingOwnership.Count -eq 0) 'Hudu ownership or a mapping display name was accepted as ITGlue ownership.'

$mainSource = Get-Content -LiteralPath "$repoRoot/ITGlue-Hudu-Migration.ps1" -Raw
$start = $mainSource.IndexOf("`$null = Start-MigrationJob -Name 'Company Websites'")
$end = $mainSource.IndexOf('############################### Configurations ###############################', $start)
Assert-CompanyWebsite ($start -gt $mainSource.IndexOf('############################### Websites ###############################') -and $end -gt $start) 'The reconciliation phase is not after website import and outside its resume branch.'
$phase = [scriptblock]::Create("[CmdletBinding()]param()`n" + $mainSource.Substring($start, $end - $start).Replace('$PSScriptRoot', '$repoRoot'))

function Invoke-CompanyWebsiteFixture {
    param([string]$Path, [bool]$MonitoringDisabled, [bool]$ImportEnabled = $true, [string]$Failure = '')
    $null = [IO.Directory]::CreateDirectory($Path)
    $MigrationLogs = $Path
    $DisableWebsiteMonitoring = $MonitoringDisabled
    $ImportDomains = $ImportEnabled
    $remoteCompanies = @{}
    foreach ($spec in @(
        @(1,'Solo',''), @(2,'Acme Services LLC',''), @(3,'Root UK',''), @(4,'Tied',''), @(5,'Portals',''),
        @(6,'Existing','HTTP://WWW.Existing.COM./about?x=1#top'), @(7,'New Website','newwebsite.co.uk/about'),
        @(8,'Outside Owner','https://newwebsite.co.uk'), @(9,'Outside Blank',''), @(10,'Empty',''), @(11,'Invalid','n/a'),
        @(12,'Invalid Sites',''), @(13,'Fill Failure',''), @(14,'Create Failure','https://createfailure.com'),
        @(15,'Fresh Homepage','https://current.com'), @(16,'Created On Prior Run','https://alreadycreated.com'), @(17,'Archived Only',''),
        @(18,'Hudu Only',''), @(19,'Wrong ITGlue Owner',''), @(20,'Source Alias',''),
        @(21,'Existing Archived Website','https://archivedexisting.com'), @(22,'No Invented Apex','')
    )) {
        $remoteCompanies[[string]$spec[0]] = [pscustomobject]@{id=$spec[0];name=$spec[1];website=$spec[2];url="/c/$($spec[0])";notes='NEVER-DISCLOSE-NOTES'}
    }
    $remoteWebsites = [Collections.Generic.List[object]]::new()
    foreach ($spec in @(
        @(1,'https://portal.solo.com'), @(2,'https://acme.com'), @(2,'https://portal.acme.com'), @(2,'https://vendor.net'),
        @(3,'https://www.rootuk.co.uk'), @(3,'https://portal.rootuk.co.uk'), @(4,'https://tied.com'), @(4,'https://tied.net'),
        @(5,'https://mail.portals.com'), @(5,'https://portal.portals.com'), @(6,'https://existing.com'), @(8,'https://newwebsite.co.uk'),
        @(9,'https://outside.com'), @(12,'https://user:NEVER-DISCLOSE-PASSWORD@example.com'), @(12,'https://xn--a.com'), @(13,'https://fillfailure.com'),
        @(15,'https://current.com'), @(16,'https://alreadycreated.com'), @(18,'https://huduonly.com'),
        @(19,'https://wrongowner.com'), @(20,'https://sourcealias.com'), @(22,'https://sourceparent.com')
    )) {
        $remoteWebsites.Add([pscustomobject]@{id=(100 + $remoteWebsites.Count);company_id=$spec[0];name=$spec[1];archived_at=$null})
    }
    $remoteWebsites.Add([pscustomobject]@{id=999;company_id=17;name='https://archived.com';archived_at='2026-01-01'})
    $remoteWebsites.Add([pscustomobject]@{id=1000;company_id=21;name='https://www.archivedexisting.com';archived_at='2026-01-01'})
    $MatchedWebsites = @(
        foreach ($website in $remoteWebsites) {
            if ($website.company_id -in 18,21) { continue }
            $sourceOwner = $website.company_id + 100
            $sourceName = $website.name
            if ($website.company_id -eq 19) { $sourceOwner = 108 }
            if ($website.company_id -eq 20) { $sourceName = 'https://www.sourcealias.com' }
            if ($website.company_id -eq 22) { $sourceName = 'https://portal.sourceparent.com' }
            [pscustomobject]@{
                ITGID=($website.id + 10000); HuduID=$website.id; Matched=$true; Name=$website.name
                ITGObject=@{id=($website.id + 10000);attributes=@{name=$sourceName;'organization-id'=$sourceOwner}}
            }
        }
    )
    $MatchedCompanies = @(
        foreach ($id in @(1,2,3,4,5,6,7,10,11,12,13,14,15,16,17,18,19,20,21,22,99)) {
            [pscustomobject]@{ITGID=($id + 100);HuduID=$id;Matched=$true;CompanyName="Source $id";HuduCompanyObject=@{id=$id;website='https://stale-saved.com'};ITGCompanyObject=@{attributes=@{'resource-url'="https://fixture.itglue.test/$id"}}}
        }
        # A merged source company shares the destination, while an unmatched
        # source company must remain in the saved mappings.
        [pscustomobject]@{ITGID=998;HuduID=2;Matched=$true;CompanyName='Merged Source';HuduCompanyObject=@{id=2;website=''};ITGCompanyObject=@{}}
        [pscustomobject]@{ITGID=999;HuduID='';Matched=$false;CompanyName='Unmatched';HuduCompanyObject='';ITGCompanyObject=@{}}
    )
    $CompaniesToMigrate = @($MatchedCompanies | Where-Object Matched)
    $ManualActions = [Collections.ArrayList]@(
        [pscustomobject]@{Type='Unrelated';Document_Name='Keep me'},
        [pscustomobject]@{ManualActionKey='CompanyWebsiteSync:2';Type='Company - Website';Document_Name='Obsolete review'}
    )
    $calls = [Collections.Generic.List[object]]::new()
    $jobs = [Collections.Generic.List[string]]::new()
    $state = @{Failure=$Failure;NextWebsite=2000;CompanyReads=0;WebsiteReads=0;FailList=$false;WebsiteFailure=''}
    function Start-MigrationJob { param($Name) $jobs.Add("Start:$Name") }
    function Complete-MigrationJob { param($Name,$CompletedAt) $jobs.Add("Complete:$Name") }
    function Invoke-RestMethod { throw 'Live requests are forbidden in company website tests.' }
    function Invoke-WebRequest { throw 'Website activity checks are forbidden in this test.' }
    function Resolve-DnsName { throw 'DNS checks are forbidden in this test.' }
    function Get-HuduCompanies {
        [CmdletBinding()]param()
        $state.CompanyReads++
        if ($state.FailList) { throw 'Simulated company listing failure' }
        @{companies=@($remoteCompanies.Values | ForEach-Object { $_ | ConvertTo-Json -Depth 10 | ConvertFrom-Json })}
    }
    function Get-HuduWebsites {
        [CmdletBinding()]param()
        $state.WebsiteReads++
        if ($state.WebsiteFailure -eq 'empty') { return }
        if ($state.WebsiteFailure) {
            if ($state.WebsiteFailure -eq 'partial') { @{websites=@($remoteWebsites[0])} }
            # Match HuduAPI's internally caught request errors and null/partial output.
            try { Write-Error 'Simulated caught website page failure' -ErrorAction Stop } catch { }
            return
        }
        @{websites=$remoteWebsites.ToArray()}
    }
    function Set-HuduCompany {
        [CmdletBinding()]param($Id,$Website)
        $calls.Add([pscustomobject]@{Action='Set';Id=$Id;Website=$Website})
        if ($Id -eq 13 -and $state.Failure) {
            switch ($state.Failure) {
                'throw' { Write-Error 'Simulated company update failure'; return }
                'null' { return $null }
                'wrong' { return @{company=@{id=13;website='https://wrong.com'}} }
            }
        }
        $remoteCompanies[[string]$Id].website = $Website
        @{company=$remoteCompanies[[string]$Id]}
    }
    function New-HuduWebsite {
        [CmdletBinding()]param($CompanyId,$Name,$Notes,$Paused,$DisableDNS,$DisableSSL,$DisableWhois,$EnableDMARC,$EnableDKIM,$EnableSPF)
        $calls.Add([pscustomobject]@{Action='New';Id=$CompanyId;Name=$Name;Paused=$Paused;DNS=$DisableDNS;SSL=$DisableSSL;Whois=$DisableWhois;DMARC=$EnableDMARC;DKIM=$EnableDKIM;SPF=$EnableSPF})
        if ($CompanyId -eq 14 -and $state.Failure) {
            switch ($state.Failure) {
                'throw' { Write-Error 'Simulated website create failure'; return }
                'null' { return $null }
                'wrong' { return @{website=@{id=666;company_id=8;name=$Name}} }
            }
        }
        $state.NextWebsite++
        $created = [pscustomobject]@{id=$state.NextWebsite;company_id=$CompanyId;name=$Name;archived_at=$null}
        $remoteWebsites.Add($created)
        # Exercise both supported response shapes.
        if ($CompanyId -eq 7) { return @{website=$created} }
        return $created
    }
    . $phase -WarningVariable syncWarnings -WarningAction SilentlyContinue 6>$null
    Assert-CompanyWebsite (($jobs -join ',') -eq 'Start:Company Websites,Complete:Company Websites') 'The main script did not complete the reconciliation job timer.'
    Assert-CompanyWebsite ($state.CompanyReads -eq 1 -and $state.WebsiteReads -eq 1) 'Destination data was not refreshed once for the reconciliation phase.'
    Assert-CompanyWebsite ($remoteCompanies['1'].website -eq 'https://portal.solo.com' -and $remoteCompanies['2'].website -eq 'https://acme.com' -and $remoteCompanies['3'].website -eq 'https://www.rootuk.co.uk') 'The real reconciliation job did not fill the expected company homepages.'
    Assert-CompanyWebsite ($remoteCompanies['6'].website -ceq 'HTTP://WWW.Existing.COM./about?x=1#top' -and $remoteCompanies['15'].website -eq 'https://current.com') 'An existing or newly entered company homepage was overwritten.'
    Assert-CompanyWebsite ($remoteCompanies['8'].website -eq 'https://newwebsite.co.uk' -and $remoteCompanies['9'].website -eq '' -and @($calls | Where-Object Id -in @(8,9,99)).Count -eq 0) 'A company outside scope or absent from current Hudu data was changed.'
    Assert-CompanyWebsite ($remoteCompanies['4'].website -eq '' -and $remoteCompanies['5'].website -eq '' -and $remoteCompanies['11'].website -eq 'n/a') 'Ambiguous domains, multiple subdomains, or an invalid existing field were changed.'
    Assert-CompanyWebsite ($remoteCompanies['18'].website -eq '' -and $remoteCompanies['19'].website -eq '' -and @($calls | Where-Object { $_.Action -eq 'Set' -and $_.Id -in 18,19 }).Count -eq 0) 'A Hudu-only website or a domain owned by another ITGlue organization was used as a homepage.'
    Assert-CompanyWebsite ($remoteCompanies['20'].website -eq 'https://www.sourcealias.com' -and $remoteCompanies['22'].website -eq '') 'A homepage URL was synthesized from a Hudu alias or an unrecorded parent domain.'
    Assert-CompanyWebsite (@($calls | Where-Object { $_.Action -eq 'New' -and $_.Id -in @(6,15,16,21) }).Count -eq 0) 'An existing, archived, or resumed website caused duplicate creation.'
    Assert-CompanyWebsite (@($CompanyWebsiteSyncResults | Where-Object CompanyID -eq 2).Count -eq 1 -and @($MatchedCompanies | Where-Object HuduID -eq 2 | Where-Object { $_.HuduCompanyObject.website -eq 'https://acme.com' }).Count -eq 2) 'Merged companies were processed twice or their mappings were not refreshed.'
    Assert-CompanyWebsite (($MatchedCompanies | Where-Object HuduID -eq 15).HuduCompanyObject.website -eq 'https://current.com') 'A saved company object was retained in place of current Hudu data.'
    $savedCompanies = @(Get-Content -LiteralPath (Join-Path $Path 'Companies.json') -Raw | ConvertFrom-Json -Depth 30)
    Assert-CompanyWebsite ($savedCompanies.Count -eq $MatchedCompanies.Count -and @($savedCompanies | Where-Object { -not $_.Matched }).Count -eq 1) 'Saving reconciled mappings discarded unmatched companies.'
    $audit = Get-Content -LiteralPath (Join-Path $Path 'CompanyWebsiteSync.json') -Raw
    $auditRows = @($audit | ConvertFrom-Json -Depth 20)
    $manual = Get-Content -LiteralPath (Join-Path $Path 'ManualActions.json') -Raw
    Assert-CompanyWebsite ($auditRows.Count -eq 21 -and ($audit + $manual) -notmatch 'NEVER-DISCLOSE|stale-saved') 'The audit lost scoped results or exposed company notes, credentials, or stale URLs.'
    foreach ($filled in ($auditRows | Where-Object Status -eq UpdatedCompany)) {
        $sourceMapping = $MatchedWebsites | Where-Object ITGID -eq $filled.ITGlueDomainID | Select-Object -First 1
        $sourceAddress = ConvertTo-HuduCompanyWebsiteAddress -Value $sourceMapping.ITGObject.attributes.name -SuffixRules $rules
        Assert-CompanyWebsite ($sourceAddress.Url -eq $filled.Website -and $sourceMapping.ITGObject.attributes.'organization-id' -eq $filled.ITGlueOrganizationID -and
            @($MatchedCompanies | Where-Object { $_.ITGID -eq $filled.ITGlueOrganizationID -and $_.HuduID -eq $filled.CompanyID }).Count -gt 0) 'A filled homepage cannot be traced to a domain owned by its mapped ITGlue organization.'
    }
    Assert-CompanyWebsite ($ManualActions.Count -eq 1 -and $ManualActions[0].Type -eq 'Unrelated') 'Optional website enrichment added manual actions, retained older website review entries, or removed an unrelated action.'
    $savedManualActions = @($manual | ConvertFrom-Json)
    Assert-CompanyWebsite ($savedManualActions.Count -eq 1 -and $savedManualActions[0].Type -eq 'Unrelated') 'The saved manual-actions snapshot still includes optional website enrichment.'
    if ($ImportEnabled) {
        Assert-CompanyWebsite (@($remoteWebsites | Where-Object { $_.company_id -eq 7 -and $_.name -eq 'https://newwebsite.co.uk' }).Count -eq 1) 'The company homepage was not created under its own company when another company owned the same domain.'
        $paused = $MonitoringDisabled.ToString().ToLowerInvariant()
        $tracking = (-not $MonitoringDisabled).ToString().ToLowerInvariant()
        foreach ($call in @($calls | Where-Object Action -eq New)) {
            Assert-CompanyWebsite ($call.Paused -eq $paused -and $call.DNS -eq $paused -and $call.SSL -eq $paused -and $call.Whois -eq $paused -and $call.DMARC -eq $tracking -and $call.DKIM -eq $tracking -and $call.SPF -eq $tracking) 'A new website ignored the monitoring configuration.'
        }
    } else {
        Assert-CompanyWebsite (@($calls | Where-Object Action -eq New).Count -eq 0 -and ($auditRows | Where-Object CompanyID -eq 7).Status -eq 'Skipped') 'ImportDomains=false still created website records.'
    }
    if ($Failure) {
        Assert-CompanyWebsite (($auditRows | Where-Object CompanyID -eq 13).Status -eq 'Failed' -and ($auditRows | Where-Object CompanyID -eq 14).Status -eq 'Failed' -and $remoteCompanies['13'].website -eq '') 'An unsuccessful or invalid API response was treated as success.'
        Assert-CompanyWebsite (@($syncWarnings).Count -gt 0) 'Failed company or website updates produced no warning.'
    }
    $state.Failure = ''
    $newCallsBefore = @($calls | Where-Object Action -eq New).Count
    $setCallsBefore = @($calls | Where-Object Action -eq Set).Count
    . $phase -WarningAction SilentlyContinue 6>$null
    $expectedRecovery = if ($Failure) { 1 } else { 0 }
    Assert-CompanyWebsite (@($calls | Where-Object Action -eq Set).Count -eq ($setCallsBefore + $expectedRecovery) -and @($calls | Where-Object Action -eq New).Count -eq ($newCallsBefore + $expectedRecovery)) 'A resume repeated successful writes or failed to retry an unsuccessful update.'
    Assert-CompanyWebsite (@($ManualActions | Where-Object { (Get-HuduCompanyProperty $_ 'ManualActionKey') -in 'CompanyWebsiteSync:13','CompanyWebsiteSync:14' }).Count -eq 0) 'A recovered company or website retained obsolete review actions.'
    $callsBefore = $calls.Count
    . $phase -WarningAction SilentlyContinue 6>$null
    Assert-CompanyWebsite ($calls.Count -eq $callsBefore -and $ManualActions.Count -eq 1 -and $ManualActions[0].Type -eq 'Unrelated') 'A completed rerun made more writes or added optional website manual actions.'
    Assert-CompanyWebsite ($HuduWebsites.Count -eq $remoteWebsites.Count) 'The current-session website cache lost a created website.'
    if (-not $Failure -and $ImportEnabled) {
        foreach ($readFailure in 'null', 'partial') {
            $state.WebsiteFailure = $readFailure
            . $phase -WarningVariable listingWarnings -WarningAction SilentlyContinue 6>$null
            Assert-CompanyWebsite ($calls.Count -eq $callsBefore -and $CompanyWebsiteSyncResults[0].Status -eq 'Failed' -and @($listingWarnings).Count -gt 0) 'A silently failed or partial website listing caused a write or lacked a warning.'
        }
        $state.WebsiteFailure = ''
        $auditLock = [IO.File]::Open((Join-Path $Path 'CompanyWebsiteSync.json'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try { . $phase -WarningVariable auditWarnings 3>$null 6>$null } finally { $auditLock.Dispose() }
        Assert-CompanyWebsite (@($auditWarnings | Where-Object { $_ -like 'Optional company website reconciliation did not finish*' }).Count -eq 1 -and ($jobs | Select-Object -Last 1) -eq 'Complete:Company Websites') 'An optional audit write failure escaped the phase or left its timer running.'
        $state.FailList = $true
        . $phase -WarningVariable listingWarnings -WarningAction SilentlyContinue 6>$null
        Assert-CompanyWebsite ($calls.Count -eq $callsBefore -and $CompanyWebsiteSyncResults[0].Status -eq 'Failed' -and @($listingWarnings).Count -gt 0 -and $ManualActions.Count -eq 1) 'A failed destination listing made changes, lacked a diagnostic, or added an optional manual action.'
        Assert-CompanyWebsite (($jobs | Select-Object -Last 1) -eq 'Complete:Company Websites') 'A failed listing left the migration job running.'
        $state.FailList = $false
        $state.WebsiteFailure = 'empty'
        $remoteWebsites.Clear()
        . $phase -WarningAction SilentlyContinue 6>$null
        Assert-CompanyWebsite ($remoteWebsites.Count -gt 0 -and @($CompanyWebsiteSyncResults | Where-Object Status -eq CreatedWebsite).Count -eq $remoteWebsites.Count) 'A successful empty collection prevented valid website creation.'
        $state.WebsiteFailure = ''
        $callsBefore = $calls.Count
        . $phase -WarningAction SilentlyContinue 6>$null
        Assert-CompanyWebsite ($calls.Count -eq $callsBefore) 'An initially empty collection caused duplicate creation on resume.'
    }
}

function Test-WebsiteSuffixCache {
    param([string]$Path)
    $state = @{Requests=0;Content=[Text.Encoding]::UTF8.GetBytes($suffixFixture);Fail=$false}
    function Invoke-WebRequest {
        [CmdletBinding()]param($Uri,$MaximumRedirection,$TimeoutSec)
        $state.Requests++
        Assert-CompanyWebsite ($Uri -ceq 'https://publicsuffix.org/list/public_suffix_list.dat' -and $MaximumRedirection -eq 0 -and $TimeoutSec -eq 30) 'The suffix download changed source, followed redirects, or lost its timeout.'
        if ($state.Fail) { throw 'Simulated download failure' }
        @{Content=$state.Content}
    }
    $cachePath = Join-Path $Path 'public_suffix_list.dat'
    $checkedPath = Join-Path $Path 'public_suffix_list.checked'
    $downloaded = Import-HuduWebsiteSuffixRules -CacheDirectory $Path
    $cache = Get-Content -LiteralPath $cachePath -Raw
    Assert-CompanyWebsite ($downloaded.Exact.Contains('co.uk') -and $cache -match 'Mozilla Public License' -and $cache -notmatch 'PRIVATE|github.io') 'The downloaded cache lost its license/rules or included private suffixes.'
    $null = Import-HuduWebsiteSuffixRules -CacheDirectory $Path
    Assert-CompanyWebsite ($state.Requests -eq 1) 'A fresh cache was downloaded again.'
    foreach ($invalid in @('<html>Unavailable</html>', $suffixFixture.Replace('// ===END ICANN DOMAINS===', ''), $suffixFixture.Replace("`ncom`n", "`ninvalid`n"), ('x' * (2MB + 1)))) {
        (Get-Item -LiteralPath $checkedPath).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-2)
        $state.Content = $invalid
        $fallback = Import-HuduWebsiteSuffixRules -CacheDirectory $Path -WarningVariable cacheWarnings -WarningAction SilentlyContinue
        Assert-CompanyWebsite ($fallback.Exact.Contains('com') -and (Get-Content -LiteralPath $cachePath -Raw) -ceq $cache -and @($cacheWarnings).Count -gt 0) 'An invalid refresh replaced the valid suffix cache or lacked a warning.'
    }
    (Get-Item -LiteralPath $checkedPath).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-2)
    $state.Fail = $true
    $null = Import-HuduWebsiteSuffixRules -CacheDirectory $Path -WarningAction SilentlyContinue
    Assert-CompanyWebsite ((Get-Content -LiteralPath $cachePath -Raw) -ceq $cache) 'A failed refresh discarded the valid cache.'
    $requestsBefore = $state.Requests
    $null = Import-HuduWebsiteSuffixRules -CacheDirectory $Path
    Assert-CompanyWebsite ($state.Requests -eq $requestsBefore) 'A failed refresh was retried within one day.'
    $uncachedPath = Join-Path $Path 'uncached'
    foreach ($attempt in 1..2) {
        $failed = $false
        try { $null = Import-HuduWebsiteSuffixRules -CacheDirectory $uncachedPath } catch { $failed = $true }
        Assert-CompanyWebsite ($failed -and -not (Test-Path -LiteralPath (Join-Path $uncachedPath 'public_suffix_list.dat'))) 'A missing cache and failed download did not stop optional enrichment.'
    }
    Assert-CompanyWebsite ($state.Requests -eq ($requestsBefore + 1)) 'An uncached failed request bypassed the daily limit.'
}

$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testRoot = Join-Path $tempParent "itglue-company-websites-$([guid]::NewGuid().ToString('N'))"
try {
    Test-WebsiteSuffixCache -Path (Join-Path $testRoot 'cache')
    $PSDefaultParameterValues = @{'Import-HuduWebsiteSuffixRules:CacheDirectory'=(Join-Path $testRoot 'cache')}
    & {
        $cleanupPath = Join-Path $testRoot 'saved-actions'
        $null = [IO.Directory]::CreateDirectory($cleanupPath)
        $savedPath = Join-Path $cleanupPath 'ManualActions.json'
        ConvertTo-Json -InputObject @(
            @{Type='Unrelated';Document_Name='Saved action not loaded yet'},
            @{Type='Company - Website';ManualActionKey='CompanyWebsiteSync:4'}
        ) | Set-Content -LiteralPath $savedPath
        $ManualActions = [Collections.ArrayList]::new()
        . "$repoRoot/Public/Jobs/Sync-CompanyWebsites.ps1" -MigrationLogsPath $cleanupPath -CompanyMappings @() 6>$null
        $retained = @(Get-Content -LiteralPath $savedPath -Raw | ConvertFrom-Json)
        Assert-CompanyWebsite ($retained.Count -eq 1 -and $retained[0].Type -eq 'Unrelated' -and $ManualActions.Count -eq 0) 'Cleaning optional website entries on a cold resume lost another stage''s saved manual actions.'
    }
    Invoke-CompanyWebsiteFixture -Path (Join-Path $testRoot 'monitoring-on') -MonitoringDisabled $false
    Invoke-CompanyWebsiteFixture -Path (Join-Path $testRoot 'monitoring-off') -MonitoringDisabled $true
    Invoke-CompanyWebsiteFixture -Path (Join-Path $testRoot 'imports-off') -MonitoringDisabled $true -ImportEnabled $false
    foreach ($failure in 'throw', 'null', 'wrong') {
        Invoke-CompanyWebsiteFixture -Path (Join-Path $testRoot $failure) -MonitoringDisabled $true -Failure $failure
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if (-not $resolved.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'itglue-company-websites-*') { throw 'Unsafe test cleanup path.' }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
Write-Output "Passed $checks company website checks (offline; root domains, company matching, scoped writes, monitoring, failures, and resume)."
